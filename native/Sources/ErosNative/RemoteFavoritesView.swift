import SwiftUI
import UIKit
import ErosCore
import ErosServices

struct RemoteFavoritesView: View {
    @Environment(\.openGallery) private var openGallery
    @Namespace private var detailNamespace
    let model: RemoteFavoritesViewModel
    let previews: PreviewImageLoader
    let downloadLibrary: DownloadLibraryRepository
    let group: String?
    let titleQuery: String?
    let isCoveredByChild: @MainActor () -> Bool

    @State private var galleryDownloads = GalleryDownloadListState()
    @State private var pullRefreshing = false
    @State private var refreshAfterChild = false
    @State private var returnRefresh: ReturnRefresh?
    @ObservedObject private var rules = LocalRulesCatalog.shared
    @State private var showHidden = false
    @State private var hiddenBudget = HiddenPageBudget()
    @State private var nearEnd = false
    @State private var scrolledQuery: UUID?
    @ObservedObject private var preferences = PreferencesStore.shared
    @State private var automaticPagination = AutomaticPagination()
    @State private var pageEntrancePlayer = PageEntrancePlayer()

    private struct Selection: Equatable {
        let group: String?
        let titleQuery: String?
    }

    private struct LoadSelection: Equatable {
        let selection: Selection
        let prefersJapaneseTitles: Bool
    }

    private struct ReturnRefresh: Equatable {
        let id = UUID()
        let selection: Selection
    }

    private struct PageLoadID: Equatable {
        let query: UUID
        let pages: Int
        let cursor: PageCursor?
    }

    private struct HiddenLoadID: Equatable {
        let selection: Selection
        let page: PageLoadID
        let versions: String
        let showHidden: Bool
        let enabled: Bool
    }

