import SwiftUI
import ErosCore
import ErosServices

extension EnvironmentValues {
    @Entry var isReaderPresented = false
}

struct OnlineHistoryView: View {
    let previews: PreviewImageLoader
    private let downloadLibrary: DownloadLibraryRepository
    @State private var galleryDownloads = GalleryDownloadListState()
    @Environment(\.openGallery) private var openGallery
    @Environment(\.openReader) private var openReader
    @Namespace private var detailNamespace
    @State private var history: HistoryViewModel
    @State private var query = ""
    private struct Search: Equatable { let text: String; let revision: UUID }
    @State private var confirmClear = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.isReaderPresented) private var readerPresented
    @Environment(\.galleryDownloadListsActive) private var tabActive
    @ObservedObject private var privacy = PrivacyController.shared
    @Environment(\.galleryTitleNetwork) private var titleNetwork
    init(services: AppContainer, scope: SessionScope, previews: PreviewImageLoader) {
        self.previews = previews
        downloadLibrary = services.downloadLibrary
        _history = State(initialValue: HistoryViewModel(database: services.database, sessions: services.sessions,
            scope: scope, repository: services.galleries, metadataNetworkAvailable: nil))
    }
    @ObservedObject private var rules = LocalRulesCatalog.shared
    var body: some View {
        let observeHistory = tabActive && phase == .active && !readerPresented && !privacy.locked
        // Restore the full list in the same update that hands the saved anchor back to the viewport.
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let visibleItems = (searching ? history.results : history.items).filter { !rules.decision($0.summary, account: history.scope.storage.accountID).hidden }
        let rowStatuses = galleryDownloads.rowStatuses(scope: history.scope)
        GalleryCollectionList(source: history.scope, searching: searching) { presentation, viewport in
            LocalRuleListHeader(account: history.scope.storage.accountID)
            if galleryDownloads.isUnavailable(scope: history.scope) {
                GalleryDownloadStatusUnavailable(retry: galleryDownloads.retry).background(NativeMainScrollAnchor())
            }
            if let error = history.error {
                Section {
                    Text(error == .staleSession ? "会话已变化，请返回后重新打开历史。" : "历史读取或修改失败，记录未清空，请重试。").background(NativeMainScrollAnchor())
                    Button {
                        Task { await history.load() }
                    } label: {
                        Text("重试").appAccentForeground()
                    }
                }
            }
            if case let .mosaic(style, columns) = presentation, !visibleItems.isEmpty {
                GalleryMosaicLayout(style: style, columns: columns) {
                    ForEach(visibleItems) { entry in
                        let scope = history.scope
                        let reference = entry.summary.reference
                        let source = DetailTransitionSource(item: .gallery(reference.key), namespace: detailNamespace)
                        let showDetail = {
                            openGallery(GalleryDetailRoute(reference: reference, scope: scope, source: source, summary: entry.summary))
                        }
                        let resume = { openReader(.online(reference, nil, scope, webtoonHint: entry.summary.knownWebtoon)) }
                        let remove: () -> Void = { Task { await history.remove(entry.id) } }
                        GalleryMosaicTile(summary: entry.summary, scope: scope, previews: previews, style: style,
                            source: source, downloadStatus: rowStatuses[entry.id],
                            accessibilityDetails: progressDescription(entry), loadsMissingTitles: false,
                            waitingForExternalTitle: history.isAwaitingMetadata(for: entry), openDetail: showDetail, openTitle: resume) {
                            Button("查看详情", systemImage: "info.circle", action: showDetail)
                            Button("继续阅读", systemImage: "book", action: resume)
                            Button("删除历史", systemImage: "trash", role: .destructive, action: remove)
                        }
                        .accessibilityAction(named: "继续阅读", resume)
                        .accessibilityAction(named: "删除历史", remove)
                        .modifier(VisibleHistoryMetadata(history: history, galleryID: entry.id))
                        .background(GalleryFeedScrollAnchor(viewport: viewport, key: entry.summary.reference.key, presentation: presentation))
                    }
                }
                .background(NativeMainScrollAnchor())
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
                .id(GalleryCollectionRowID.artwork)
            } else {
                ForEach(visibleItems) { entry in
                    let scope = history.scope
                    let source = DetailTransitionSource(item: .gallery(entry.summary.reference.key), namespace: detailNamespace)
                    let showDetail = {
                        openGallery(GalleryDetailRoute(reference: entry.summary.reference, scope: scope,
                            source: source, summary: entry.summary))
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        CompactHistoryRow(entry: entry, waitingForTitle: history.isAwaitingMetadata(for: entry),
                            previews: previews, scope: history.scope,
                            downloadStatus: rowStatuses[entry.summary.reference.key.galleryID],
                            detailSource: source, openCover: showDetail,
                            openReader: { openReader(.online(entry.summary.reference, nil, scope, webtoonHint: entry.summary.knownWebtoon)) })
                        HStack {
                            Text(progressDescription(entry))
                            Spacer()
                            Text(entry.progress.updatedAt, style: .relative)
                        }.font(.caption2).foregroundStyle(.secondary)
                    }.modifier(GalleryListRowStyle(showsSeparator: entry.id != visibleItems.last?.id))
                    .background(NativeMainScrollAnchor())
                    .background(GalleryFeedScrollAnchor(viewport: viewport, key: entry.summary.reference.key, presentation: .list))
                    .id(entry.summary.reference.key)
                    .background {
                        // Same background action pattern as downloads: gaps and progress continue reading.
                        Button { openReader(.online(entry.summary.reference, nil, scope, webtoonHint: entry.summary.knownWebtoon)) } label: {
                            Color.clear.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityHidden(true)
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    .task(id: history.metadataPass) { history.requestMetadata(entry.id) }
                    .onDisappear { history.cancelQueuedMetadata(entry.id) }
                    .swipeActions {
                        Button("删除", role: .destructive) { Task { await history.remove(entry.id) } }
                    }
                    .contextMenu {
                        Button("查看详情", systemImage: "info.circle", action: showDetail)
                        Button("删除历史", systemImage: "trash", role: .destructive) { Task { await history.remove(entry.id) } }
                    }
                }
            }
            if !history.metadataFailures.isEmpty {
                Button {
                    Task { await history.load() }
                } label: {
                    Text("部分标题或标签未能补齐，重试").appAccentForeground()
                }.font(.footnote)
            }
            if history.loading {
                GalleryListLoadingStatus(title: "正在读取历史…")
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Color(uiColor: .systemGroupedBackground))
        .overlay {
            if visibleItems.isEmpty && !history.loading && !history.changing && !history.searching && history.error == nil {
                Text(history.items.isEmpty ? "还没有阅读记录" : "没有匹配的阅读记录").foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .observeGalleryDownloads(galleryDownloads, repository: downloadLibrary, scope: history.scope,
            galleryIDs: Set(visibleItems.map { $0.summary.reference.key.galleryID }))
        .task(id: history.scope.storage.accountID) { await rules.load(history.scope.storage.accountID) }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "标题、作者或标签")
        .task(id: Search(text: query, revision: history.dataRevision)) {
            if searching {
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            }
            await history.search(query)
        }
        .navigationTitle("阅读历史").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { confirmClear = true }
                    .disabled(history.items.isEmpty || history.changing || history.loading)
            }
        }
        .alert("清空当前账号的全部阅读历史？", isPresented: $confirmClear) {
            Button("清空阅读历史", role: .destructive) { Task { await history.clear() } }
            Button("取消", role: .cancel) {}
        } message: { Text("将清空此账号在 EH 和 EX 的阅读历史与续读进度。") }
        .task(id: observeHistory) {
            guard !Task.isCancelled else { return }
            guard observeHistory else { history.stopMetadata(); return }
            await history.observeProgress()
        }
        .onChange(of: titleNetwork, initial: true) { _, status in
            switch status {
            case .checking: break
            case .online: history.setMetadataNetworkAvailability(true)
            case .offline: history.setMetadataNetworkAvailability(false)
            }
        }
        .refreshable { await history.load() }
        .onDisappear { history.stopMetadata() }
        .nativeTabPage(nonScrolling: !history.loading && history.items.isEmpty && history.error == nil)
    }
    private func progressDescription(_ entry: HistoryEntry) -> String {
        "第 \(entry.progress.index.displayNumber) / \(entry.summary.pageCount?.value ?? 0) 页 · \(modeName(entry.progress.readingMode))"
    }

    private func modeName(_ mode: ReadingMode) -> String {
        switch mode { case .leftToRight: "从左向右"; case .rightToLeft: "从右向左"; case .vertical: "连续纵向" }
    }
}

private struct VisibleHistoryMetadata: ViewModifier {
    let history: HistoryViewModel
    let galleryID: GalleryID
    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                isVisible = visible
                if !visible { history.cancelQueuedMetadata(galleryID) }
            }
            .task(id: isVisible ? history.metadataPass : nil) {
                if isVisible { history.requestMetadata(galleryID) }
            }
            .onDisappear { history.cancelQueuedMetadata(galleryID) }
    }
}

