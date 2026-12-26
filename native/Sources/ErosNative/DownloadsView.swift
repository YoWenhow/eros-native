import SwiftUI
import ImageIO
import ErosCore
import ErosServices
import ErosPersistence

enum DownloadImageValidation {
    static func validate(_ data: Data) throws {
        func invalid(_ code: Int) -> NSError { NSError(domain: "ErosDownloadImageValidation", code: code) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { throw invalid(4101) }
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20000, height <= 20000, width * height <= 100_000_000 else { throw invalid(4103) }
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil else { throw invalid(4104) }
        // Query completion after forcing the lazy source to decode, not before inspecting it.
        guard CGImageSourceGetStatus(source) == .statusComplete else { throw invalid(4102) }
    }
}

private struct MoveDownloadRequest: Identifiable {
    let id=UUID()
    let items: [DownloadLibraryItem]
}

private struct DeleteDownloadsRequest: Identifiable {
    let id = UUID()
    let jobIDs: Set<UUID>
}

private struct MetadataRefreshRequest: Identifiable {
    let id=UUID()
    let jobIDs: Set<UUID>
}

private struct EPUBPickerRequest: Identifiable {
    let url: URL
    var id: URL { url }
}

struct DownloadsView: View {
    let coordinator: DownloadCoordinator
    let database: SQLiteDatabase
    let scope: SessionScope
    let sessions: any SessionProvider
    let metadataRefresh: DownloadMetadataRefreshService
    let openDownloadDetail: @MainActor (DownloadLibraryItem, DetailTransitionSource) -> Void
    let onSelectionModeChange: @MainActor (Bool) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appAccent) private var accent
    @Environment(\.downloadTabActive) private var tabActive
    @State private var visible=false
    @State private var model: DownloadLibraryViewModel
    @Environment(\.openGallery) private var openGallery
    @Environment(\.openReader) private var openReader
    @Namespace private var detailNamespace
    @Namespace private var galleryNamespace
    @State private var conversion: DownloadConversionRequest?
    @State private var deleting: UUID?
    @State private var deleteRequest: DeleteDownloadsRequest?
    @State private var deletingSelection = false
    @State private var selectionDeleteFailures = 0
    @State private var editMode: EditMode = .inactive
    private var selecting: Bool { editMode == .active }
    @State private var moveRequest: MoveDownloadRequest?
    @State private var moveSucceeded=false
    @State private var metadataRequest:MetadataRefreshRequest?
    @State private var epubJob: DownloadLibraryItem?
    // Retain the export source until the picker finishes dismissing.
    @State private var preparedEPUB: PreparedDownloadEPUB?
    @State private var epubPickerRequest: EPUBPickerRequest?
    @State private var epubFailure: String?
    init(coordinator: DownloadCoordinator, database: SQLiteDatabase, repository: DownloadLibraryRepository,
        scope: SessionScope, sessions: any SessionProvider, target: DownloadLibraryTarget = .all,
        metadataRefresh: DownloadMetadataRefreshService,
        openDownloadDetail: @escaping @MainActor (DownloadLibraryItem, DetailTransitionSource) -> Void,
        onSelectionModeChange: @escaping @MainActor (Bool) -> Void) {
        self.coordinator = coordinator
        self.database = database
        self.scope = scope
        self.sessions = sessions
        self.metadataRefresh = metadataRefresh
        self.openDownloadDetail = openDownloadDetail
        self.onSelectionModeChange = onSelectionModeChange
        _model = State(initialValue: DownloadLibraryViewModel(repository: repository, controls: coordinator,
            sessions: sessions, scope: scope, target: target,
            initialSnapshot: repository.preparedSnapshot(target: target, scope: scope)))
    }