    var body: some View {
        let selection = Selection(group: group, titleQuery: titleQuery)
        let loadSelection = LoadSelection(selection: selection, prefersJapaneseTitles: preferences.value.galleryTitleStyle == .japanese)
        let isCurrent = model.groupID == selection.group && model.titleQuery == selection.titleQuery
            && model.prefersJapaneseTitles == loadSelection.prefersJapaneseTitles
        let items = isCurrent ? model.items : []
        let error = isCurrent ? model.error : nil
        let initialLoading = !isCurrent || (model.pagesLoaded == 0 && error == nil)
        let page = PageLoadID(query: model.queryID, pages: model.pagesLoaded, cursor: model.next)
        let accountRules = rules.rules(model.scope.storage.accountID)
        let hidden = Set(items.filter { rules.decision($0, account: model.scope.storage.accountID).hidden }.map(\.reference.key))
        let lastPageHidden = isCurrent && !model.lastPageKeys.isEmpty && model.lastPageKeys.isSubset(of: hidden)
        let visibleItems = items.filter { showHidden || !hidden.contains($0.reference.key) }
        let batch = isCurrent ? model.pageEntrance : nil
        let entranceKeys = Set(batch?.items ?? []).subtracting(showHidden ? [] : hidden)
        let rowStatuses = galleryDownloads.rowStatuses(scope: model.scope)
        GalleryCollectionList(source: selection, didAppear: {
            pageEntrancePlayer.discard(model.pageEntrance)
            guard refreshAfterChild else { return }
            refreshAfterChild = false
            returnRefresh = ReturnRefresh(selection: selection)
        }) { presentation, viewport in
            LocalRuleListHeader(account: model.scope.storage.accountID, hidden: hidden.count, showHidden: $showHidden)
            if galleryDownloads.isUnavailable(scope: model.scope) {
                GalleryDownloadStatusUnavailable(retry: galleryDownloads.retry).background(NativeMainScrollAnchor())
            }
            if case let .mosaic(style, columns) = presentation, !visibleItems.isEmpty {
                GalleryMosaicLayout(style: style, columns: columns) {
                    ForEach(visibleItems, id: \.reference.key) { item in
                        let source = DetailTransitionSource(item: .gallery(item.reference.key), namespace: detailNamespace)
                        GalleryMosaicTile(summary: item, scope: model.scope, previews: previews, style: style,
                            source: source, downloadStatus: rowStatuses[item.reference.key.galleryID],
                            openDetail: { showDetail(item, source: source, viewport: viewport, presentation: presentation) }) {}
                        .pageEntrance(batch?.cue(for: item.reference.key, visible: entranceKeys), player: pageEntrancePlayer)
                        .background(GalleryFeedScrollAnchor(viewport: viewport, key: item.reference.key, presentation: presentation))
                    }
                }
                .background(NativeMainScrollAnchor())
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
                .id(GalleryCollectionRowID.artwork)
            } else {
                ForEach(visibleItems, id: \.reference.key) { item in
                    let status = rowStatuses[item.reference.key.galleryID]
                    let source = DetailTransitionSource(item: .gallery(item.reference.key), namespace: detailNamespace)
                    Button {
                        showDetail(item, source: source, viewport: viewport, presentation: presentation)
                    } label: {
                        CompactGalleryRow(summary: item, previews: previews, scope: model.scope, downloadStatus: status, detailSource: source)
                            .modifier(GalleryListRowStyle(showsSeparator: item.reference.key != visibleItems.last?.reference.key))
                    }.buttonStyle(.plain).galleryDownloadAccessibility(status).background(NativeMainScrollAnchor())
                    .pageEntrance(batch?.cue(for: item.reference.key, visible: entranceKeys), player: pageEntrancePlayer)
                    .background(GalleryFeedScrollAnchor(viewport: viewport, key: item.reference.key, presentation: .list))
                    .id(item.reference.key)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
            }
            if isCurrent, error != nil || page.pages > 0 && (!items.isEmpty || model.next != nil) {
                paginationFooter(page: page, lastPageHidden: lastPageHidden)
                    .background(NativeMainScrollAnchor())
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .overlay {
            if initialLoading && !pullRefreshing {
                ProgressView().allowsHitTesting(false)
            } else if items.isEmpty && !initialLoading && error == nil && model.next == nil {
                Text(titleQuery == nil ? "此分类暂无收藏" : "没有匹配的画廊标题")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Color(uiColor: .systemGroupedBackground))
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.isNearGalleryListEnd
        } action: { _, value in
            nearEnd = value
            scheduleNextPage(page, selection: selection)
        }
        .onScrollPhaseChange { _, phase in
            guard isCurrent, !initialLoading, phase == .tracking || phase == .interacting else { return }
            scrolledQuery = page.query
            scheduleNextPage(page, selection: selection)
        }
        .onChange(of: preferences.value.automaticallyLoadsNextPage) { _, enabled in
            if enabled { scheduleNextPage(page, selection: selection) }
            else { automaticPagination.cancelPending() }
        }
        .onChange(of: loadSelection) { automaticPagination.cancelPending() }
        .observeGalleryDownloads(galleryDownloads, repository: downloadLibrary, scope: model.scope,
            galleryIDs: Set(visibleItems.map { $0.reference.key.galleryID }))
        .task(id: model.scope.storage.accountID) { await rules.load(model.scope.storage.accountID) }
        .task(id: loadSelection) {
            // A returning cover must remain in the list until native zoom has
            // finished. Initial loads and changes of selection still run here.
            guard !refreshAfterChild else { return }
            await model.loadOnAppearance(group: selection.group, titleQuery: selection.titleQuery,
                prefersJapaneseTitles: loadSelection.prefersJapaneseTitles)
        }
        .task(id: returnRefresh) {
            guard let request = returnRefresh, request.selection == selection else { return }
            await model.loadOnAppearance(group: selection.group, titleQuery: selection.titleQuery, refreshAfterChild: true,
                prefersJapaneseTitles: loadSelection.prefersJapaneseTitles)
        }
        .onDisappear {
            nearEnd = false
            scrolledQuery = nil
            automaticPagination.cancel()
            returnRefresh = nil
            if isCoveredByChild() { refreshAfterChild = true }
        }
        .refreshable {
            pullRefreshing = true
            defer { pullRefreshing = false }
            await model.refresh(group: selection.group, titleQuery: selection.titleQuery,
                prefersJapaneseTitles: loadSelection.prefersJapaneseTitles)
        }
        .onChange(of: model.queryID) {
            hiddenBudget.reset()
            showHidden = false
            scrolledQuery = nil
            automaticPagination.cancelPending()
        }
        .onChange(of: accountRules) {
            hiddenBudget.reset()
            pageEntrancePlayer.discard(model.pageEntrance)
        }
        .onChange(of: showHidden) { pageEntrancePlayer.discard(model.pageEntrance) }
        .onChange(of: preferences.value.galleryListLayout) { pageEntrancePlayer.discard(model.pageEntrance) }
        .task(id: HiddenLoadID(selection: selection, page: page,
            versions: accountRules.map { $0.id.uuidString + String($0.version) }.joined(), showHidden: showHidden,
            enabled: preferences.value.automaticallyLoadsNextPage)) {
            guard page.query == model.queryID, page.pages == model.pagesLoaded else { return }
            if !lastPageHidden { hiddenBudget.reset() }
            if lastPageHidden { scheduleNextPage(page, selection: selection, allHidden: true) }
        }
        .nativeTabPage(nonScrolling: !initialLoading && items.isEmpty && error == nil && model.next == nil)
    }

    private func showDetail(_ summary: GallerySummary, source: DetailTransitionSource,
                            viewport: GalleryFeedViewport, presentation: GalleryFeedPresentation) {
        pageEntrancePlayer.discard(model.pageEntrance)
        openGallery(GalleryDetailRoute(reference: summary.reference, scope: model.scope, source: source, summary: summary,
            prepareNavigation: { viewport.prepareDetailReturn(in: presentation) }))
    }

    private func scheduleNextPage(_ page: PageLoadID, selection: Selection, allHidden: Bool = false) {
        guard !model.loading, page.cursor != nil else { return }
        let account = model.scope.storage.accountID
        let chargeBudget: (@MainActor () -> Bool)?
        if allHidden { chargeBudget = { hiddenBudget.consume(allHidden: true, hasNext: true) } }
        else { chargeBudget = nil }
        let trigger = PaginationTrigger.automatic(when: {
            guard preferences.value.automaticallyLoadsNextPage, !pullRefreshing, model.error == nil,
                  model.groupID == selection.group, model.titleQuery == selection.titleQuery,
                  model.prefersJapaneseTitles == (preferences.value.galleryTitleStyle == .japanese),
                  model.queryID == page.query, model.pagesLoaded == page.pages, model.next == page.cursor else { return false }
            let hidden = !showHidden && !model.lastPageKeys.isEmpty && model.items
                .filter { model.lastPageKeys.contains($0.reference.key) }
                .allSatisfy { rules.decision($0, account: account).hidden }
            if allHidden { return hidden && rules.snapshots[account] != nil }
            return nearEnd && scrolledQuery == page.query && !hidden
        }, consumeBudget: chargeBudget)
        automaticPagination.schedule(trigger) {
            await model.loadMoreIfCurrent(queryID: page.query, afterPage: page.pages, trigger: $0)
        }
    }

    private func paginationFooter(page: PageLoadID, lastPageHidden: Bool) -> some View {
        VStack(spacing: 4) {
            if let error = model.error {
                Text(error == .authenticationRequired || error == .staleSession
                    ? "请验证当前账号会话后重新打开。" : "网站收藏加载失败，请重试。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    hiddenBudget.reset()
                    Task { await model.retry() }
                } label: {
                    Text(model.retryNeedsRefresh ? "刷新列表" : "重试加载更多")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            } else if model.loading {
                GalleryListLoadingStatus(title: "正在加载更多…")
            } else if model.next != nil {
                Button {
                    hiddenBudget.reset()
                    Task { await model.loadMoreIfCurrent(queryID: page.query, afterPage: page.pages) }
                } label: {
                    Text(lastPageHidden && !showHidden ? "继续加载" : "加载更多")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            } else {
                Text("已到末页").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .multilineTextAlignment(.center)
        .buttonStyle(.borderless)
    }
}

struct WebsiteFavoriteButton: View {
    let isFavorite: Bool
    let busy: Bool
    let enabled: Bool
    let activate: @MainActor () -> Void
    let chooseGroup: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: isFavorite ? "heart.circle.fill" : "heart.circle")
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().controlSize(.mini) } }
            Text("网站").font(.caption2)
        }
        .frame(minWidth: 44, minHeight: 44)
        .foregroundStyle(.pink)
        .contentShape(Rectangle())
        .gesture(LongPressGesture(minimumDuration: 0.45).exclusively(before: TapGesture()).onEnded { value in
            switch value {
            case .first: chooseGroup()
            case .second: activate()
            }
        }, including: enabled ? .all : .none)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isFavorite ? "已加入网站收藏" : "网站收藏")
        .accessibilityAction { if enabled { activate() } }
        .accessibilityAction(named: "选择网站收藏夹") { if enabled { chooseGroup() } }
        .disabled(!enabled)
    }
}

struct RemoteFavoriteEditorView: View {
    let model: RemoteFavoriteEditorModel
    let reuseForm: Bool
    @State private var group: String?
    @State private var note = ""
    @State private var confirmRemove = false
    @State private var actionTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private enum Action {
        case refresh, save(FavoriteAction)
    }