struct OnlineResumeView: View {
    let services: AppContainer
    let pipeline: ImagePipeline
    let previews: PreviewImageLoader
    let reference: GalleryReference
    let scope: SessionScope
    let webtoonHint: Bool?
    @State private var saved: ReadingProgress?
    @State private var failed = false
    @State private var retry = 0
    var body: some View {
        Group {
            if let saved {
                OnlineReaderView(services: services, pipeline: pipeline, previews: previews, reference: reference, index: saved.index, scope: scope, resume: saved, webtoonHint: webtoonHint)
            } else {
                ReaderPresentationStatus {
                    if failed {
                        NativeStateView(title: "无法恢复阅读进度", message: "记录可能已删除或会话已变化，请关闭后重试。", symbol: "clock.arrow.circlepath", action: { retry += 1 })
                    } else {
                        ProgressView("正在恢复阅读进度…")
                    }
                }
            }
        }.task(id: retry) {
            failed = false
            do {
                guard try await services.sessions.current().scope == scope else { throw AppError.staleSession }
                let value = try await services.history.load(galleryID: reference.key.galleryID, scope: scope.storage)
                try Task.checkCancellation()
                guard try await services.sessions.current().scope == scope, let value else { throw AppError.notFound }
                saved = value
            } catch is CancellationError {} catch { failed = true }
        }
    }
}
