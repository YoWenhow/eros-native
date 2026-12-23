import Foundation
import Observation
import ErosCore

public struct GalleryHeaderRating: Equatable, Sendable {
    public let count: Int?
    public let value: Double?
    public let hasPersonalRating: Bool?
}

@MainActor @Observable public final class GalleryDetailViewModel {
    public private(set) var detail: GalleryDetail?
    public private(set) var unavailableSummary: GallerySummary?
    public private(set) var downloadMetadata: DownloadLibraryMetadata?
    public var downloadGalleryInfo: DownloadGalleryInfo? {
        guard let detail, let detailSite, let capturedAt = detailCapturedAt else { return nil }
        return DownloadGalleryInfo(detail: detail, sourceSite: detailSite, capturedAt: capturedAt)
    }
    public private(set) var metadataSaveFailed = false
    public private(set) var thumbnails: [GalleryThumbnail] = []
    public private(set) var thumbnailEntrance: PageEntranceBatch<Int>?
    private var detailCapturedAt: DownloadLibraryTimestamp?
    private var initialPreviewReference: GalleryReference?
    public private(set) var loading = false
    public private(set) var loadingMore = false
    public private(set) var error: AppError?
    public private(set) var thumbnailError: AppError?
    public private(set) var next: PageCursor?
    public private(set) var context: RequestContext?
    public private(set) var detailSite: Site?
    private var activeRating: (snapshot: GalleryInteractionSnapshot, preparation: GalleryRatingPreparation?, count: Int?)?
    public var ratingSnapshot: GalleryInteractionSnapshot? { activeRating?.snapshot ?? detail?.interaction }
    public var headerRating: GalleryHeaderRating {
        let snapshot = ratingSnapshot
        let personal = snapshot?.hasPersonalRating
        return GalleryHeaderRating(
            count: activeRating?.count ?? detail?.infoMetadata?.ratingCount?.value,
            value: personal == true ? snapshot?.personalRating : snapshot?.averageRating ?? detail?.summary.rating,
            hasPersonalRating: personal)
    }
    public var ratingPreparation: GalleryRatingPreparation? { activeRating?.preparation ?? detail?.ratingPreparation }
    private let repository: any GalleryRepository
    private let router: GalleryDetailRouter?
    private var previewSource: GalleryDetailReadSource?
    private let downloadLibrary: DownloadDetailMetadataService?
    private let now: @Sendable () -> DownloadLibraryTimestamp
    private var revision = UUID()
    private var lastRatingReceipt: ContinuousClock.Instant?
    private var consumed: Set<String> = []
    private var work: Task<Void, Never>?
    public init(repository: any GalleryRepository, downloadLibrary: DownloadDetailMetadataService? = nil,
                router: GalleryDetailRouter? = nil,
                now: @escaping @Sendable () -> DownloadLibraryTimestamp = { DownloadLibraryTimestamp(Int64(Date().timeIntervalSince1970 * 1000)) }) {
        self.repository = repository; self.downloadLibrary = downloadLibrary; self.router = router; self.now = now
    }
    public func reset() {
        revision = UUID(); work?.cancel(); work = nil; detail = nil; thumbnails = []; next = nil
        unavailableSummary = nil; downloadMetadata = nil; detailCapturedAt = nil; metadataSaveFailed = false; lastRatingReceipt = nil
        context = nil; detailSite = nil; previewSource = nil; activeRating = nil
        thumbnailEntrance = nil
        error = nil; thumbnailError = nil; loading = false; loadingMore = false; consumed = []
    }
    public func load(reference: GalleryReference, scope: SessionScope) async {
        await load(reference: reference, scope: scope, keepingSnapshot: false, policy: .preferCache)
    }

    public func refresh(reference: GalleryReference, scope: SessionScope) async {
        let sameGallery = detail?.summary.reference == reference && context?.scope == scope
        await load(reference: reference, scope: scope, keepingSnapshot: sameGallery, policy: .refresh)
    }

