import SwiftUI
import ErosCore
import ErosServices

/// Each launch gets a fresh navigation identity, even for repeated terms.
struct SearchResultsRoute: Hashable {
    let id = UUID()
    let scope: SessionScope
    let terms: String
    let filters: SearchFilterSelection?
    let bookmark: QuickSearchBookmark?
    let position: GallerySearchPosition?
    let imageSearch: GalleryImageSearch?

    init(scope: SessionScope, terms: String, filters: SearchFilterSelection? = nil,
         position: GallerySearchPosition? = nil, imageSearch: GalleryImageSearch? = nil, bookmark: QuickSearchBookmark? = nil) {
        self.bookmark = bookmark
        self.scope = scope
        self.terms = terms
        self.filters = filters
        self.position = position
        self.imageSearch = imageSearch
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct OpenDetailSearchKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (String, SessionScope) -> Void = { _, _ in }
}

extension EnvironmentValues {
    var openDetailSearch: @MainActor @Sendable (String, SessionScope) -> Void {
        get { self[OpenDetailSearchKey.self] }
        set { self[OpenDetailSearchKey.self] = newValue }
    }
}

struct SearchToolContext: Identifiable {
    enum Action { case quickSearch, saveQuickSearch, jump, imageSearch }

    let id = UUID()
    let action: Action
    let scope: SessionScope
    let terms: String
    let filters: SearchFilterSelection
    let submission: UUID
    let visibleGallery: GalleryKey?
    var bookmark: QuickSearchBookmark? = nil
}

enum SearchPageSheet: Identifiable {
    case filters(SearchFilterSheetContext)
    case tool(SearchToolContext)

    var id: UUID {
        switch self {
        case .filters(let context): context.id
        case .tool(let context): context.id
        }
    }

    var scope: SessionScope {
        switch self {
        case .filters(let context): context.scope
        case .tool(let context): context.scope
        }
    }
}

struct SearchToolSheet: View {
    let context: SearchToolContext
    let services: AppContainer
    let isCurrent: @MainActor () -> Bool
    let onRun: @MainActor (QuickSearchPreset) throws -> Void
    let onJump: @MainActor (GallerySearchPosition.Target, GallerySearchPosition.Direction) async throws -> Void
    var onImageFound: (@MainActor (GalleryImageSearch) throws -> Void)? = nil

    var body: some View {
        switch context.action {
        case .quickSearch:
            QuickSearchSheet(scope: context.scope, services: services, initialFilters: context.filters,
                isCurrent: isCurrent, onRun: onRun)
        case .saveQuickSearch:
            QuickSearchEditor(scope: context.scope, services: services, terms: context.terms,
                filters: context.filters, bookmark: context.bookmark, isCurrent: isCurrent)
        case .jump:
            SearchJumpSheet(isCurrent: isCurrent, onJump: onJump)
        case .imageSearch:
            if let onImageFound {
                SearchImageSheet(scope: context.scope, service: services.imageSearch,
                    isCurrent: isCurrent, onFound: onImageFound)
            }
        }
    }
}

private enum SearchPage {
    case root(present: @MainActor (SearchPageSheet) -> Void, openResults: @MainActor (SearchResultsRoute) -> Void)
    case results(isCurrent: @MainActor () -> Bool)

    var isRoot: Bool {
        if case .root = self { return true }
        return false
    }
}

struct OnlineSearchView: View {
    @ObservedObject var model: OnlineLibraryModel
    @State private var searchNavigation = NativeSearchPage.Navigation()
    let presentSheet: @MainActor (SearchPageSheet) -> Void
    let openResults: @MainActor (SearchResultsRoute) -> Void

    var body: some View {
        Group {
            if model.localOnly && !model.profileSwitching {
                LocalOnlyContentView()
            } else if let error = model.preparationError {
                NativeStateView(title: "暂时无法搜索", message: error, symbol: "exclamationmark.triangle",
                    action: { Task { await model.refresh() } })
            } else if let search = model.search, let scope = model.state?.scope, let services = model.services {
                SearchContentView(search: search, searchNavigation: searchNavigation, scope: scope,
                    previews: model.previews, services: services, page: .root(present: presentSheet, openResults: openResults))
                    .onAppear { search.reloadSavedFilters(scope: scope) }
            } else {
                StartupActivity()
            }
        }
        .navigationTitle("搜索")
    }
}

struct SearchResultsView: View {
    @State private var search: SearchViewModel
    let previews: PreviewImageLoader
    let services: AppContainer
    let route: SearchResultsRoute
    let searchNavigation: NativeSearchPage.Navigation
    let isCurrent: @MainActor () -> Bool

    init(services: AppContainer, previews: PreviewImageLoader, route: SearchResultsRoute,
         searchNavigation: NativeSearchPage.Navigation, isCurrent: @escaping @MainActor () -> Bool) {
        self.services = services
        self.previews = previews
        self.route = route
        self.searchNavigation = searchNavigation
        self.isCurrent = isCurrent
        _search = State(initialValue: SearchViewModel(repository: services.galleries, preferences: SearchFilterPreferences(),
            galleryTitleStyle: { PreferencesStore.shared.value.galleryTitleStyle }))
    }