    private var working: Bool { model.busy || actionTask != nil }

    var body: some View {
        NavigationStack {
            Form {
                if let form = model.form, group != nil {
                    Section {
                        Text(form.isFavorite ? "已加入网站收藏" : "尚未加入网站收藏")
                        Picker("收藏分类", selection: $group) {
                            ForEach(form.groups, id: \.id) { Label($0.title, systemImage: "folder").tag(Optional($0.id)) }
                        }
                        TextField("收藏备注", text: $note, axis: .vertical).lineLimit(3...6)
                    }.disabled(working || model.unconfirmed)
                    Section {
                        if form.isFavorite { Button("移除网站收藏", role: .destructive) { confirmRemove = true } }
                    }.disabled(working || model.unconfirmed)
                }
                if working { ProgressView("正在核验网站收藏…") }
                if let message = model.message { Text(message).foregroundStyle(.secondary) }
                Button {
                    perform(.refresh)
                } label: {
                    Text("刷新核验").appAccentForeground()
                }.disabled(working)
                Text("仅在点击保存或确认移除时修改网站收藏。本地收藏不受影响。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("网站收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("关闭") { dismiss() }.disabled(working) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { if let group { perform(.save(.add(groupID: group, note: note))) } }
                        .disabled(group == nil || working || model.unconfirmed)
                }
            }
            .interactiveDismissDisabled(working)
            .alert("从网站收藏中移除此画廊？", isPresented: $confirmRemove) {
                Button("移除网站收藏", role: .destructive) { perform(.save(.remove)) }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .task {
            if !reuseForm {
                guard await model.loadEditor() else { return }
            }
            if !Task.isCancelled { syncDraft() }
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
        }
    }

    private func syncDraft() {
        group = model.form?.initialGroupID
        note = model.form?.note ?? ""
    }

    private func perform(_ action: Action) {
        guard !working else { return }
        actionTask = Task {
            defer { if !Task.isCancelled { actionTask = nil } }
            switch action {
            case .refresh:
                let loaded = await model.load()
                guard !Task.isCancelled else { return }
                if loaded { syncDraft() } else { group = nil }
            case .save(let edit):
                guard await model.save(edit), !Task.isCancelled else { return }
                if case .add = edit { dismiss() } else { syncDraft() }
            }
        }
    }
}
