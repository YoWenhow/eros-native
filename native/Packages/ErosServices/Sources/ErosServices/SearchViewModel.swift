import Foundation
import Observation
import ErosCore

/// Draft edits never send requests. Only explicit submission establishes a query.
@MainActor @Observable
public final class SearchViewModel {
    public var draft = "" {
        didSet { validationMessage = nil; if oldValue != draft { restoring = nil } }
    }
    public private(set) var submittedQuery: GalleryQuery?
    public var submittedTerms: String? { submittedQuery?.terms }
    public private(set) var imageSearch: GalleryImageSearch?
    public private(set) var appliedFilters = SearchFilterSelection()
    public private(set) var validationMessage: String?
    public private(set) var preferencesMessage: String?
    public private(set) var activeScope: SessionScope?
    public let results: LibraryViewModel
    public private(set) var submissionID = UUID()
    private let repository: any GalleryRepository
    private let history:SearchHistoryStore
    public private(set) var restoring: QuickSearchBookmark?
    public func stopRestoring() { restoring = nil }
    public func finishRestoring(_ id: UUID, found: Bool) {
        guard id == submissionID, restoring != nil else { return }
        restoring = nil
        if !found { validationMessage = "未找到原位置，可从快速搜索中选择从最新开始。" }
    }
    public func bookmark(for visible: GalleryKey?, scope: SessionScope) -> QuickSearchBookmark? {
        guard scope == activeScope, let visible, visible.site == scope.storage.site, imageSearch == nil,
              submittedQuery == appliedFilters.query(terms: draft), results.hasLoaded,
              !results.refreshing, !results.initialLoading, let item = results.items.first(where: { $0.reference.key == visible })
        else { return nil }
        return QuickSearchBookmark(summary: item)
    }
    private var position: GallerySearchPosition?
    private let preferences: SearchFilterPreferences?
    public init(repository: any GalleryRepository, preferences: SearchFilterPreferences? = nil,
                history: SearchHistoryStore = SearchHistoryStore(),
                galleryTitleStyle: @escaping () -> GalleryTitleStyle = { .original }) {
        results = LibraryViewModel(repository: repository, tracksPageAnchors: true, galleryTitleStyle: galleryTitleStyle)
        self.repository = repository
        self.preferences = preferences
        self.history = history
    }
    public func activate(scope: SessionScope) {
        guard activeScope != scope else { return }
        resetForScopeChange()
        activeScope = scope
        reloadSavedFilters(scope: scope)
    }

    /// The search entry reads the latest preferences after visiting a result page.
    /// A result keeps the filters with which it was submitted.
    public func reloadSavedFilters(scope: SessionScope) {
        guard activeScope == scope, submittedQuery == nil else { return }
        do {
            appliedFilters = try preferences?.load(scope: scope.storage) ?? SearchFilterSelection()
            preferencesMessage = nil
        } catch {
            appliedFilters = SearchFilterSelection()
            preferencesMessage = "已保存的筛选暂时无法读取，当前使用默认条件。重新应用可保存新条件。"
        }
    }

    /// Initialize a new result page once. Gallery tags use the saved filters for
    /// their scope, while a submission from the search entry carries its selection.
    public func startResults(terms: String, scope: SessionScope, filters: SearchFilterSelection?,
                             position: GallerySearchPosition? = nil, imageSearch: GalleryImageSearch? = nil, bookmark: QuickSearchBookmark? = nil) {
        guard activeScope == nil, imageSearch == nil || imageSearch?.scope == scope else { return }
        activate(scope: scope)
        if let filters { appliedFilters = filters }
        draft = terms
        let entry = bookmark?.site == scope.storage.site && imageSearch == nil ? bookmark : nil
        stageQuery(scope: scope, position: entry?.position ?? position, imageSearch: imageSearch)
        restoring = entry
    }
    /// A preset is a new submission on this page. It leaves saved defaults untouched.
    @discardableResult
    public func replay(_ preset: QuickSearchPreset, scope: SessionScope) throws -> UUID {
        guard activeScope == scope, submittedQuery != nil else { throw AppError.scopeMismatch }
        appliedFilters = preset.filters
        draft = preset.terms
        let entry = preset.bookmark(for: scope.storage.site)
        let submission = stageQuery(scope: scope, position: entry?.position)
        restoring = entry
        return submission
    }

    /// Resolve any required boundary for the root draft and its current filters.
    public func rootPosition(target: GallerySearchPosition.Target, direction: GallerySearchPosition.Direction,
                             terms: String, filters: SearchFilterSelection, scope: SessionScope) async throws -> GallerySearchPosition {
        guard activeScope == scope, submittedQuery == nil else { throw AppError.scopeMismatch }
        let dateStart = needsDateStartBoundary(target, direction: direction)
        let needsBoundary: Bool
        switch target {
        case .date: needsBoundary = dateStart
        case .offset: needsBoundary = true
        }
        var anchor: PageCursor?
        if needsBoundary {
            let context = RequestContext(scope: scope, queryID: UUID())
            let query = filters.query(terms: terms)
            let seed = try await repository.list(request: GalleryListRequest(query: query, context: context))
            try Task.checkCancellation()
            try seed.validate(current: context)
            guard activeScope == scope, submittedQuery == nil else { throw AppError.scopeMismatch }
            anchor = direction == .newer ? seed.previous : seed.next
            if dateStart, anchor == nil, let next = seed.next {
                anchor = try await dateStartBoundary(after: next, query: query, imageSearch: nil)
                guard activeScope == scope, submittedQuery == nil else { throw AppError.scopeMismatch }
            }
        }
        if dateStart, anchor == nil { throw AppError.invalidInput }
        let position = GallerySearchPosition(target: target, direction: direction, anchor: anchor)
        _ = try position.parameter()
        return position
    }