    private func load(reference: GalleryReference, scope: SessionScope, keepingSnapshot: Bool, policy: PageReadPolicy) async {
        guard !Task.isCancelled else { return }
        if keepingSnapshot {
            thumbnailEntrance = nil
            revision = UUID()
            work?.cancel()
            loadingMore = false
            error = nil
        } else {
            reset()
        }
        loading = true
        let ticket = revision
        let startedAt = ContinuousClock.now
        let capturedAt = now()
        let requested = RequestContext(scope: scope, queryID: UUID())
        if !keepingSnapshot { context = requested }
        let task = Task { [self] in
            defer { if revision == ticket { loading = false; work = nil } }
            do {
                var metadataTicket: DownloadDetailMetadataTicket?
                var captureFailed = false
                if let downloadLibrary {
                    do { metadataTicket = try await downloadLibrary.capture(reference: reference, scope: scope) }
                    catch is CancellationError { throw CancellationError() }
                    catch AppError.staleSession { throw AppError.staleSession }
                    catch { captureFailed = true }
                }
                try Task.checkCancellation()
                guard revision == ticket else { return }
                let request = try GalleryRequest(reference: reference, scope: scope)
                let source = GalleryDetailReadSource(request: request, repository: repository)
                let read: RoutedGalleryDetail
                if let router {
                    read = try await router.load(source, policy: policy)
                } else {
                    read = RoutedGalleryDetail(read: try await repository.readDetail(request: request, policy: policy), source: source)
                }
                let value = read.detail
                try Task.checkCancellation()
                guard revision == ticket else { return }
                guard value.summary.reference == reference else { throw AppError.parseMismatch }
                let metadata = try DownloadLibraryMetadata.from(detail: value, fetchedAt: read.read.fromCache ? read.read.capturedAt : now())
                let replacement: PagedResult<GalleryThumbnail>? = if keepingSnapshot {
                    try await readThumbnails(source: read.source, queryID: requested.queryID,
                        pageCount: value.summary.pageCount, cursor: nil, policy: policy)
                } else {
                    nil
                }
                if let downloadLibrary { try await downloadLibrary.check(scope: scope) }
                try Task.checkCancellation()
                guard revision == ticket else { return }

                // An older request can finish after a rating receipt has been accepted.
                guard acceptsRead(startedAt: startedAt) else { return }
                // A pull keeps the visible detail and its cursor until the new first page is ready.
                detail = value
                detailCapturedAt = read.read.fromCache ? read.read.capturedAt : capturedAt
                context = requested
                downloadMetadata = metadata
                metadataSaveFailed = captureFailed
                previewSource = read.source
                detailSite = read.source.request.scope.storage.site
                if detailSite == scope.storage.site { activeRating = nil }
                if let replacement {
                    consumed = []
                    applyThumbnails(replacement, cursor: nil)
                    initialPreviewReference = reference
                }

                if let downloadLibrary, let metadataTicket, !read.read.fromCache, detailSite == scope.storage.site {
                    do { try await downloadLibrary.apply(metadata, reference: reference, ticket: metadataTicket) }
                    catch is CancellationError { return }
                    catch { if revision == ticket { metadataSaveFailed = true } }
                }
                if !keepingSnapshot, revision == ticket, !Task.isCancelled {
                    await fetch(source: read.source, queryID: requested.queryID, cursor: nil, ticket: ticket, entrance: initialPreviewReference != reference)
                }
            } catch is CancellationError {} catch AppError.cancelled {} catch {
                guard revision == ticket, !Task.isCancelled, acceptsRead(startedAt: startedAt) else { return }
                let failure = error as? AppError ?? .parseMismatch
                self.error = failure
                if !keepingSnapshot, case .gallerySite(let issue) = failure, issue.indicatesRemoval,
                   let request = try? GalleryRequest(reference: reference, scope: scope) {
                    let summary = try? await repository.unavailableSummary(request: request)
                    guard revision == ticket, !Task.isCancelled, summary?.reference == reference else { return }
                    unavailableSummary = summary
                }
            }
        }
        work = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    public func loadMore(trigger: PaginationTrigger = .manual) async {
        guard trigger.isAllowed, !loading, !loadingMore, let source = previewSource, let context else { return }
        // A failed first thumbnail request may be retried independently of the detail.
        guard next != nil || (!trigger.isAutomatic && thumbnails.isEmpty && thumbnailError != nil) else { return }
        loadingMore = true; let ticket = revision, cursor = next
        thumbnailEntrance = nil
        let task = Task { [self] in
            defer { if revision == ticket { loadingMore = false; work = nil } }
            guard revision == ticket, trigger.beginRequest() else { return }
            await fetch(source: source, queryID: context.queryID, cursor: cursor, ticket: ticket, entrance: trigger.isAutomatic)
        }
        work = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private func fetch(source: GalleryDetailReadSource, queryID: UUID, cursor: PageCursor?, ticket: UUID,
                       entrance: Bool) async {
        thumbnailError = nil
        do {
            if let cursor, consumed.contains(cursor.opaque.value) { throw AppError.parseMismatch }
            let result = try await readThumbnails(source: source, queryID: queryID,
                pageCount: detail?.summary.pageCount, cursor: cursor)
            guard revision == ticket else { return }
            let previous = entrance ? Set(thumbnails.map(\.page.index.value)) : []
            applyThumbnails(result, cursor: cursor)
            if cursor == nil { initialPreviewReference = source.request.reference }
            if entrance {
                let added = thumbnails.map(\.page.index.value).filter { !previous.contains($0) }
                thumbnailEntrance = added.isEmpty ? nil : PageEntranceBatch(added)
            }
        } catch is CancellationError {} catch AppError.cancelled {} catch {
            if revision == ticket, !Task.isCancelled { thumbnailError = error as? AppError ?? .parseMismatch }
        }
    }

    private func readThumbnails(source: GalleryDetailReadSource, queryID: UUID,
                                pageCount: NonnegativeCount?, cursor: PageCursor?, policy: PageReadPolicy = .preferCache) async throws -> PagedResult<GalleryThumbnail> {
        let reference = source.request.reference
        let requested = RequestContext(scope: source.request.scope, queryID: queryID)
        let request = try ReaderPagesRequest(reference: reference, context: requested, cursor: cursor)
        let result = try await source.repository.readThumbnails(request: request, policy: policy)
        try Task.checkCancellation()
        try result.validate(current: requested)
        guard result.items.allSatisfy({ item in
            item.page.reference == reference && (pageCount.map { item.page.index.value < $0.value } ?? true)
        }) else { throw AppError.parseMismatch }
        return result
    }

    private func applyThumbnails(_ result: PagedResult<GalleryThumbnail>, cursor: PageCursor?) {
        var merged = cursor == nil ? [:] : Dictionary(uniqueKeysWithValues: thumbnails.map { ($0.page.index.value, $0) })
        for item in result.items { merged[item.page.index.value] = item }
        thumbnails = merged.values.sorted { $0.page.index.value < $1.page.index.value }
        if let cursor { consumed.insert(cursor.opaque.value) }
        if let following = result.next, consumed.contains(following.opaque.value) {
            next = nil
            thumbnailError = .parseMismatch
        } else {
            next = result.next
            thumbnailError = nil
        }
    }
    private func acceptsRead(startedAt: ContinuousClock.Instant) -> Bool {
        lastRatingReceipt.map { startedAt >= $0 } ?? true
    }

    public func acceptInteractionReadback(_ readback: GalleryInteractionReadback, scope: SessionScope) {
        let value = readback.detail
        guard context?.scope == scope, detail?.summary.reference == value.summary.reference,
              acceptsRead(startedAt: readback.startedAt) else { return }
        detail = value
        detailCapturedAt = now()
        downloadMetadata = try? DownloadLibraryMetadata.from(detail: value, fetchedAt: now())
        metadataSaveFailed = readback.metadataSaveFailed
    }

    public func acceptRatingRead(_ value: GalleryInteractionReadback, request: GalleryRequest) {
        guard context?.scope == request.scope, detail?.summary.reference == request.reference,
              value.detail.summary.reference == request.reference,
              acceptsRead(startedAt: value.startedAt) else { return }
        activeRating = (value.snapshot, value.detail.ratingPreparation, value.detail.infoMetadata?.ratingCount?.value)
    }

    public func acceptRating(_ update: GalleryRatingUpdate) {
        guard context?.scope == update.request.scope, let detail,
              detail.summary.reference == update.request.reference, acceptsRead(startedAt: update.receivedAt),
              let rated = try? detail.applyingRating(update.receipt, baseline: update.baseline) else { return }
        lastRatingReceipt = update.receivedAt
        activeRating = ((activeRating?.snapshot ?? update.baseline).applyingRating(update.receipt), update.preparation, update.receipt.ratingCount.value)
        self.detail = rated
    }
    public func readerPage(index: PageIndex) throws -> ReaderPage {
        guard let page = thumbnails.first(where: { $0.page.index == index })?.page else { throw AppError.notFound }
        return page
    }
}
