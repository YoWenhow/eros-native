import ErosCore
import ErosNetworking
import Foundation
import Synchronization

/// Parsed, disposable pages. Storage keys contain hashes of the request inputs
/// and never include gallery tokens or account identifiers in their filenames.
public actor PageCache {
    struct Key: Hashable, Sendable {
        let partition: String
        let gallery: String
        let entry: String

        init?(state: SessionState, reference: GalleryReference, kind: String, requestURL: URL,
              allowsOfflineAuthority: Bool = false) {
            let authority: String
            let authentication: AuthenticationState
            switch state.pageCacheAuthority {
            case .session:
                authority = "session:\(state.scope.generation)"
                authentication = state.authentication
            case .persistent(let id):
                authority = "verified:\(id.uuidString)"
                authentication = state.authentication
            case .offline(let id) where allowsOfflineAuthority:
                authority = "verified:\(id.uuidString)"
                authentication = .authenticated
            case .offline, .unavailable: return nil
            }
            partition = Self.partition(state.scope.storage.accountID)
            gallery = Self.gallery(reference.key.galleryID)
            let identity = [state.scope.storage.site.rawValue, authentication.rawValue, authority,
                            kind, reference.token.value, requestURL.absoluteString]
            entry = Self.digest(identity.joined(separator: "\0"))
        }

        static let libraryFolder = "library-v1"

        init?(library state: SessionState, identity: String) {
            guard state.permitsNetwork, case let .persistent(id) = state.pageCacheAuthority,
                  state.authentication == .authenticated ||
                    (state.authentication == .guest && state.scope.storage.site == .eh) else { return nil }
            partition = Self.partition(state.scope.storage.accountID)
            gallery = Self.libraryFolder
            entry = Self.digest([gallery, partition, state.scope.storage.site.rawValue,
                                 state.authentication.rawValue, id.uuidString, identity].joined(separator: "\0"))
        }

        static func partition(_ account: AccountID) -> String { digest(account.value.uuidString) }
        static func gallery(_ gid: GalleryID) -> String { digest(String(gid.value)) }
        private static func digest(_ value: String) -> String { TranslationDigest.sha256(Data(value.utf8)) }
    }

    final class Ticket: Sendable {
        let key: Key
        private let active = Mutex(true)
        private let lease: StorageLease?
        init(key: Key, lease: StorageLease?) { self.key = key; self.lease = lease }
        var valid: Bool { active.withLock { $0 } && lease?.isActive != false }
        func revoke() { active.withLock { $0 = false } }
    }

    enum Retention: Equatable, Sendable {
        case reusable
        case offlineSnapshot
    }

    // The legacy on-disk representation is still used for ordinary reusable pages.
    // Snapshots must never satisfy an online read or renew their original one-hour lifetime.
    private struct OfflineSnapshot<Value: Codable>: Codable {
        let offlineSnapshot: Value
    }

    private struct FileRecord {
        let url: URL
        let bytes: Int
        let usedAt: Date
    }

    struct Mutation: Hashable, Sendable {
        let partition: String
        let gallery: String
        let id = UUID()
    }

    private let root: URL
    private let lease: StorageLease?
    private let now: @Sendable () -> Date
    private let lifetime: TimeInterval
    private static let maximumEntry = 2 * 1024 * 1024
    private var limit = 256 * 1024 * 1024
    private var records: [String: FileRecord]?
    private var pending: [Key: Ticket] = [:]
    private var mutations: Set<Mutation> = []

    init(root: URL, lease: StorageLease? = nil, lifetime: TimeInterval = 3600,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root.standardizedFileURL
        self.lease = lease
        self.lifetime = lifetime
        self.now = now
    }

    func load<Value: Codable & Sendable>(_ type: Value.Type, _ key: Key, offline: Bool = false) -> Value? {
        guard lease?.isActive != false, !isMutating(key) else { return nil }
        let path = url(key)
        do {
            try prepareIndex()
            guard let record = records?[path.path], now().timeIntervalSince(record.usedAt) < lifetime else {
                try remove(path)
                return nil
            }
            let bytes = try DownloadStorageFiles.read(path, limit: Self.maximumEntry)
            let decoder = JSONDecoder()
            if let snapshot = try? decoder.decode(OfflineSnapshot<Value>.self, from: bytes) {
                return offline ? snapshot.offlineSnapshot : nil
            }
            let value = try decoder.decode(type, from: bytes)
            guard !offline else { return value }
            let touched = now()
            try FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: path.path)
            records?[path.path] = FileRecord(url: path, bytes: bytes.count, usedAt: touched)
            return value
        } catch {
            try? remove(path)
            return nil
        }
    }

    func begin(_ key: Key) -> Ticket {
        let ticket = Ticket(key: key, lease: lease)
        guard !isMutating(key), ticket.valid else { ticket.revoke(); return ticket }
        pending.updateValue(ticket, forKey: key)?.revoke()
        return ticket
    }

    func finish(_ ticket: Ticket) -> Bool {
        guard pending[ticket.key] === ticket else { return false }
        pending[ticket.key] = nil
        ticket.revoke()
        return true
    }

    /// One bounded file read. The normal index still owns eviction and accounting.
    /// Ticket revocation also covers a clear or mutation during decoding.
    @concurrent nonisolated func librarySnapshot(_ ticket: Ticket, state: SessionState,
                                                japanese: Bool, completeTags: Bool) async -> LibrarySnapshot? {
        guard !Task.isCancelled, ticket.valid, ticket.key.gallery == Key.libraryFolder else { return nil }
        let path = url(ticket.key)
        guard let modified = try? path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now().timeIntervalSince(modified) < lifetime,
              let bytes = try? DownloadStorageFiles.read(path, limit: Self.maximumEntry),
              let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: bytes),
              snapshot.accepts(ticket.key, scope: state.scope, now: now(), japanese: japanese, completeTags: completeTags),
              !Task.isCancelled, ticket.valid else { return nil }
        return snapshot
    }

    func save<Value: Codable & Sendable>(_ value: Value, ticket: Ticket, retention: Retention = .reusable) {
        guard finish(ticket), !Task.isCancelled, lease?.isActive != false else { return }
        do {
            let encoder = JSONEncoder()
            let bytes = switch retention {
            case .reusable: try encoder.encode(value)
            case .offlineSnapshot: try encoder.encode(OfflineSnapshot(offlineSnapshot: value))
            }
            guard !bytes.isEmpty, bytes.count <= Self.maximumEntry, limit == 0 || bytes.count <= limit else { return }
            try prepareIndex()
            let target = url(ticket.key)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try StorageDocuments.write(bytes, to: target, atomic: true)
            let touched = now()
            records?[target.path] = FileRecord(url: target, bytes: bytes.count, usedAt: touched)
            try FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: target.path)
            try evict()
        } catch {
            // A disk failure must never prevent use of an already verified response.
        }
    }

    func discard(_ key: Key, ticket: Ticket? = nil) {
        if let ticket, !finish(ticket) { return }
        pending.removeValue(forKey: key)?.revoke()
        try? remove(url(key))
    }

    func beginMutation(_ request: GalleryRequest) -> Mutation {
        let mutation = Mutation(partition: Key.partition(request.scope.storage.accountID),
                                gallery: Key.gallery(request.reference.key.galleryID))
        mutations.insert(mutation)
        invalidate(partition: mutation.partition, gallery: Key.libraryFolder)
        invalidate(partition: mutation.partition, gallery: mutation.gallery)
        return mutation
    }

    func endMutation(_ mutation: Mutation) {
        invalidate(partition: mutation.partition, gallery: mutation.gallery)
        mutations.remove(mutation)
    }

    private func isMutating(_ key: Key) -> Bool {
        mutations.contains { $0.partition == key.partition && ($0.gallery == key.gallery || key.gallery == Key.libraryFolder) }
    }

    private func invalidate(partition: String, gallery: String) {
        revoke { $0.partition == partition && $0.gallery == gallery }
        let folder = root.appendingPathComponent(partition).appendingPathComponent(gallery)
        do { try removeFolder(folder) }
        catch { records = nil }
    }

    private func revoke(where matches: (Key) -> Bool) {
        for key in pending.keys.filter(matches) { pending.removeValue(forKey: key)?.revoke() }
    }

    func invalidateLibrary(account: AccountID) {
        invalidate(partition: Key.partition(account), gallery: Key.libraryFolder)
    }

    public func revokeInFlight(account: AccountID) {
        let partition = Key.partition(account)
        revoke { $0.partition == partition }
    }

    public func clear(account: AccountID) throws {
        try lease?.check()
        revokeInFlight(account: account)
        try removeFolder(root.appendingPathComponent(Key.partition(account)))
    }

    public func bytes(account: AccountID) throws -> Int64 {
        try lease?.check()
        try prepareIndex()
        let partition = Key.partition(account)
        return (records ?? [:]).values.reduce(0) { sum, record in
            record.url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == partition
                ? sum + Int64(record.bytes) : sum
        }
    }

    public func configure(mebibytes: Int) throws {
        try lease?.check()
        guard AppPreferences.cacheCapacityOptions.contains(mebibytes) else { throw AppError.invalidInput }
        limit = mebibytes * 1024 * 1024
        try prepareIndex()
        try evict()
    }

    private nonisolated func url(_ key: Key) -> URL {
        root.appendingPathComponent(key.partition).appendingPathComponent(key.gallery).appendingPathComponent(key.entry + ".json")
    }

    private func prepareIndex() throws {
        guard records == nil else { return }
        let files = FileManager.default
        if !files.fileExists(atPath: root.path) { records = [:]; return }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = files.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else {
            throw AppError.accessDenied
        }
        // Enumerated URLs can be absolute or use a different base than paths built from root.
        // Use the same filesystem path for indexing, loading and removing the cached file.
        let rootPrefix = root.path + "/"
        let resolvedPrefix = root.resolvingSymlinksInPath().path + "/"
        var result: [String: FileRecord] = [:]
        for case let url as URL in entries {
            guard let value = try? url.resourceValues(forKeys: keys) else { continue }
            if value.isSymbolicLink == true { entries.skipDescendants(); continue }
            guard value.isRegularFile == true, url.pathExtension == "json", let bytes = value.fileSize,
                  let usedAt = value.contentModificationDate else { continue }
            let discoveredPath = url.standardizedFileURL.path
            let path: String
            if discoveredPath.hasPrefix(rootPrefix) {
                path = discoveredPath
            } else if discoveredPath.hasPrefix(resolvedPrefix) {
                path = rootPrefix + discoveredPath.dropFirst(resolvedPrefix.count)
            } else {
                continue
            }
            result[path] = FileRecord(url: URL(fileURLWithPath: path), bytes: bytes, usedAt: usedAt)
        }
        records = result
    }

    private func evict() throws {
        var total = 0
        let date = now()
        let ordered = (records ?? [:]).values.sorted {
            $0.usedAt == $1.usedAt ? $0.url.path < $1.url.path : $0.usedAt < $1.usedAt
        }
        for record in ordered {
            if date.timeIntervalSince(record.usedAt) >= lifetime || record.bytes > Self.maximumEntry {
                try remove(record.url)
            } else {
                total += record.bytes
            }
        }
        for record in ordered where limit > 0 && total > limit {
            if records?[record.url.path] != nil {
                try remove(record.url)
                total -= record.bytes
            }
        }
    }

    private func remove(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {}
        records?.removeValue(forKey: url.path)
    }

    private func removeFolder(_ folder: URL) throws {
        try remove(folder)
        let prefix = folder.path + "/"
        records = records?.filter { !$0.key.hasPrefix(prefix) }
    }

    static func permits(_ response: HTTPResponse) -> Bool {
        retention(for: response, acceptsContentTypeVariant: false) == .reusable
    }

    static func detailRetention(for response: HTTPResponse, request: HTTPRequest) -> Retention? {
        guard request.method == .get, request.body == nil,
              !request.headers.keys.contains(where: { $0.lowercased() == "content-type" }) else { return nil }
        return retention(for: response, acceptsContentTypeVariant: true)
    }

    private static func retention(for response: HTTPResponse, acceptsContentTypeVariant: Bool) -> Retention? {
        guard response.status == 200 else { return nil }
        let control = ResponseClassifier.header("cache-control", in: response)?.lowercased() ?? ""
        let pragma = ResponseClassifier.header("pragma", in: response)?.lowercased() ?? ""
        let vary = ResponseClassifier.header("vary", in: response)?.lowercased() ?? ""
        let directives = control.split(separator: ",").compactMap {
            $0.split(separator: "=").first?.trimmingCharacters(in: .whitespaces)
        }
        guard !directives.contains("no-store"), vary.split(separator: ",").allSatisfy({
            let name = $0.trimmingCharacters(in: .whitespaces)
            return name == "accept-encoding" || (acceptsContentTypeVariant && name == "content-type")
        }) else { return nil }
        return directives.contains("no-cache") || pragma.contains("no-cache") ? .offlineSnapshot : .reusable
    }
}
