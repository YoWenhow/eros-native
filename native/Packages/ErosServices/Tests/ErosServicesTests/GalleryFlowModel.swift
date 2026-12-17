import Foundation
import Observation
import ErosCore
import ErosServices

/// Original repository harness. Late results cannot replace the current selection.
@MainActor @Observable
final class GalleryFlowModel {
    private(set) var list: PagedResult<GallerySummary>?
    private(set) var detail: GalleryDetail?
    private(set) var pages: PagedResult<ReaderPage>?
    private(set) var loading = false
    private(set) var error: AppError?
    private let repository: any GalleryRepository
    private var revision = UUID()
    init(repository: any GalleryRepository) { self.repository = repository }
    func reset() { revision = UUID();list = nil;detail = nil;pages = nil;error = nil;loading = false }
    func load(_ request: GalleryListRequest) async {
        let ticket = UUID();revision = ticket;loading = true;error = nil
        if list?.context != request.context { list = nil;detail = nil;pages = nil }
        defer { if revision == ticket { loading = false } }
        do { let result = try await repository.list(request: request);try Task.checkCancellation();if revision == ticket { list = result } }
        catch is CancellationError {}
        catch AppError.cancelled {}
        catch { if revision == ticket { self.error = error as? AppError ?? .parseMismatch } }
    }
    func open(_ request: ReaderPagesRequest) async {
        let ticket = UUID();revision = ticket;loading = true;error = nil;detail = nil;pages = nil
        defer { if revision == ticket { loading = false } }
        do {
            let selected = try await repository.detail(request: GalleryRequest(reference: request.reference,scope: request.context.scope))
            let result = try await repository.readerPages(request: request)
            try Task.checkCancellation()
            if revision == ticket { detail = selected;pages = result }
        } catch is CancellationError {}
        catch AppError.cancelled {}
        catch { if revision == ticket { self.error = error as? AppError ?? .parseMismatch } }
    }
}
