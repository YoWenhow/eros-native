import ErosCore
import Foundation
import ErosNetworking
import Synchronization

/// Only settled summaries cross launches. Cursors and presentation always belong to the live request.
struct LibrarySnapshot: Codable, Sendable {
    private let version: Int
    private let entry: String
    let items: [GallerySummary]
    let expires: Date

    init(key: PageCache.Key, items: [GallerySummary], expires: Date) {
        self.version = 1
        self.entry = key.entry
        self.items = items
        self.expires = expires
    }

    func accepts(_ key: PageCache.Key, scope: SessionScope, now: Date, japanese: Bool, completeTags: Bool) -> Bool {
        guard version == 1, entry == key.entry, key.partition == PageCache.Key.partition(scope.storage.accountID),
              expires > now, expires.timeIntervalSince(now) <= 3600, (1...500).contains(items.count) else { return false }
        return items.allSatisfy { item in
            guard item.reference.key.site == scope.storage.site,
                  item.reference.token.value.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#, options: .regularExpression) != nil,
                  item.title.utf8.count <= 16384, item.rating.map({ (0...5).contains($0) }) ?? true,
                  !japanese || item.sourceTitles != nil, !completeTags || item.completeRuleTags != nil else { return false }
            guard let url = item.coverURL else { return true }
            return url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
                && (url.port == nil || url.port == 443) && url.absoluteString.utf8.count <= 8192
                && url.path.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
}


/// Intersect the freshness of the list and every dependent batch without retaining responses.
final class LibraryFreshness: Sendable {
    private let prior = Mutex<(LibrarySnapshot, PageCache.Ticket)?>(nil)

    func offer(_ snapshot: LibrarySnapshot, ticket: PageCache.Ticket) {
        prior.withLock { $0 = (snapshot, ticket) }
    }

    func matchingRows() -> [GalleryReference: GallerySummary] {
        guard let (snapshot, ticket) = prior.withLock({ $0 }), ticket.valid,
              snapshot.expires > Date(), expires != nil else { return [:] }
        return Dictionary(snapshot.items.map { ($0.reference, $0) }, uniquingKeysWith: { _, last in last })
    }

    func usedPriorFields() {
        if let (snapshot, _) = prior.withLock({ $0 }) { restrict(to: snapshot.expires) }
    }

    private let deadline = Mutex<Date?>(Date.distantFuture)
    var expires: Date? { deadline.withLock { $0 } }

    func restrict(to date: Date?) {
        deadline.withLock { current in
            if let date, let previous = current { current = min(date, previous) }
            else { current = nil }
        }
    }

    func observe(_ response: HTTPResponse, expected: URL, at now: Date = Date()) {
        guard response.finalURL == expected, PageCache.permits(response) else { restrict(to: nil); return }
        func header(_ name: String) -> String? { ResponseClassifier.header(name, in: response) }
        let age = Int(header("age") ?? "0") ?? -1
        guard age >= 0 else { restrict(to: nil); return }
        var seconds = 3600
        for raw in (header("cache-control") ?? "").lowercased().split(separator: ",") {
            let parts = raw.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.first == "max-age" {
                guard parts.count == 2, let value = Int(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))),
                      value > 0 else { restrict(to: nil); return }
                seconds = min(seconds, value)
            }
        }
        guard age < seconds else { restrict(to: nil); return }
        var limit = now.addingTimeInterval(TimeInterval(seconds - age))
        if header("expires") != nil || header("date") != nil {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
            if let value = header("date"), let origin = format.date(from: value) {
                limit = min(limit, origin.addingTimeInterval(TimeInterval(seconds)))
            }
            if let value = header("expires") {
                guard let expiry = format.date(from: value) else { restrict(to: nil); return }
                limit = min(limit, expiry)
            }
        }
        restrict(to: limit > now ? limit : nil)
    }
}

extension AppError {
    var invalidatesLibrary: Bool {
        switch self {
        case .accessDenied, .authenticationRequired, .staleSession, .scopeMismatch, .httpStatus(401), .httpStatus(403):
            true
        default: false
        }
    }
}
