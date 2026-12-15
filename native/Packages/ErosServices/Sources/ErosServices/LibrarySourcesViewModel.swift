import Foundation
import Observation
import ErosCore

/// At most seven independent feeds, all belonging to one explicitly activated session.
/// F03b owns UI/selection persistence and must use these scoped operations for requests.
@MainActor @Observable
public final class LibrarySourcesViewModel {
    public private(set) var selected: LibrarySourceSelection = .browse
    public private(set) var activeScope: SessionScope?
    public private(set) var authenticated = false
    public private(set) var preferencesMessage: String?
    public private(set) var appliedFilters = SearchFilterSelection()
    public private(set) var filterPreferencesMessage: String?
    private var myTagsRevision:UInt64=0
    private let preferences: LibrarySourcePreferences?
    private let filterPreferences: SearchFilterPreferences?
    private let hasActiveTagRules: (AccountID) -> Bool
    private var coldPending = true
    private let feeds: [LibrarySourceSelection: LibraryViewModel]
    @ObservationIgnored private var stagedFilters: (id: UUID, selection: SearchFilterSelection)?

    public init(repository: any GalleryRepository, preferences: LibrarySourcePreferences? = nil,
                filterPreferences: SearchFilterPreferences? = nil,
                hasActiveTagRules: @escaping (AccountID) -> Bool = { _ in false },
                previewAllowed: @escaping ([GallerySummary], AccountID) -> Bool = { _, _ in true },
                galleryTitleStyle: @escaping () -> GalleryTitleStyle = { .original }) {
        self.preferences = preferences
        self.filterPreferences = filterPreferences
        self.hasActiveTagRules = hasActiveTagRules
        feeds = Dictionary(uniqueKeysWithValues: LibrarySourceSelection.all.map {
            let source = $0
            let feed = LibraryViewModel(repository: repository, galleryTitleStyle: galleryTitleStyle)
            feed.libraryPreviewAllowed = { rows, account, completeTags in
                if case .toplist = source, hasActiveTagRules(account) != completeTags { return false }
                return previewAllowed(rows, account)
            }
            return (source, feed)
        })
    }
    public var current: LibraryViewModel { state(for: selected) }
    public var requiresRankingRuleTags: Bool {
        guard case .toplist = selected, let account = activeScope?.storage.accountID else { return false }
        return hasActiveTagRules(account)
    }
    public func state(for source: LibrarySourceSelection) -> LibraryViewModel { feeds[source]! }

    /// Only the host session owner calls this; selecting a source cannot activate another scope.
    public func activate(scope: SessionScope, authenticated: Bool = false) {
        if activeScope == scope {
            if self.authenticated != authenticated { state(for: .watched).reset() }
            self.authenticated = authenticated
            return
        }
        if activeScope != nil { coldPending = false }
        reset(); activeScope = scope; self.authenticated = authenticated
        do {
            let restored = try preferences?.load(scope: scope.storage) ?? .browse
            selected = restored
        } catch { preferencesMessage = "已保存的来源无法恢复，当前使用浏览。重新选择来源可保存新偏好。" }
        do {
            appliedFilters = try filterPreferences?.load(scope: scope.storage) ?? SearchFilterSelection()
        } catch {
            filterPreferencesMessage = "已保存的资料库筛选无法读取。应用表单可保存新条件。"
        }
    }
    public var requiresLogin: Bool {
        selected == .watched && (!authenticated || current.initialError == .authenticationRequired || current.initialError == .staleSession || current.refreshError == .authenticationRequired || current.refreshError == .staleSession)
    }
    public func reset() {
        myTagsRevision=0
        stagedFilters = nil
        for feed in feeds.values { feed.reset() }
        selected = .browse; activeScope = nil; authenticated = false; preferencesMessage = nil
        appliedFilters = SearchFilterSelection()
        filterPreferencesMessage = nil
    }

    /// Persist the draft while the sheet can still display errors. Leave visible filters and feeds intact.
    public func stageFilters(_ draft: SearchFilterDraft, scope: SessionScope) throws -> UUID? {
        try validate(scope)
        guard selected.supportsLibraryFilters else { throw AppError.invalidInput }
        let selection = try SearchFilterSelection(draft: draft)
        guard selection != appliedFilters || filterPreferencesMessage != nil || stagedFilters != nil else { return nil }
        try filterPreferences?.save(selection, scope: scope.storage)
        let id = UUID()
        stagedFilters = (id, selection)
        return id
    }

    /// Consume the latest saved selection once, then let the caller reload the visible source.
    @discardableResult public func applyStagedFilters(_ id: UUID, scope: SessionScope) throws -> Bool {
        try validate(scope)
        guard let stagedFilters, stagedFilters.id == id else { return false }
        self.stagedFilters = nil
        filterPreferencesMessage = nil
        guard stagedFilters.selection != appliedFilters else { return false }
        coldPending = false
        appliedFilters = stagedFilters.selection
        state(for: .browse).reset()
        state(for: .watched).reset()
        return true
    }

    @discardableResult public func applyFilters(_ draft: SearchFilterDraft, scope: SessionScope) throws -> Bool {
        guard let id = try stageFilters(draft, scope: scope) else { return false }
        return try applyStagedFilters(id, scope: scope)
    }
    public func select(_ source: LibrarySourceSelection, scope: SessionScope) async throws {
        try validate(scope)
        try preferences?.save(source, scope: scope.storage)
        coldPending = false
        preferencesMessage = nil
        if selected != source { current.suspend(); selected = source }
        await loadValidated(scope: scope)
    }
    public func load(scope: SessionScope) async throws {
        try validate(scope)
        let cold = coldPending
        coldPending = false
        await loadValidated(scope: scope, cold: cold)
    }
    private func loadValidated(scope: SessionScope, cold: Bool = false) async {
        guard !requiresLogin else { return }
        await current.loadIfNeeded(scope: scope, query: selected.query(applying: appliedFilters),
                                   requiresRankingRuleTags: requiresRankingRuleTags, coldLibrary: cold)
    }
    public func refresh(scope: SessionScope) async throws {
        try validate(scope)
        guard selected != .watched || authenticated else { return }
        coldPending = false
        await current.refresh(scope: scope, query: selected.query(applying: appliedFilters), preservingItems: true,
                              requiresRankingRuleTags: requiresRankingRuleTags)
    }
    public func refreshWatchedAfterMyTags(revision:UInt64,scope:SessionScope) async throws {
        try validate(scope);guard revision>myTagsRevision else{return};myTagsRevision=revision
        state(for:.watched).reset()
        if selected == .watched,authenticated {await loadValidated(scope:scope)}
    }
    public func loadMore(scope: SessionScope, trigger: PaginationTrigger = .manual) async throws {
        try validate(scope)
        guard selected != .watched || authenticated else { return }
        if (requiresRankingRuleTags && !current.loadedRankingRuleTags) || current.needsJapaneseTitles {
            await loadValidated(scope: scope)
            return
        }
        // Consume only a cursor supplied by the current response. Never synthesize page+1.
        await current.loadMore(trigger: trigger)
    }
    private func validate(_ scope: SessionScope) throws {
        guard activeScope == scope else { throw AppError.scopeMismatch }
    }
}
