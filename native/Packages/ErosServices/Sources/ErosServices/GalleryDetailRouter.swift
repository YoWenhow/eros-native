import Foundation
import ErosCore

public struct GalleryDetailReadSource: Sendable {
    public let request: GalleryRequest
    let repository: any GalleryRepository

    public init(request: GalleryRequest, repository: any GalleryRepository) {
        self.request = request
        self.repository = repository
    }
}

struct RoutedGalleryDetail: Sendable {
    let read: GalleryDetailRead
    var detail: GalleryDetail { read.detail }
    let source: GalleryDetailReadSource
}

/// Selects the read side of the detail screen. A different site never supplies mutation state.
public actor GalleryDetailRouter {
    private let sessions: SessionGuard
    private let ehSource: @Sendable (GalleryRequest) async throws -> GalleryDetailReadSource?
    private var exOnlyScope: SessionScope?
    private var exOnly: Set<GalleryReference> = []

    public init(sessions: any SessionProvider,
                ehSource: @escaping @Sendable (GalleryRequest) async throws -> GalleryDetailReadSource?) {
        self.sessions = SessionGuard(provider: sessions)
        self.ehSource = ehSource
    }

    func load(_ original: GalleryDetailReadSource, policy: PageReadPolicy = .preferCache) async throws -> RoutedGalleryDetail {
        let operation = UUID()
        do {
            let detail = try await loadRouted(original, policy: policy, logID: operation)
            AppLog.shared.scheduleOperation(area: "detail", phase: "load", outcome: .succeeded, request: operation)
            return detail
        } catch {
            AppLog.shared.scheduleOperation(area: "detail", phase: "load", outcome: .ended(with: error), request: operation)
            throw error
        }
    }

    private func loadRouted(_ original: GalleryDetailReadSource, policy: PageReadPolicy, logID: UUID) async throws -> RoutedGalleryDetail {
        let request = original.request
        let state = try await sessions.checkNetwork(request.scope)
        if exOnlyScope != request.scope {
            exOnlyScope = request.scope
            exOnly.removeAll()
        }
        if state.pageCacheAuthority.isOfflineOnly {
            // After a cold restore, only a fresh connection failure can authorize an EH snapshot.
            do {
                return try await fetchOriginal(original, policy: policy)
            } catch let error as AppError where error.isConnectionUnavailable && policy == .preferCache {
                guard let target = try await preferredSource(request) else { throw error }
                return try await fetchPreferred(target, for: request, policy: policy)
            }
        }
        if let target = try await preferredSource(request) {
            var absentOnEH = false
            var removalOnEH: AppError?
            do {
                return try await fetchPreferred(target, for: request, policy: policy)
            } catch let error as AppError {
                switch error {
                case .notFound, .httpStatus(404), .httpStatus(410): absentOnEH = true
                case .accessDenied, .authenticationRequired: break
                case .transport where error.isConnectionUnavailable && policy == .preferCache: break
                case .gallerySite(let issue):
                    if issue.indicatesRemoval {
                        absentOnEH = true
                        removalOnEH = error
                    }
                default: throw error
                }
                AppLog.shared.scheduleOperation(area: "detail", phase: "readFallback",
                    outcome: .recovered(AppDiagnosticCode.from(error)), request: logID)
            }
            try await sessions.checkNetwork(request.scope)
            let fallback: GalleryDetailRead
            do {
                fallback = try await fetch(original, policy: policy)
            } catch let error as AppError {
                try await sessions.checkNetwork(request.scope)
                switch error {
                case .notFound, .httpStatus(404), .httpStatus(410):
                    throw removalOnEH ?? error
                default:
                    throw error
                }
            }
            try await sessions.checkNetwork(request.scope)
            if absentOnEH, exOnlyScope == request.scope {
                if exOnly.count == 256 { exOnly.removeAll(keepingCapacity: true) }
                exOnly.insert(request.reference)
            }
            return RoutedGalleryDetail(read: fallback, source: original)
        }

        return try await fetchOriginal(original, policy: policy)
    }

    private func preferredSource(_ request: GalleryRequest) async throws -> GalleryDetailReadSource? {
        guard request.scope.storage.site == .ex, !exOnly.contains(request.reference),
              let target = try await ehSource(request) else { return nil }
        guard target.request.scope.storage.accountID == request.scope.storage.accountID,
              target.request.scope.storage.site == .eh,
              target.request.reference.key.galleryID == request.reference.key.galleryID,
              target.request.reference.token == request.reference.token else { throw AppError.scopeMismatch }
        return target
    }

    private func fetchPreferred(_ target: GalleryDetailReadSource, for request: GalleryRequest,
                                policy: PageReadPolicy) async throws -> RoutedGalleryDetail {
        let remote = try await fetch(target, policy: policy)
        try await sessions.checkNetwork(request.scope)
        let projected = try present(remote.detail, reference: request.reference)
        return RoutedGalleryDetail(read: GalleryDetailRead(detail: projected, capturedAt: remote.capturedAt,
            fromCache: remote.fromCache), source: target)
    }

    private func fetchOriginal(_ original: GalleryDetailReadSource, policy: PageReadPolicy) async throws -> RoutedGalleryDetail {
        let detail = try await fetch(original, policy: policy)
        try await sessions.checkNetwork(original.request.scope)
        return RoutedGalleryDetail(read: detail, source: original)
    }

    private func fetch(_ source: GalleryDetailReadSource, policy: PageReadPolicy) async throws -> GalleryDetailRead {
        let detail = try await source.repository.readDetail(request: source.request, policy: policy)
        try Task.checkCancellation()
        guard detail.detail.summary.reference == source.request.reference else { throw AppError.parseMismatch }
        return detail
    }

    private func present(_ detail: GalleryDetail, reference: GalleryReference) throws -> GalleryDetail {
        let original = detail.summary
        let summary = try GallerySummary(reference: reference, title: original.title, coverURL: original.coverURL,
            category: original.category, uploader: original.uploader, pageCount: original.pageCount, rating: original.rating,
            listTags: original.listTags, postedAt: original.postedAt, sourceTitles: original.sourceTitles,
            webtoonTagged: original.webtoonTagged)
        return GalleryDetail(summary: summary, originalTitle: detail.originalTitle, translatedTitle: detail.translatedTitle,
            tags: detail.tags, thumbnailPageCount: detail.thumbnailPageCount, availability: detail.availability,
            sourceTitles: detail.sourceTitles, infoMetadata: detail.infoMetadata)
    }
}