    private var title: String {
        switch model.target {
        case .all: "全部下载"
        case .unfiled: "未分组"
        case .unfinished: "正在下载"
        case .folder(let id): model.folders.first { $0.id == id }?.displayName.value ?? "文件夹"
        }
    }
    @ObservedObject private var rules = LocalRulesCatalog.shared
    @ObservedObject private var imageBlocks = ImageBlockCatalog.shared
    @State private var blockRefreshFailed = false
    @State private var reading = ReadingListState()
    @State private var filters = DownloadFilters()
    @ObservedObject private var translations = TranslationSettingsModel.shared
    @State private var names: [TagTranslationKey: String] = [:]
    @State private var namesRevision: String?
    private struct Catalog: Equatable {
        let scope: SessionScope
        let version: String?
        let revision: UUID?
    }
    private struct ReadingRequest: Equatable {
        let scope: SessionScope
        let ids: Set<GalleryID>
        let active: Bool
    }
    @State private var titleQuery = ""
    @State private var filterDownloads = false
    @State private var batchContext = UUID()
    private var normalizedTitleQuery: String { titleQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var queriedItems: [DownloadLibraryItem] {
        let term = normalizedTitleQuery
        guard filters != DownloadFilters() || !term.isEmpty else { return model.items }
        let labels = namesRevision == translations.lookupRevision ? names : [:]
        return model.items.filter { item in
            let read = filters.hasRecord == nil ? nil : reading.hasRecord(item.summary.reference.key.galleryID, scope: scope)
            return filters.includes(item, read: read, query: term, names: labels)
        }
    }
    private var presentedItems: [DownloadLibraryItem] {
        queriedItems.filter { !filterDownloads || !rules.decision($0.summary, account: scope.storage.accountID).hidden }
    }
    private var selectedItems: [DownloadLibraryItem] {
        presentedItems.filter { model.selection.contains($0.jobID) }
    }

    private var selectionActionsDisabled: Bool {
        deletingSelection || !model.busyIDs.isEmpty || model.selection.isEmpty
    }

    private var initialLoading: Bool {
        !model.hasLoaded && model.error == nil
    }

    private var downloadList: some View {
        let items = presentedItems
        return List(selection: Binding(get: { model.selection }, set: { ids in
            if selecting, !deletingSelection, !model.batching { model.setSelection(ids) }
        })) {
            if blockRefreshFailed {
                Text("屏蔽页进度刷新失败，请重试。").foregroundStyle(.red).background(NativeMainScrollAnchor())
                Button {
                    Task { await refreshBlockedProgress() }
                } label: {
                    Text("刷新屏蔽页进度").appAccentForeground()
                }
                    .selectionDisabled()
            }
            if filterDownloads {
                LocalRuleListHeader(account: scope.storage.accountID)
            }
            if let error = model.error {
                let message = error == .primaryHasRetainedCopies
                    ? "此任务有历史保留副本。请打开下载详情，先将要保留的副本设为主任务。"
                    : "操作或刷新未完成；会话变化后请重新打开。"
                Text(message).foregroundStyle(.red).background(NativeMainScrollAnchor())
                Button {
                    Task { await model.refresh(force:true) }
                } label: {
                    Text("重试").appAccentForeground()
                }
                    .selectionDisabled()
            }
            if model.items.isEmpty, normalizedTitleQuery.isEmpty, !initialLoading, model.error == nil,
               model.target == .all || model.target == .unfiled {
                Text("还没有下载。在画廊详情点击“下载画廊”。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .background(NativeMainScrollAnchor())
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            ForEach(items,id:\.jobID) { item in
                let detailSource = DetailTransitionSource(item: .download(item.jobID), namespace: detailNamespace)
                let gallerySource = DetailTransitionSource(item: .download(item.jobID), namespace: galleryNamespace)
                CompactDownloadRow(item: item, coordinator: coordinator, scope: scope, selecting: selecting,
                    galleryDetailSource: gallerySource, downloadDetailSource: detailSource, openCover: {
                    let reference = item.summary.reference.onSite(scope.storage.site)
                    openGallery(GalleryDetailRoute(reference: reference, scope: scope, source: gallerySource, download: item))
                }, openReader: { open(item) }, controlBusy: model.batching || model.busyIDs.contains(item.jobID), control: { operate(item) })
                .modifier(GalleryListRowStyle(showsSeparator: item.jobID != items.last?.jobID, hasTrailingControl: !selecting))
                .background(NativeMainScrollAnchor())
                .background {
                    if !selecting {
                        Button { open(item) } label: {
                            Color.clear.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityHidden(true)
                    }
                }
                .tag(item.jobID)
                .contextMenu { if !selecting && !model.batching { rowActions(item) } }
                .menuOrder(.fixed)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !selecting && !model.batching {
                        Button("删除", systemImage: "trash") { deleting = item.jobID }.tint(.red).disabled(model.busyIDs.contains(item.jobID))
                        Button("移动", systemImage: "folder") { beginMove([item]) }.tint(.orange).disabled(!model.busyIDs.isEmpty)
                        if item.sourceKind == .pages || item.state != .completed {
                            Button(DownloadStateMachine.restartable(item.state) ? "暂停" : (item.state == .completed ? "校验补齐" : "继续"), systemImage: DownloadStateMachine.restartable(item.state) ? "pause" : "play") {
                                operate(item)
                            }.tint(.blue).disabled(model.busyIDs.contains(item.jobID))
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
    }
    private var downloadPresentation: some View {
        downloadList
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .overlay {
            if initialLoading {
                ProgressView()
                    .accessibilityLabel("正在读取下载")
                    .allowsHitTesting(false)
            } else if model.hasLoaded, model.error == nil {
                if filters.hasRecord != nil && reading.failed {
                    Text("暂时无法读取阅读记录").foregroundStyle(.secondary).allowsHitTesting(false)
                } else if (!normalizedTitleQuery.isEmpty || (filters != DownloadFilters() && !model.items.isEmpty)), presentedItems.isEmpty {
                    Text("没有匹配的下载").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                } else if model.target == .unfinished, model.items.isEmpty {
                    Text("没有未完成的下载").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                } else if case .folder = model.target, model.items.isEmpty {
                    Text("空文件夹").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden).background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selecting)
        .searchable(text: $titleQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "按标题或标签查询")
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) { selectAllButton }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if selecting {
                    Button(role: .confirm) { setSelecting(false) } label: {
                        Label("完成选择", systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .tint(accent.resolvedTint)
                    .disabled(deletingSelection || model.batching)
                } else {
                    actionsMenu
                }
            }
            if selecting {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("移动", systemImage: "folder") { beginMove(selectedItems) }
                        .labelStyle(.iconOnly)
                        .disabled(selectionActionsDisabled)
                    selectionControl(.resume, title: "继续任务", icon: "play")
                    selectionControl(.pause, title: "暂停任务", icon: "pause")
                    selectionControl(.cancel, title: "取消任务", icon: "xmark.circle")
                    Button("删除", systemImage: "trash") {
                        let ids = Set(selectedItems.map(\.jobID))
                        if !ids.isEmpty { deleteRequest = DeleteDownloadsRequest(jobIDs: ids) }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(selectionActionsDisabled)
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
            }
        }
        .environment(\.editMode, $editMode)
    }
    private var downloadDialogs: some View {
        downloadPresentation
        .sheet(item: $conversion) { request in
            DownloadConversionSheet(request: request, scope: scope, database: database, coordinator: coordinator)
        }
        .sheet(item:$moveRequest,onDismiss:{
            if moveSucceeded { setSelecting(false) }
            model.markDirty(); updateActivity()
        }) { request in
            MoveDownloadsSheet(items:request.items,database:database,sessions:sessions,scope:scope) { moveSucceeded=true }
        }
        .sheet(item:$metadataRequest,onDismiss:{
            model.markDirty(); updateActivity()
        }) { request in
            DownloadMetadataRefreshSheet(jobIDs: request.jobIDs, scope: scope, service: metadataRefresh)
        }
        .sheet(item: $epubPickerRequest, onDismiss: finishEPUB) { request in
            DownloadEPUBPicker(url: request.url) {
                if epubPickerRequest?.id == request.id { epubPickerRequest = nil }
            }
        }
        .alert("无法导出 EPUB", isPresented: Binding(
            get: { epubFailure != nil }, set: { if !$0 { epubFailure = nil } }
        )) {
            Button("好", role: .cancel) { epubFailure = nil }
        } message: {
            Text(epubFailure ?? "")
        }
        .onChange(of:metadataRequest?.id) { updateActivity() }
        .onChange(of:moveRequest?.id) { if moveRequest != nil { updateActivity() } }
        .onChange(of:filterDownloads) { setSelecting(false) }
        .onChange(of:model.target) { setSelecting(false) }
        .alert("删除此任务及其已下载文件？", item: $deleting) { id in
            Button("删除下载及图片", role: .destructive) { Task { await model.operate(.delete, id: id) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("阅读历史、收藏和文件夹会保留。若有历史副本，请先在下载详情确认新的主任务。")
        }
        .alert("删除所选下载及其文件？", item: $deleteRequest) { request in
            Button("删除 \(request.jobIDs.count) 项", role: .destructive) {
                deleteSelection(request)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("阅读历史、收藏和文件夹会保留。若有历史副本，请先在下载详情确认新的主任务。")
        }
        .alert("有 \(selectionDeleteFailures) 项未能删除", isPresented: Binding(
            get: { selectionDeleteFailures > 0 },
            set: { if !$0 { selectionDeleteFailures = 0 } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查仍在列表中的任务。若有历史副本，请先在下载详情确认新的主任务。")
        }
    }
    @concurrent private static func translationKeys(_ items: [DownloadLibraryItem]) async -> Set<TagTranslationKey> {
        var keys: Set<TagTranslationKey> = []
        for item in items {
            if Task.isCancelled { return [] }
            keys.formUnion(item.searchKeys)
        }
        return keys
    }

    private var filteredDialogs: some View {
        let catalog = Catalog(scope: scope, version: translations.lookupRevision,
            revision: translations.lookupRevision == nil || normalizedTitleQuery.isEmpty ? nil : model.itemsRevision)
        let request = ReadingRequest(scope: scope, ids: Set(model.items.map { $0.summary.reference.key.galleryID }),
                                     active: visible && tabActive && scenePhase == .active)
        return downloadDialogs
        .environment(\.readingList, reading)
        .task(id: request) {
            if request.active { await reading.observe(request.ids, scope: scope, database: database, sessions: sessions) }
        }
        .task(id: catalog) {
            guard catalog.revision != nil else { return }
            let keys = await Self.translationKeys(model.items)
            guard !Task.isCancelled else { return }
            let values = await translations.downloadNames(keys)
            guard !Task.isCancelled, translations.lookupRevision == catalog.version else { return }
            namesRevision = catalog.version
            names = values
        }
        .onChange(of: filters) { batchContext = UUID(); setSelecting(false) }
        .onChange(of: Set(presentedItems.map(\.jobID))) { _, ids in
            batchContext = UUID()
            if selecting { model.setSelection(model.selection.intersection(ids)) }
        }
    }

    var body: some View {
        filteredDialogs
        .task {
            guard !model.hasLoaded, model.error == nil else { return }
            await model.refresh()
            guard !Task.isCancelled else { return }
            updateActivity(refreshImmediately: false)
        }
        .task(id: epubJob?.jobID) { if let epubJob { await exportEPUB(epubJob) } }
        .onDisappear { if preparedEPUB == nil { finishEPUB() } }
        .onChange(of: scope) { invalidateEPUB() }
        .onChange(of: tabActive) { if !tabActive { invalidateEPUB() } }
        .task(id: scope.storage.accountID) { await rules.load(scope.storage.accountID) }
        .task(id: imageBlocks.revision) { await refreshBlockedProgress() }
        .onChange(of: titleQuery) { batchContext = UUID(); setSelecting(false) }
        .onChange(of: filterDownloads) { batchContext = UUID() }
        .onChange(of: model.target) { batchContext = UUID() }
        .alert("部分任务未处理", isPresented: Binding(get: { model.batchResult != nil },
            set: { if !$0 { model.dismissBatchResult() } })) {
            Button("好", role: .cancel) {}
        } message: {
            if let result = model.batchResult {
                Text("成功 \(result.succeeded) 项，跳过 \(result.skipped) 项，失败 \(result.failed) 项。请在下载详情逐项核对。")
            }
        }
        .onChange(of: rules.rules(scope.storage.accountID)) { batchContext = UUID(); setSelecting(false) }
        .background(DownloadPageActivity { active in
            if !active { batchContext = UUID() }
            visible = active
            if !active, moveRequest == nil { setSelecting(false, animated: false) }
            updateActivity()
        })
        .onChange(of:tabActive) {
            if !tabActive { setSelecting(false, animated: false) }
            updateActivity()
        }
        .onChange(of:scenePhase) { updateActivity() }
        .nativeTabPage(nonScrolling: model.hasLoaded && presentedItems.isEmpty && model.error == nil && !blockRefreshFailed)
    }
    private func refreshBlockedProgress() async {
        do {
            try await coordinator.reconcileImageBlocks(scope: scope)
            if !Task.isCancelled { blockRefreshFailed = false; model.markDirty() }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { blockRefreshFailed = true }
        }
    }
    private var selectAllButton: some View {
        let items = presentedItems
        let allSelected = !items.isEmpty && items.allSatisfy { model.selection.contains($0.jobID) }
        return Button(allSelected ? "取消全选" : "全选") {
            model.setSelection(allSelected ? [] : Set(items.map(\.jobID)))
        }
        .disabled(items.isEmpty || deletingSelection || model.batching)
    }
    @ViewBuilder private func rowActions(_ item: DownloadLibraryItem) -> some View {
        Button("移动到…", systemImage: "folder") { beginMove([item]) }.disabled(!model.busyIDs.isEmpty)
        Button("下载详情", systemImage: "info.circle") { showDownloadDetail(item) }
        controls(item).disabled(model.busyIDs.contains(item.jobID))
        if item.state == .completed {
            Button("转换存储格式…", systemImage: "doc.zipper") {
                conversion = DownloadConversionRequest(title: item.summary.title, item: item.jobID)
            }.disabled(model.busyIDs.contains(item.jobID))
        }
        if item.state == .completed, item.completedPages.value > 0 {
            Button("导出到EPUB", systemImage: "book.closed") { epubJob = item }
                .disabled(epubJob != nil || model.busyIDs.contains(item.jobID))
        }
        Button("删除任务及文件", systemImage: "trash", role: .destructive) { deleting=item.jobID }
            .disabled(model.busyIDs.contains(item.jobID))
    }
    @ViewBuilder private func controls(_ item:DownloadLibraryItem) -> some View {
        if item.sourceKind == .archive && item.state == .completed {
            EmptyView()
        } else if DownloadStateMachine.restartable(item.state) {
            Button("暂停任务", systemImage: "pause") { Task { await model.operate(.pause,id:item.jobID) } }
        } else {
            Button(item.state == .completed ? "校验并补齐" : "继续任务",
                   systemImage: item.state == .completed ? "checkmark.shield" : "play") { operate(item) }
        }
        if item.sourceKind == .pages && item.state != .cancelled && item.state != .completed {
            Button("取消任务", systemImage: "xmark.circle") { Task { await model.operate(.cancel,id:item.jobID) } }
        }
    }
    @ViewBuilder private func selectionControl(_ action: DownloadBatchAction, title: String, icon: String) -> some View {
        let count = model.count(action, in: selectedItems, selected: true)
        let context = batchContext
        if count > 0 {
            Button { batch(action, selected: true, context: context) } label: {
                Label(title, systemImage: icon).labelStyle(.iconOnly)
            }
            .accessibilityValue("\(count) 项")
            .disabled(selectionActionsDisabled || model.sortSaving)
        }
    }

    private func batch(_ action: DownloadBatchAction, selected: Bool, context: UUID) {
        let expected = scope, target = model.target
        let expectedFilters = filters
        let members = Set(presentedItems.map(\.jobID))
        let query = normalizedTitleQuery, filtering = filterDownloads
        let snapshot = rules.rules(expected.storage.accountID)
        func valid() -> Bool {
            visible && tabActive && scenePhase == .active && context == batchContext &&
                selecting == selected && model.scope == expected && model.target == target &&
                filters == expectedFilters && members == Set(presentedItems.map(\.jobID)) &&
                query == normalizedTitleQuery && filtering == filterDownloads &&
                (!filtering || rules.rules(expected.storage.accountID) == snapshot) &&
                !deletingSelection && moveRequest == nil && metadataRequest == nil &&
                deleting == nil && deleteRequest == nil && epubJob == nil
        }
        guard valid(), !model.batching else { return }
        let items = presentedItems
        Task { await model.runBatch(action, items: items, selected: selected, valid: valid) }
    }

    private var actionsMenu: some View {
        let items = presentedItems
        let context = batchContext
        return DownloadActionsMenu(
            context: context,
            canPause: model.count(.pause, in: items, selected: false) > 0,
            canResume: model.count(.resume, in: items, selected: false) > 0,
            perform: { batch($0, selected: false, context: context) },
            sort: model.sort,
            hasItems: !items.isEmpty,
            isEnabled: model.hasLoaded && !model.sortSaving && model.busyIDs.isEmpty && !deletingSelection,
            isFiltering: filterDownloads,
            select: beginSelectingFromMenu,
            setSort: { sort in
                guard sort != model.sort else { return }
                Task { await model.setSort(sort) }
            },
            refreshInfo: beginMetadata,
            folders: model.folders, convert: { conversion = $0 },
            filters: filters, setFilters: { filters = $0 },
            resetFilters: { filters = DownloadFilters(); titleQuery = "" },
            setFiltering: { filterDownloads = $0 }
        )
        .equatable()
    }

    private func exportEPUB(_ item: DownloadLibraryItem) async {
        let expected = scope
        let watch = await database.watchGalleryDownloads(account: expected.storage.accountID,
            galleryIDs: [item.summary.reference.key.galleryID])
        do {
            let result = try await DownloadEPUBExporter.prepare(jobID: item.jobID, coordinator: coordinator,
                scope: expected, readingMode: PreferencesStore.shared.value.readingMode)
            do {
                try await result.validate(using: coordinator, scope: expected)
                guard !Task.isCancelled, epubJob?.jobID == item.jobID else { throw CancellationError() }
            } catch {
                result.remove()
                throw error
            }
            preparedEPUB = result
            epubPickerRequest = EPUBPickerRequest(url: result.url)
            for await _ in watch.updates {
                _ = await database.takeGalleryDownloadChanges(watch)
                try await result.validate(using: coordinator, scope: expected)
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, epubJob?.jobID == item.jobID {
                invalidateEPUB()
                epubFailure = switch error {
                case DownloadEPUBError.missingPage(let page): "第 \(page) 页缺失或损坏。请核对下载文件后再导出。"
                case DownloadEPUBError.unsupportedImage(let page): "第 \(page) 页的图片格式无法导出。"
                case DownloadEPUBError.incomplete, DownloadEPUBError.noPages: "此任务没有可导出的完整图页。"
                case DownloadEPUBError.changed, AppError.staleSession, AppError.notFound: "下载内容或当前会话已变化。"
                default: "无法创建书籍。请检查本机空间后重试。"
                }
            }
        }
        await database.stopGalleryDownloadWatch(watch)
    }

    private func invalidateEPUB() {
        if preparedEPUB != nil {
            epubPickerRequest = nil
        } else {
            finishEPUB()
        }
    }

    private func finishEPUB() {
        epubPickerRequest = nil
        epubJob = nil
        preparedEPUB?.remove()
        preparedEPUB = nil
    }

    private func open(_ item: DownloadLibraryItem) {
        if item.sourceKind == .archive && item.state == .failed {
            showDownloadDetail(item)
        } else {
            openReader(.download(item.jobID, nil, scope))
        }
    }
    private func showDownloadDetail(_ item: DownloadLibraryItem) {
        openDownloadDetail(item, DetailTransitionSource(item: .download(item.jobID), namespace: detailNamespace))
    }

    private func operate(_ item: DownloadLibraryItem) {
        guard item.sourceKind == .pages || item.state != .completed else { return }
        Task { await model.operate(DownloadStateMachine.restartable(item.state) ? .pause : .resume, id: item.jobID) }
    }
    private func beginMetadata() {
        guard metadataRequest == nil, moveRequest == nil, !selecting, model.busyIDs.isEmpty else { return }
        metadataRequest = MetadataRefreshRequest(jobIDs: Set(presentedItems.map(\.jobID)))
    }
    private func beginSelectingFromMenu() {
        // Start native editing in a separate transaction from the menu action.
        Task { @MainActor in
            guard visible, tabActive, model.hasLoaded, !model.sortSaving,
                  model.busyIDs.isEmpty, !deletingSelection, !presentedItems.isEmpty else { return }
            setSelecting(true)
        }
    }

    private func setSelecting(_ enabled: Bool, animated: Bool = true) {
        guard enabled != selecting else { return }
        let canAnimate = animated && !reduceMotion
        var transaction = Transaction(animation: canAnimate ? .default : nil)
        transaction.disablesAnimations = !canAnimate
        withTransaction(transaction) {
            editMode = enabled ? .active : .inactive
            model.setSelection([])
            onSelectionModeChange(enabled)
        }
    }

    private func deleteSelection(_ request: DeleteDownloadsRequest) {
        guard !deletingSelection else { return }
        deletingSelection = true
        Task {
            let failures = await model.deleteSelected(request.jobIDs)
            deletingSelection = false
            guard visible, tabActive, selecting else { return }
            if failures == 0 { setSelecting(false) }
            else { selectionDeleteFailures = failures }
        }
    }
    private func beginMove(_ items:[DownloadLibraryItem]) {
        guard !items.isEmpty, model.busyIDs.isEmpty, moveRequest == nil else { return }
        moveSucceeded=false; moveRequest=MoveDownloadRequest(items:items)
    }
    private func updateActivity(refreshImmediately: Bool = true) {
        model.setActivity(visible: visible && tabActive && (model.hasLoaded || model.error != nil) &&
            moveRequest == nil && metadataRequest == nil, foreground: scenePhase == .active,
            refreshImmediately: refreshImmediately)
    }
}

private struct DownloadActionsMenu: View, Equatable {
    let context: UUID
    let canPause: Bool
    let canResume: Bool
    let perform: @MainActor (DownloadBatchAction) -> Void
    let sort: DownloadSort
    let hasItems: Bool
    let isEnabled: Bool
    let isFiltering: Bool
    let select: @MainActor () -> Void
    let setSort: @MainActor (DownloadSort) -> Void
    let refreshInfo: @MainActor () -> Void
    let folders: [DownloadFolder]
    let convert: @MainActor (DownloadConversionRequest) -> Void
    let filters: DownloadFilters
    let setFilters: @MainActor (DownloadFilters) -> Void
    let resetFilters: @MainActor () -> Void
    let setFiltering: @MainActor (Bool) -> Void

    private func binding<Value>(_ key: WritableKeyPath<DownloadFilters, Value>) -> Binding<Value> {
        Binding(get: { filters[keyPath: key] }, set: { value in
            var next = filters
            next[keyPath: key] = value
            setFilters(next)
        })
    }

    // Progress changes should leave the open menu alone. Its actions read the current list.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.canPause == rhs.canPause && lhs.canResume == rhs.canResume &&
            lhs.sort == rhs.sort && lhs.hasItems == rhs.hasItems &&
            lhs.isEnabled == rhs.isEnabled &&
            lhs.isFiltering == rhs.isFiltering && lhs.filters == rhs.filters && lhs.folders == rhs.folders
    }

    var body: some View {
        Menu {
            Button("选择", systemImage: "checkmark.circle", action: select)
                .disabled(!hasItems)
            Menu("排序", systemImage: "arrow.up.arrow.down") {
                Section("排序字段") {
                    ForEach(DownloadSortField.allCases, id: \.self) { field in
                        Button { setSort(DownloadSort(field: field)) } label: {
                            Label(fieldName(field), systemImage: sort.field == field ? "checkmark" : fieldSymbol(field))
                        }
                    }
                }
                Section("排序方向") {
                    ForEach(DownloadSortDirection.allCases, id: \.self) { direction in
                        Button { setSort(DownloadSort(field: sort.field, direction: direction)) } label: {
                            Label(directionName(direction), systemImage: sort.direction == direction ? "checkmark" : (direction == .ascending ? "arrow.up" : "arrow.down"))
                        }
                    }
                }
            }
            .menuOrder(.fixed)
            Menu("筛选", systemImage: filters == DownloadFilters() ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") {
                Picker("下载方式", selection: binding(\.source)) {
                    Text("不限").tag(nil as DownloadSourceKind?)
                    Text("逐页").tag(DownloadSourceKind.pages)
                    Text("归档").tag(DownloadSourceKind.archive)
                }
                Picker("图片类型", selection: binding(\.variant)) {
                    Text("不限").tag(nil as DownloadVariant?)
                    Text("普通图").tag(DownloadVariant.display)
                    Text("原图").tag(DownloadVariant.original)
                }
                Picker("阅读记录", selection: binding(\.hasRecord)) {
                    Text("不限").tag(nil as Bool?)
                    Text("有阅读记录").tag(true)
                    Text("无阅读记录").tag(false)
                }
                Button("重置筛选和搜索", action: resetFilters)
            }
            Button("暂停所有任务", systemImage: "pause") { perform(.pause) }.disabled(!canPause)
            Button("继续所有任务", systemImage: "play") { perform(.resume) }.disabled(!canResume)
            Button("更新下载信息…", systemImage: "info.circle", action: refreshInfo)
            Menu("转换存储格式", systemImage: "doc.zipper") {
                Button("未分组…") { convert(.init(title: "未分组", target: .unfiled)) }
                ForEach(folders, id: \.id) { folder in
                    Button(folder.displayName.value) { convert(.init(title: folder.displayName.value, target: .folder(folder.id))) }
                }
                Divider()
                Button("当前账号全部下载…") { convert(.init(title: "当前账号全部下载", target: .all)) }
            }
            Toggle(isOn: Binding(get: { isFiltering }, set: setFiltering)) {
                Label("启用本地屏蔽", systemImage: "hand.raised")
            }
        } label: {
            Label("下载列表操作", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .menuOrder(.fixed)
        .disabled(!isEnabled)
    }

    private func fieldName(_ field: DownloadSortField) -> String {
        switch field {
        case .artist: "作者 artist"
        case .group: "社团 group"
        case .addedAt: "下载时间（加入时间）"
        }
    }

    private func fieldSymbol(_ field: DownloadSortField) -> String {
        switch field {
        case .artist: "person"
        case .group: "person.2"
        case .addedAt: "clock"
        }
    }

    private func directionName(_ direction: DownloadSortDirection) -> String {
        if sort.field == .addedAt { return direction == .ascending ? "旧到新" : "新到旧" }
        return direction == .ascending ? "升序" : "降序"
    }
}

func downloadStateLabel(_ state:DownloadJobState) -> String {
    switch state {
    case .queued: "排队中"
    case .resolving: "解析页面"
    case .downloading: "下载中"
    case .completed: "已完成"
    case .paused: "已暂停"
    case .waitingForNetwork: "等待网络"
    case .authenticationRequired: "需要验证会话"
    case .failed: "下载失败"
    case .cancelled: "已取消（文件保留）"
    }
}