    @discardableResult
    public func jump(target: GallerySearchPosition.Target, direction: GallerySearchPosition.Direction,
                     visibleGallery: GalleryKey?, scope: SessionScope,
                     canApply: @MainActor () -> Bool = { true }) async throws -> UUID {
        guard activeScope == scope, canApply(), let query = submittedQuery else { throw AppError.scopeMismatch }
        let submission = submissionID
        let dateStart = needsDateStartBoundary(target, direction: direction)
        var anchor = results.searchAnchor(for: visibleGallery, toward: direction)
        if dateStart, anchor == nil, let next = results.searchAnchor(for: visibleGallery, toward: .older) {
            anchor = try await dateStartBoundary(after: next, query: query, imageSearch: imageSearch)
        }
        try Task.checkCancellation()
        guard activeScope == scope, submissionID == submission, canApply() else { throw AppError.scopeMismatch }
        if dateStart, anchor == nil { throw AppError.invalidInput }
        let position = GallerySearchPosition(target: target, direction: direction, anchor: anchor)
        _ = try position.parameter()
        return stageQuery(scope: scope, query: query, position: position, imageSearch: imageSearch)
    }

    private func needsDateStartBoundary(_ target: GallerySearchPosition.Target,
                                        direction: GallerySearchPosition.Direction) -> Bool {
        if case .date = target { return direction == .newer }
        return false
    }

    private func dateStartBoundary(after cursor: PageCursor, query: GalleryQuery,
                                   imageSearch: GalleryImageSearch?) async throws -> PageCursor? {
        // The site needs a nonempty previous-page cursor to seek the start of a day.
        let page = try await repository.list(request: GalleryListRequest(query: query, context: cursor.context,
                                                                          cursor: cursor, imageSearch: imageSearch))
        try Task.checkCancellation()
        try page.validate(current: cursor.context)
        return page.previous
    }

    public func filterDraft() throws -> SearchFilterDraft {
        try SearchFilterDraft(query: appliedFilters.query(terms: ""))
    }
    /// A stale sheet cannot change another session's preferences or results.
    public func saveFilters(_ value: SearchFilterDraft, scope: SessionScope) throws {
        guard activeScope == scope else { throw AppError.scopeMismatch }
        let selection = try SearchFilterSelection(draft: value)
        try preferences?.save(selection, scope: scope.storage)
        appliedFilters = selection
        validationMessage = nil
        preferencesMessage = nil
    }
    @discardableResult public func applyFilters(_ value: SearchFilterDraft, scope: SessionScope) throws -> UUID {
        try saveFilters(value, scope: scope)
        return stageQuery(scope: scope, imageSearch: imageSearch)
    }

    public func validateDraft(scope: SessionScope) -> Bool {
        guard activeScope == scope else { return false }
        let valid = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appliedFilters.activeCount > 0
        validationMessage = valid ? nil : "请输入搜索内容或设置筛选条件。"
        return valid
    }

    @discardableResult public func submitDraft(scope: SessionScope) -> UUID? {
        guard validateDraft(scope: scope) else { return nil }
        return stageQuery(scope: scope)
    }

    @discardableResult private func stageQuery(scope: SessionScope, query: GalleryQuery? = nil,
                                               position: GallerySearchPosition? = nil,
                                               imageSearch: GalleryImageSearch? = nil) -> UUID {
        let query = query ?? appliedFilters.query(terms: imageSearch == nil ? draft : "")
        restoring = nil
        self.position = position
        self.imageSearch = imageSearch
        if imageSearch == nil { history.record(query.terms, scope: scope.storage) }
        submittedQuery = query
        validationMessage = nil
        submissionID = UUID()
        results.reset()
        return submissionID
    }

    public func submit(scope: SessionScope) async {
        guard let submission = submitDraft(scope: scope) else { return }
        await refresh(scope: scope, submission: submission)
    }
    public func refresh(scope: SessionScope, submission expected: UUID? = nil) async {
        guard activeScope == scope, expected == nil || expected == submissionID, let query = submittedQuery else { return }
        await results.refresh(scope: scope, query: query, position: position, imageSearch: imageSearch)
    }
    public func loadResultsIfNeeded(scope: SessionScope, submission expected: UUID) async {
        guard activeScope == scope, expected == submissionID, let query = submittedQuery,
              results.initialError == nil else { return }
        await results.loadIfNeeded(scope: scope, query: query, position: position, imageSearch: imageSearch)
    }
    public func resetForScopeChange() {
        restoring = nil
        submissionID = UUID(); results.reset(); submittedQuery = nil; validationMessage = nil; preferencesMessage = nil
        activeScope = nil; appliedFilters = SearchFilterSelection(); position = nil; imageSearch = nil
    }
    public func clear() {
        restoring = nil
        submissionID = UUID(); draft = ""; results.reset(); submittedQuery = nil
        validationMessage = nil; position = nil; imageSearch = nil
    }
}
