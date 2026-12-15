import Foundation
import Observation
import ErosCore

/// One ordered feed per scope/query; refresh tickets never change the account's storage identity.
@MainActor @Observable
public final class LibraryViewModel {
    public private(set) var items: [GallerySummary] = []
    public private(set) var lastPageKeys: Set<GalleryKey> = []
    public private(set) var pageEntrance: PageEntranceBatch<GalleryKey>?
    public private(set) var totalCount: GalleryResultCount?
    public var resultCountText: String { totalCount?.displayText ?? "网站未提供总数" }
    public private(set) var initialLoading = false
    public private(set) var refreshing = false
    public private(set) var loadingMore = false
    public private(set) var initialError: AppError?
    public private(set) var refreshError: AppError?
    public private(set) var paginationError: AppError?
    public private(set) var paginationNeedsRefresh = false
    /// Resets presentation only when changing query/scope or explicitly clearing.
    public private(set) var presentationRevision = UUID()
    public private(set) var pagesLoaded = 0
    public private(set) var loadedRankingRuleTags = false
    public var prefersJapaneseTitles: Bool { galleryTitleStyle() == .japanese }
    public var needsJapaneseTitles: Bool { prefersJapaneseTitles && hasLoaded && !loadedJapaneseTitles }
    public private(set) var duplicateCount = 0
    public private(set) var context: RequestContext?
    public private(set) var next: PageCursor?
    public var hasLoaded: Bool { context != nil }
    public var canLoadMore: Bool { next != nil && !initialLoading && !refreshing && !loadingMore }
    @ObservationIgnored var libraryPreviewAllowed: (([GallerySummary], AccountID, Bool) -> Bool)?
    public private(set) var showingSnapshot = false
    private let repository: any GalleryRepository
    private let galleryTitleStyle: () -> GalleryTitleStyle
    private let tracksPageAnchors: Bool
    private var pageAnchors: [GalleryKey: PageAnchors] = [:]
    private struct PageAnchors {
        let newer: PageCursor?
        let older: PageCursor?
    }
    private var loadedJapaneseTitles = false
    private var query = GalleryQuery()
    private var startPosition: GallerySearchPosition?
    private var imageSearch: GalleryImageSearch?
    private var revision = UUID()
    private var consumed: Set<String> = []
    private var firstTask: Task<PagedResult<GallerySummary>, any Error>?
    private struct FirstRequest: Equatable {
        let scope: SessionScope
        let query: GalleryQuery
        let position: GallerySearchPosition?
        let imageSearch: GalleryImageSearch?
        let requiresRankingRuleTags: Bool
        let prefersJapaneseTitles: Bool
    }
    private var firstRequest: FirstRequest?
    private var moreTask: Task<PagedResult<GallerySummary>, any Error>?
    public init(repository: any GalleryRepository, tracksPageAnchors: Bool = false,
                galleryTitleStyle: @escaping () -> GalleryTitleStyle = { .original }) {
        self.repository = repository
        self.tracksPageAnchors = tracksPageAnchors
        self.galleryTitleStyle = galleryTitleStyle
    }

    public func searchAnchor(for visible: GalleryKey?, toward direction: GallerySearchPosition.Direction) -> PageCursor? {
        guard let key = visible ?? items.first?.reference.key, let anchors = pageAnchors[key] else { return nil }
        return direction == .newer ? anchors.newer : anchors.older
    }

    private func rememberAnchors(_ page: PagedResult<GallerySummary>) {
        guard tracksPageAnchors else { return }
        let anchors = PageAnchors(newer: page.previous, older: page.next)
        for item in page.items where pageAnchors[item.reference.key] == nil {
            pageAnchors[item.reference.key] = anchors
        }
    }

