import Foundation
import ErosCore

/// A lazy page catalogue. Only follows actual, scoped pagination links; never
/// guesses gallery page sizes or constructs image-page keys from an index.
public actor ReaderDocument {
    public nonisolated let reference: GalleryReference
    public nonisolated let scope: SessionScope
    private let repository: any GalleryRepository
    private let context: RequestContext
    private let pageReadPolicy: PageReadPolicy
    private let authorizeNetwork: (@Sendable () async throws -> Void)?
    private var summary: GallerySummary?
    private var detailArtists: [String] = []

    /// Only metadata from the existing catalogue response or the exact offline UUID.
    func readingArtists() async -> [String] {
        var values = detailArtists + (summary?.listTags ?? []).filter { $0.namespace == "artist" }.flatMap { $0.tags }
        if let local = repository as? DownloadedGalleryRepository,
           let item = try? await local.database.downloadLibraryItem(jobID: local.id, account: scope.storage.accountID),
           item.summary.reference.key.galleryID == reference.key.galleryID {
            values += item.metadata.artists
            if let job = try? await local.database.storedDownloadJob(jobID: local.id, account: scope.storage.accountID),
               let info = try? await local.coordinator.localGalleryInfo(job: job, scope: scope) {
                values += (info.tags ?? []).filter { $0.namespace == "artist" }.flatMap { $0.tags }
            }
        }
        return values
    }
    private var preparation: (id: UUID, task: Task<GallerySummary, any Error>)?
    private var consumers: [UUID: Set<UUID>] = [:]
    private func leave(_ id: UUID, ticket: UUID) {
        guard consumers[ticket]?.remove(id) != nil, consumers[ticket]?.isEmpty == true else { return }
        consumers[ticket] = nil
        if preparation?.id == ticket { preparation?.task.cancel(); preparation = nil }
        if batchID == ticket { batch?.cancel(); batch = nil; batchID = nil }
    }

    private func wait<T: Sendable>(_ task: Task<T, any Error>, ticket: UUID) async throws -> T {
        let id = UUID()
        consumers[ticket, default: []].insert(id)
        return try await withTaskCancellationHandler {
            let value = try await task.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { await self.leave(id, ticket: ticket) }
        }
    }
    private var pages: [PageIndex: ReaderPage] = [:]
    private var next: PageCursor?
    private var started = false
    private var consumed: [PageCursor] = []
    private var batch: Task<PagedResult<ReaderPage>, any Error>?
    private var batchID: UUID?
    private var selectedLocalFiles: Task<LocalReaderSelection, any Error>?
    private var localSelectionID: UUID?
    public init(reference: GalleryReference, scope: SessionScope, repository: any GalleryRepository,
                pageReadPolicy: PageReadPolicy = .uncached,
                authorizeNetwork: (@Sendable () async throws -> Void)? = nil) {
        self.reference = reference; self.scope = scope; self.repository = repository
        self.authorizeNetwork = authorizeNetwork
        self.pageReadPolicy = pageReadPolicy
        context = RequestContext(scope: scope, queryID: UUID())
    }
    func localSelection(using files: any LocalReaderFiles) async throws -> LocalReaderSelection {
        let task: Task<LocalReaderSelection, any Error>
        let id: UUID
        if let selectedLocalFiles, let localSelectionID {
            task = selectedLocalFiles
            id = localSelectionID
        } else {
            id = UUID()
            task = Task { try await files.selection(reference: reference, scope: scope.storage) }
            localSelectionID = id
            selectedLocalFiles = task
        }
        do { return try await task.value }
        catch {
            if localSelectionID == id { selectedLocalFiles = nil; localSelectionID = nil }
            throw error
        }
    }
    public func prepare() async throws -> GallerySummary {
        if let summary { return summary }
        let flight: (id: UUID, task: Task<GallerySummary, any Error>)
        if let preparation {
            flight = preparation
        } else {
            let task = Task {
                try await authorizeNetwork?()
                let detail = try await repository.readDetail(request: GalleryRequest(reference: reference, scope: scope), policy: pageReadPolicy).detail
                guard let count = detail.summary.pageCount, count.value > 0 else { throw AppError.parseMismatch }
                try Task.checkCancellation()
                detailArtists = detail.tags.filter { $0.namespace == "artist" }.flatMap { $0.tags }
                return detail.summary
            }
            flight = (UUID(), task)
            preparation = flight
        }
        let value: GallerySummary
        do { value = try await wait(flight.task, ticket: flight.id) }
        catch {
            if !Task.isCancelled, preparation?.id == flight.id {
                consumers[flight.id] = nil; preparation = nil
            }
            throw error
        }
        try Task.checkCancellation()
        if preparation?.id == flight.id {
            consumers[flight.id] = nil; preparation = nil
        } else if let summary { return summary }
        else { throw CancellationError() }
        summary = value
        return value
    }
    public func seed(_ cached: GallerySummary?) {
        if summary == nil, let cached, cached.reference == reference, (cached.pageCount?.value ?? 0) > 0 { summary = cached }
    }
    /// Reuse a page supplied by the current gallery detail.
    public func seed(_ page: ReaderPage, summary: GallerySummary?) {
        seed(summary)
        guard page.reference == reference, page.reference.key.site == scope.storage.site,
              let count = self.summary?.pageCount?.value, page.index.value < count,
              pages[page.index] == nil else { return }
        pages[page.index] = page
    }

    public func page(at index: PageIndex) async throws -> ReaderPage {
        let summary = try await prepare()
        guard index.value < summary.pageCount!.value else { throw AppError.invalidInput }
        while pages[index] == nil {
            try Task.checkCancellation()
            guard !started || next != nil else { throw AppError.notFound }
            let cursor = next
            let task: Task<PagedResult<ReaderPage>, any Error>
            let ticket: UUID
            if let batch, let batchID { task = batch; ticket = batchID } else {
                let request = try ReaderPagesRequest(reference: reference, context: context, cursor: cursor)
                ticket = UUID(); batchID = ticket
                task = Task {
                    try await authorizeNetwork?()
                    return try await repository.readReaderPages(request: request, policy: pageReadPolicy)
                }
                batch = task
            }
            let result: PagedResult<ReaderPage>
            do { result = try await wait(task, ticket: ticket) }
            catch {
                if !Task.isCancelled, batchID == ticket {
                    consumers[ticket] = nil; batch = nil; batchID = nil
                }
                throw error
            }
            try Task.checkCancellation()
            consumers[ticket] = nil
            // Another waiter may already have merged this same batch.
            if batchID == ticket {
                guard result.context == context, !result.items.isEmpty,
                      result.items.allSatisfy({ $0.reference == reference && $0.index.value < summary.pageCount!.value }),
                      result.next != cursor || result.next == nil,
                      result.next.map({ !consumed.contains($0) }) ?? true else {
                    batch = nil; batchID = nil
                    await AppLog.shared.record(.readerParseFailure, request: context.queryID, fields: [
                        .phase: .label("readerCatalogue"), .failureKind: .label("batchIdentityOrPagination"),
                        .pageIndex: .integer(index.value), .observedCount: .integer(result.items.count)
                    ])
                    throw AppError.parseMismatch
                }
                for page in result.items { pages[page.index] = page }
                if let cursor { consumed.append(cursor) }
                started = true; next = result.next
                batch = nil; batchID = nil
            }
            try Task.checkCancellation()
        }
        return pages[index]!
    }
}