    var body: some View {
        SearchContentView(search: search, searchNavigation: searchNavigation, scope: route.scope,
            previews: previews, services: services,
            page: .results(isCurrent: isCurrent))
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                search.startResults(terms: route.terms, scope: route.scope, filters: route.filters,
                    position: route.position, imageSearch: route.imageSearch, bookmark: route.bookmark)
            }
            .nativeTabPage(routeID: route.id,
                nonScrolling: search.submittedTerms == nil ||
                    (search.results.hasLoaded && search.results.items.isEmpty && search.results.initialError == nil))
    }
}

private struct SearchContentView: View {
    private struct ResultLoad: Equatable {
        let submission: UUID
        let japaneseTitles: Bool
    }

    @Bindable var search: SearchViewModel
    @Bindable var searchNavigation: NativeSearchPage.Navigation
    @ObservedObject private var preferences = PreferencesStore.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var resultViewport = GalleryFeedViewport()
    let scope: SessionScope
    let previews: PreviewImageLoader
    let services: AppContainer
    let page: SearchPage
    @FocusState private var inputFocused: Bool
    @State private var showingAssistance = false
    @State private var draftOnDeparture: String?
    @State private var resultSheet: SearchPageSheet?
    @State private var filterError: String?

    var body: some View {
        Group {
            if search.submittedTerms != nil {
                let submission = search.submissionID
                OnlineFeedView(feed: search.results, site: scope.storage.site, previews: previews,
                    downloadLibrary: services.downloadLibrary,
                    refresh: { await search.refresh(scope: scope) },
                    emptyTitle: "没有搜索结果",
                    emptyMessage: search.imageSearch == nil ? "请调整关键词或搜索表达式后重新提交。" : "网站没有返回匹配的画廊。",
                    resultLabel: search.validationMessage ??
                        "筛选 \(search.appliedFilters.activeCount) · 结果 \(search.results.resultCountText)",
                    onResultTap: finishEditing,
                    onResultDrag: { search.stopRestoring(); finishEditing() },
                    searchViewport: resultViewport,
                    restoreBookmark: currentResultPage && !inputFocused ? search.restoring : nil,
                    finishBookmark: { found in search.finishRestoring(submission, found: found) })
                    .task(id: ResultLoad(submission: submission, japaneseTitles: preferences.value.galleryTitleStyle == .japanese)) {
                        await search.loadResultsIfNeeded(scope: scope, submission: submission)
                        if search.results.hasLoaded && search.results.items.isEmpty && search.results.initialError == nil {
                            search.finishRestoring(submission, found: false)
                        }
                    }
            } else {
                ContentUnavailableView("输入搜索内容", systemImage: "magnifyingglass",
                    description: Text(search.validationMessage ?? "输入后点击键盘上的搜索。支持关键词和网站搜索表达式。"))
                    .onTapGesture(perform: finishEditing)
            }
        }
        // Preserve list identity and scroll position, but don't draw results behind
        // the translucent keyboard while the editing surface is visible.
        .opacity(showingAssistance ? 0 : 1)
        .accessibilityHidden(showingAssistance)
        .allowsHitTesting(!showingAssistance)
        .overlay(alignment: .top) {
            if showingAssistance {
                SearchAssistOverlay(draft: search.draft, scope: scope, services: services, choose: submit)
            }
        }
        .background { Color(uiColor: .systemBackground).ignoresSafeArea() }
        .background(NativeSearchPage(navigation: searchNavigation))
        .searchable(text: $search.draft, isPresented: $searchNavigation.searchPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: "关键词或搜索表达式")
        .searchPresentationToolbarBehavior(page.isRoot ? .automatic : .avoidHidingContent)
        .searchFocused($inputFocused)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) { submit(search.draft) }
        .onChange(of: inputFocused) { _, focused in
            // System interruptions can remove focus without cancelling the search.
            if focused { showingAssistance = true }
        }
        .onChange(of: searchNavigation.searchPresented) { _, presented in
            if !presented { showingAssistance = false; searchNavigation.cancel() }
        }
        .onAppear(perform: restoreDraft)
        .onDisappear { search.stopRestoring(); leaveSearch() }
        .onChange(of: inputFocused) { if inputFocused { search.stopRestoring() } }
        .onChange(of: scope) {
            draftOnDeparture = nil
            finishEditing()
            searchNavigation.searchPresented = false
            resultSheet = nil
            filterError = nil
        }
        .onChange(of: currentResultPage) { _, isCurrent in
            if !isCurrent { search.stopRestoring() }
            // The existing filter sheet owns its draft and scroll while inactive.
            if !isCurrent, case .tool? = resultSheet { resultSheet = nil }
        }
        .sheet(item: $resultSheet, content: resultSheetContent)
        .alert("无法打开筛选", isPresented: Binding(get: { filterError != nil }, set: { if !$0 { filterError = nil } })) {
            Button("好", role: .cancel) { filterError = nil }
        } message: { Text(filterError ?? "") }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: presentFilter) {
                    Label("筛选 \(search.appliedFilters.activeCount)", systemImage: "line.3.horizontal.decrease")
                }
                .accessibilityLabel("高级筛选，已应用 \(search.appliedFilters.activeCount) 项")
                Menu {
                    Button("跳转至日期", systemImage: "calendar") { presentTool(.jump) }
                    if page.isRoot {
                        Button("图片搜索", systemImage: "photo") { presentTool(.imageSearch) }
                    }
                    Button("快速搜索", systemImage: "sparkle.magnifyingglass") { presentTool(.quickSearch) }
                    Button("添加至快速搜索", systemImage: "plus") { presentTool(.saveQuickSearch) }
                } label: {
                    Label("更多搜索操作", systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .accessibilityLabel("更多搜索操作")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("收起键盘", systemImage: "keyboard.chevron.compact.down", action: finishEditing)
            }
        }
    }

    private func submit(_ terms: String) {
        #if DEBUG
        NativeUITrace.shared.event("search.submit", ["root": page.isRoot,
            "scopeMatches": search.activeScope == scope, "length": terms.count,
            "focused": inputFocused, "presented": searchNavigation.searchPresented])
        #endif
        search.draft = terms
        if case .root(_, let openResults) = page {
            guard search.validateDraft(scope: scope) else { return }
            let route = SearchResultsRoute(scope: scope, terms: terms, filters: search.appliedFilters)
            searchNavigation.perform {
                // UIKit owns the push; closing its search presentation here starts a competing dismissal.
                // Preserve the draft; only a page removed from its native stack ends search.
                if draftOnDeparture == nil { draftOnDeparture = search.draft }
                finishEditing()
                openResults(route)
            }
        } else if search.submitDraft(scope: scope) != nil {
            finishEditing()
        }
    }

    private func finishEditing() {
        showingAssistance = false
        inputFocused = false
        // A new query on this page must not cancel or reset its native search field.
    }

    private func leaveSearch() {
        searchNavigation.finishDeparture()
        searchNavigation.cancel()
        if draftOnDeparture == nil { draftOnDeparture = search.draft }
        finishEditing()
        #if DEBUG
        NativeUITrace.shared.event("search.depart", ["length": draftOnDeparture?.count ?? 0])
        #endif
    }

    private func restoreDraft() {
        guard let draftOnDeparture else { return }
        searchNavigation.perform {
            // An interactive return may still be cancelled, and UIKit can clear its search field
            // while settling that transition. Restore only after this page is actually current.
            search.draft = draftOnDeparture
            self.draftOnDeparture = nil
            #if DEBUG
            NativeUITrace.shared.event("search.restore", ["length": search.draft.count])
            #endif
        }
    }

    private var currentResultPage: Bool {
        guard case .results(let isCurrent) = page else { return false }
        return search.activeScope == scope && isCurrent()
    }

    private func presentFilter() {
        do {
            present(.filters(SearchFilterSheetContext(scope: scope, draft: try search.filterDraft())))
        } catch {
            filterError = "当前筛选无法编辑，请重新打开搜索页。"
        }
    }

    private func presentTool(_ action: SearchToolContext.Action) {
        let editing = inputFocused || showingAssistance
        let terms = page.isRoot || editing ? search.draft : search.submittedTerms ?? ""
        let presentation = GalleryFeedPresentation(layout: preferences.value.galleryListLayout,
            compact: verticalSizeClass == .compact)
        let visible = (action == .jump || action == .saveQuickSearch) ? resultViewport.firstVisibleGallery(in: presentation) : nil
        present(.tool(SearchToolContext(action: action, scope: scope, terms: terms, filters: search.appliedFilters,
            submission: search.submissionID, visibleGallery: visible,
            bookmark: page.isRoot || editing ? nil : search.bookmark(for: visible, scope: scope))))
    }

    private func present(_ sheet: SearchPageSheet) {
        switch page {
        case .root(let present, _):
            finishEditing()
            present(sheet)
        case .results:
            guard currentResultPage, resultSheet == nil else { return }
            finishEditing()
            resultSheet = sheet
        }
    }

    @ViewBuilder private func resultSheetContent(_ sheet: SearchPageSheet) -> some View {
        let isCurrent = { @MainActor in
            resultSheet?.id == sheet.id && currentResultPage
        }
        switch sheet {
        case .filters(let filter):
            SearchFilterSheet(context: filter, preferencesMessage: search.preferencesMessage) { draft, scope in
                guard isCurrent() else { throw AppError.scopeMismatch }
                try search.applyFilters(draft, scope: scope)
            }
        case .tool(let tool):
            SearchToolSheet(context: tool, services: services, isCurrent: isCurrent, onRun: { preset in
                guard isCurrent(), search.submissionID == tool.submission else { throw AppError.scopeMismatch }
                try search.replay(preset, scope: tool.scope)
            }, onJump: { target, direction in
                guard isCurrent(), search.submissionID == tool.submission else { throw AppError.scopeMismatch }
                try await search.jump(target: target, direction: direction, visibleGallery: tool.visibleGallery,
                    scope: tool.scope, canApply: isCurrent)
            })
        }
    }
}