    public func reset() {
        showingSnapshot = false
        presentationRevision = UUID()
        revision = UUID(); firstTask?.cancel(); moreTask?.cancel(); firstTask = nil; moreTask = nil
        items = []; lastPageKeys = []; totalCount = nil; context = nil; next = nil; consumed = []; pagesLoaded = 0; duplicateCount = 0
        pageEntrance = nil
        pageAnchors = [:]
        startPosition = nil
        imageSearch = nil
        loadedRankingRuleTags = false
        loadedJapaneseTitles = false
        initialLoading = false; refreshing = false; loadingMore = false
        firstRequest = nil; initialError = nil; refreshError = nil; paginationError = nil; paginationNeedsRefresh = false
    }
    /// Stop work when leaving a source, preserving accepted rows/cursor for a later return.
    public func suspend() {
        if showingSnapshot { reset(); return }
        revision = UUID(); firstTask?.cancel(); moreTask?.cancel(); firstTask = nil; moreTask = nil
        firstRequest = nil; initialLoading = false; refreshing = false; loadingMore = false
    }
    public func loadIfNeeded(scope: SessionScope, query: GalleryQuery = GalleryQuery(),
                             requiresRankingRuleTags: Bool = false, position: GallerySearchPosition? = nil,
                             imageSearch: GalleryImageSearch? = nil, coldLibrary: Bool = false) async {
        let needsTags = requiresRankingRuleTags && !loadedRankingRuleTags
        let needsNewMetadata = needsTags || needsJapaneseTitles
        guard context?.scope != scope || needsNewMetadata else { return }
        let request = FirstRequest(scope: scope, query: query, position: position, imageSearch: imageSearch,
            requiresRankingRuleTags: requiresRankingRuleTags, prefersJapaneseTitles: prefersJapaneseTitles)
        guard firstRequest != request else { return }
        await refresh(scope: scope, query: query, preservingItems: context?.scope == scope && needsNewMetadata,
                      requiresRankingRuleTags: requiresRankingRuleTags, position: position, imageSearch: imageSearch, coldLibrary: coldLibrary)
    }
    /// Library-source refreshes retain only accepted rows for the exact same scope/query.
    /// Search submissions keep their existing replacement behavior.
    public func refresh(scope: SessionScope, query: GalleryQuery = GalleryQuery(), preservingItems: Bool = false,
                        requiresRankingRuleTags: Bool = false, position: GallerySearchPosition? = nil,
                        imageSearch: GalleryImageSearch? = nil, coldLibrary: Bool = false) async {
        guard !Task.isCancelled else { return }
        let prefersJapaneseTitles = self.prefersJapaneseTitles
        let request = FirstRequest(scope: scope, query: query, position: position, imageSearch: imageSearch,
            requiresRankingRuleTags: requiresRankingRuleTags, prefersJapaneseTitles: prefersJapaneseTitles)
        if preservingItems, !showingSnapshot, firstTask != nil, firstRequest == request { return }
        let keepRows = preservingItems && context?.scope == scope && self.query == query &&
            startPosition == position && self.imageSearch == imageSearch
        let isRefresh = hasLoaded || refreshing
        if keepRows {
            pageEntrance = nil
            // Invalidate pagination before awaiting. A failed refresh must never
            // resurrect a cursor from the old response or accept its late append.
            revision = UUID(); firstTask?.cancel(); moreTask?.cancel()
            firstTask = nil; firstRequest = nil; moreTask = nil
            next = nil; consumed = []; loadingMore = false; paginationNeedsRefresh = true
            initialError = nil; refreshError = nil; paginationError = nil
        } else {
            reset()
        }
        let ticket = UUID(); revision = ticket
        initialLoading = !isRefresh; refreshing = isRefresh
        let requested = RequestContext(scope: scope, queryID: UUID())
        let repository = self.repository
        let task = Task { [weak self] in
            let input = try GalleryListRequest(query: query, context: requested, position: position,
                imageSearch: imageSearch, requiresRankingRuleTags: requiresRankingRuleTags,
                prefersJapaneseTitles: prefersJapaneseTitles)
            guard let gate = self?.libraryPreviewAllowed, let live = repository as? LiveGalleryRepository else {
                return try await repository.list(request: input)
            }
            guard coldLibrary && !keepRows else { return try await live.libraryFirstPage(input, preview: nil) }
            return try await live.libraryFirstPage(input) { [weak self] snapshot, read in
                guard let self, self.revision == ticket, self.firstRequest == request,
                      self.prefersJapaneseTitles == prefersJapaneseTitles, self.initialLoading,
                      !Task.isCancelled, read.valid, snapshot.expires > Date(),
                      gate(snapshot.items, scope.storage.accountID, requiresRankingRuleTags) else { return }
                self.showingSnapshot = true
                self.loadedJapaneseTitles = prefersJapaneseTitles || snapshot.items.allSatisfy { $0.sourceTitles != nil }
                self.loadedRankingRuleTags = requiresRankingRuleTags
                self.query = query
                self.context = requested
                self.appendUnique(snapshot.items)
                self.initialLoading = false
            }
        }
        firstTask = task; firstRequest = request
        defer { if revision == ticket { initialLoading = false; refreshing = false; firstTask = nil; firstRequest = nil } }
        do {
            let page = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation(); try page.validate(current: requested)
            guard revision == ticket else { return }
            try validateItems(page.items, scope: scope)
            let unchanged = showingSnapshot && items == page.items
            showingSnapshot = false
            self.query = query; context = requested; consumed = []; duplicateCount = 0
            if !unchanged { items = []; appendUnique(page.items) }
            startPosition = position
            self.imageSearch = imageSearch
            refreshError = nil; paginationNeedsRefresh = false
            loadedRankingRuleTags = requiresRankingRuleTags
            loadedJapaneseTitles = prefersJapaneseTitles || page.items.allSatisfy { $0.sourceTitles != nil }
            pageAnchors = [:]
            rememberAnchors(page)
            lastPageKeys = Set(page.items.map(\.reference.key)); next = page.next; pagesLoaded = 1
            totalCount = page.totalCount ?? (page.next == nil && page.previous == nil ? .exact(items.count) : nil)
            AppLog.shared.scheduleOperation(area: "browseSearch", phase: keepRows ? "refresh" : "load",
                outcome: .succeeded, request: requested.queryID)
        } catch {
            let outcome = AppOperationOutcome.ended(with: error)
            AppLog.shared.scheduleOperation(area: "browseSearch", phase: keepRows ? "refresh" : "load",
                outcome: revision == ticket ? outcome : .cancelled, request: requested.queryID)
            guard !(error is CancellationError), error as? AppError != .cancelled, revision == ticket else { return }
            if showingSnapshot {
                let failure = error as? AppError ?? .parseMismatch
                if failure.invalidatesLibrary {
                    reset()
                    initialError = failure
                } else {
                    refreshError = failure
                    paginationNeedsRefresh = true
                }
            } else if keepRows { refreshError = error as? AppError ?? .parseMismatch }
            else { initialError = error as? AppError ?? .parseMismatch }
        }
    }
    public func loadMore(trigger: PaginationTrigger = .manual) async {
        guard trigger.isAllowed, canLoadMore, !needsJapaneseTitles, let context, let cursor = next else { return }
        guard !consumed.contains(cursor.opaque.value) else { next = nil; paginationError = .parseMismatch; return }
        loadingMore = true; paginationError = nil; pageEntrance = nil
        let ticket = revision, repository = self.repository, query = self.query
        let imageSearch = self.imageSearch
        let requiresRankingRuleTags = loadedRankingRuleTags
        let prefersJapaneseTitles = self.prefersJapaneseTitles
        let task = Task {
            guard revision == ticket, trigger.beginRequest() else { throw CancellationError() }
            return try await repository.list(request: GalleryListRequest(query: query, context: context, cursor: cursor,
                imageSearch: imageSearch, requiresRankingRuleTags: requiresRankingRuleTags, prefersJapaneseTitles: prefersJapaneseTitles))
        }
        moreTask = task
        defer { if revision == ticket { loadingMore = false; moreTask = nil } }
        do {
            let page = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation(); try page.validate(current: context)
            guard revision == ticket, self.context == context else { return }
            try validateItems(page.items, scope: context.scope)
            let previousCount = items.count
            rememberAnchors(page)
            consumed.insert(cursor.opaque.value); appendUnique(page.items); lastPageKeys = Set(page.items.map(\.reference.key)); pagesLoaded += 1
            loadedJapaneseTitles = loadedJapaneseTitles && (prefersJapaneseTitles || page.items.allSatisfy { $0.sourceTitles != nil })
            if let following = page.next, consumed.contains(following.opaque.value) {
                next = nil; paginationError = .parseMismatch
            } else {
                next = page.next
                if let count = page.totalCount { totalCount = count }
                if next == nil && totalCount == nil { totalCount = .exact(items.count) }
            }
            if trigger.isAutomatic, next != nil, previousCount < items.count {
                pageEntrance = PageEntranceBatch(items[previousCount...].map(\.reference.key))
            }
            if paginationError != nil {
                AppLog.shared.scheduleOperation(area: "browseSearch", phase: "paginate",
                    outcome: .recovered(AppDiagnosticCode("PAGINATION_LOOP")), request: context.queryID)
            }
        } catch {
            AppLog.shared.scheduleOperation(area: "browseSearch", phase: "paginate",
                outcome: revision == ticket ? .ended(with: error) : .cancelled, request: context.queryID)
            guard !(error is CancellationError), error as? AppError != .cancelled else { return }
            if revision == ticket { paginationError = error as? AppError ?? .parseMismatch }
            // Failed cursors are not consumed; retry requests the same cursor.
        }
    }
    private func validateItems(_ values: [GallerySummary], scope: SessionScope) throws {
        for item in values { try item.reference.validate(scope: scope) }
    }
    private func appendUnique(_ values: [GallerySummary]) {
        var merged = items
        var duplicates = 0
        var indices = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.reference.key, $0.offset) })
        for item in values {
            if let index = indices[item.reference.key] {
                if merged[index] != item { merged[index] = item }
                duplicates += 1
            } else {
                indices[item.reference.key] = merged.count
                merged.append(item)
            }
        }
        items = merged
        duplicateCount += duplicates
    }
}
