import SwiftUI
import ErosCore
import ErosServices
import ErosPersistence

struct DownloadDestinationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var details: [DownloadDetailRoute] = []
    @State private var reader: ReaderPresentation?
    @State private var localReaderRequest: GalleryID?
    @State private var versionsGallery: GalleryID?
    @State private var model: DownloadDestinationModel
    @State private var confirmMove=false
    let coordinator: DownloadCoordinator
    let database: SQLiteDatabase
    let sessions: any SessionProvider
    let scope: SessionScope
    init(summary: GallerySummary, metadata: DownloadLibraryMetadata, galleryInfo: DownloadGalleryInfo?, coordinator: DownloadCoordinator, database: SQLiteDatabase, sessions: any SessionProvider, scope: SessionScope) {
        self.coordinator=coordinator; self.database=database; self.sessions=sessions; self.scope=scope
        _model = State(initialValue: DownloadDestinationModel(store: database, sessions: sessions, scope: scope,
            enqueuer: coordinator, summary: summary, metadata: metadata, galleryInfo: galleryInfo, folderPreferences: .shared))
    }
    private var taskID: UUID? {
        if let existing=model.existing { return existing.jobID }
        switch model.result { case .inserted(let id), .existing(let id): return id; case nil: return nil }
    }
    var body: some View {
        NavigationStack(path: $details) {
            Form {
                Section("图片版本") {
                    DownloadSheetPicker(title: "下载版本", selection: model.variant, options: [
                        .init(id: .display, title: "普通图", symbol: "photo"),
                        .init(id: .original, title: "原图", symbol: "photo.badge.arrow.down")
                    ]) { value in
                        Task { await model.selectVariant(value) }
                    }
                    .disabled(model.busy)
                    .background(NativeMainScrollAnchor())
                }
                DownloadDestinationFields(model: model, downloadSheet: true)
                if let existing=model.existing {
                    Section("已在下载库") {
                        if let message = model.existingDownloadMessage { Text(message) }
                        Text("当前文件夹：\(model.folderName(existing.folderID))").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    if let item = model.existing {
                        Button {
                            localReaderRequest = item.summary.reference.key.galleryID
                        } label: {
                            Text("本机阅读").appAccentForeground()
                        }
                            .disabled(model.busy || localReaderRequest != nil)
                    }
                    if let id = taskID {
                        Button {
                            showDownloadDetail(id, item: model.existing)
                        } label: {
                            HStack {
                                Text("打开已有下载")
                                Spacer()
                                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(model.busy || localReaderRequest != nil)
                        if let existing=model.existing, existing.folderID != model.selectedFolderID {
                            Button {
                                confirmMove=true
                            } label: {
                                Text("移动已有下载到所选文件夹").appAccentForeground()
                            }.disabled(model.busy || model.selectedFolderMissing)
                        }
                    }
                }
            }
            .navigationTitle("下载到文件夹").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading) { Button(model.result == nil ? "取消" : "完成") { dismiss() }.disabled(model.busy) }
                ToolbarItem(placement:.topBarTrailing) {
                    Button("下载") { start() }
                        .disabled(!model.loaded || model.busy || model.selectedFolderMissing || taskID != nil)
                }
            }
            .interactiveDismissDisabled(model.busy)
            .task { await model.load() }
            .task(id: localReaderRequest) {
                guard let gallery = localReaderRequest else { return }
                let id = try? await coordinator.preferredOfflinePrimary(galleryID: gallery, scope: scope)
                guard !Task.isCancelled, localReaderRequest == gallery else { return }
                localReaderRequest = nil
                if let id { reader = ReaderPresentation(route: .download(id, nil, scope)) }
                else { versionsGallery = gallery }
            }
            .navigationDestination(isPresented: Binding(get: { versionsGallery != nil }, set: { if !$0 { versionsGallery = nil } })) {
                if let gallery = versionsGallery {
                    DownloadedVersionList(context: ReaderVariantContext(coordinator: coordinator, database: database,
                        sessions: sessions, scope: scope, gallery: gallery))
                }
            }
            .navigationDestination(for: DownloadDetailRoute.self) { detail in
                DownloadDetailView(route: detail, coordinator: coordinator, database: database, sessions: sessions,
                    openDownloadDetail: { item in
                        guard details.last == detail else { return }
                        showDownloadDetail(item.jobID, item: item)
                    })
            }
            .alert("移动已有下载？", isPresented: $confirmMove) {
                Button("移动") { Task { await model.moveExisting() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("移到“\(model.folderName(model.selectedFolderID))”。仅改变所属文件夹，已下载图片和加入时间保留。")
            }
        }
        .downloadReaderCover($reader, coordinator: coordinator, database: database, sessions: sessions, scope: scope)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
    private func showDownloadDetail(_ id: UUID, item: DownloadLibraryItem?) {
        let initialItem = item?.jobID == id ? item : nil
        details.append(DownloadDetailRoute(jobID: id, scope: scope, source: nil, item: initialItem))
    }

    private func start() { Task { if await model.start(), case .inserted = model.result { dismiss() } } }
}

struct DownloadSettingsView: View {
    @AppStorage(DownloadFormatPreference.key) private var storeCBZ = false
    @ObservedObject private var preferences = PreferencesStore.shared
    @State private var destinations: DownloadDestinationModel?
    @State private var reusesLastFolder: Bool

    init(database: SQLiteDatabase?, sessions: (any SessionProvider)?, scope: SessionScope?) {
        if let database, let sessions, let scope {
            _destinations = State(initialValue: DownloadDestinationModel(store: database, sessions: sessions, scope: scope))
            _reusesLastFolder = State(initialValue: DownloadFolderPreferences.shared.reusesLastFolder(account: scope.storage.accountID))
        } else {
            _destinations = State(initialValue: nil)
            _reusesLastFolder = State(initialValue: false)
        }
    }

    var body: some View {
        Form {
            Section {
                Picker("并行下载画廊数", selection: $preferences.value.downloadConcurrency) {
                    ForEach(AppPreferences.downloadGalleryRange, id: \.self) { Label("\($0)", systemImage: "number").tag($0) }
                }.background(NativeMainScrollAnchor())
                Picker("每个画廊同时下载图片数", selection: $preferences.value.downloadPagesPerGallery) {
                    ForEach(AppPreferences.downloadPageRange, id: \.self) { Label("\($0) 页", systemImage: "rectangle.stack").tag($0) }
                }
                Picker("并行归档下载数", selection: $preferences.value.archiveDownloadConcurrency) {
                    ForEach(AppPreferences.downloadGalleryRange, id: \.self) { Label("\($0)", systemImage: "number").tag($0) }
                }
                Picker("每个归档下载线程数", selection: $preferences.value.archiveDownloadThreads) {
                    ForEach(AppPreferences.archiveDownloadThreadRange, id: \.self) { Label("\($0)", systemImage: "number").tag($0) }
                }
            } footer: {
                Text("逐页下载设置在换页时生效。归档设置用于后续派工，所有归档合计最多 10 个线程，线程不足时排队。")
            }
            Section {
                Picker("新下载存储格式", selection: $storeCBZ) {
                    Text("独立图片").tag(false)
                    Text("CBZ").tag(true)
                }
            } footer: {
                Text("只影响新建任务。选择 CBZ 后，图片下载完成时在本机封装。已有下载可在下载列表中转换。")
            }
            if let destinations {
                Section {
                    Toggle("沿用上次的文件夹", isOn: Binding(get: { reusesLastFolder }, set: { enabled in
                        DownloadFolderPreferences.shared.setReusesLastFolder(enabled, account: destinations.scope.storage.accountID)
                        reusesLastFolder = enabled
                    }))
                } footer: {
                    Text("开启后优先使用上次下载时选择的文件夹。没有可用记录或关闭时，使用默认文件夹。")
                }
                DownloadDestinationFields(model: destinations, folderSectionTitle: "默认下载文件夹")
                Section {
                    Button {
                        Task { _ = await destinations.saveDefault() }
                    } label: {
                        Text("保存默认文件夹").appAccentForeground()
                    }
                        .disabled(!destinations.loaded || destinations.busy || destinations.selectedFolderMissing)
                } footer: {
                    Text("同账号的 EH 和 EX 共用文件夹设置。默认文件夹删除后，默认目标为未分组。")
                }
            } else {
                Text("下载文件夹设置暂不可用。").font(.footnote).foregroundStyle(.secondary)
            }
            if let warning = preferences.warning { Text(warning).foregroundStyle(.red) }
        }
        .navigationTitle("下载设置").navigationBarTitleDisplayMode(.inline)
        .task { await destinations?.load() }
        .nativeTabPage()
    }
}

struct DownloadDestinationFields: View {
    @Bindable var model: DownloadDestinationModel
    var moving=false
    var downloadSheet = false
    var archive = false
    var folderSectionTitle: LocalizedStringKey = "目标文件夹"
    @State private var name=""
    @FocusState private var editingName:Bool
    private var validName: Bool { (try? DownloadFolderName(name)) != nil }
    var body: some View {
        Section(folderSectionTitle) {
            if model.loaded {
                if downloadSheet {
                    DownloadSheetPicker(title: "选择文件夹", selection: model.selectedFolderID,
                                        options: folderOptions, select: model.select)
                        .disabled(model.busy)
                    if model.selectedFolderMissing { Text("所选文件夹已删除，请重新选择").foregroundStyle(.red) }
                } else {
                    folderPicker
                }
            }
            if !archive {
                Button {
                    Task { await model.load() }
                } label: {
                    Text("刷新文件夹与归属").appAccentForeground()
                }
                .disabled(model.busy)
                .background(NativeMainScrollAnchor())
            }
        }
        newFolderSection
        if model.busy { ProgressView("正在处理…") }
        if let error=model.error { Text(error).foregroundStyle(.red) }
        if let message=model.message, !downloadSheet || !message.hasPrefix("已创建并选中") { Text(message).foregroundStyle(.secondary) }
    }
    private var folderOptions: [DownloadSheetPicker<DownloadFolderID?>.Option] {
        var options = [DownloadSheetPicker<DownloadFolderID?>.Option(id: nil, title: "未分组", symbol: "tray")]
        options += model.folders.map { .init(id: $0.id, title: $0.displayName.value, symbol: "folder") }
        if model.selectedFolderMissing, let id = model.selectedFolderID {
            options.append(.init(id: id, title: "所选文件夹已删除", symbol: "exclamationmark.triangle"))
        }
        return options
    }
    private var folderPicker: some View {
        Picker("选择文件夹", selection: Binding(get: { model.selectedFolderID }, set: model.select)) {
            ForEach(folderOptions) { item in
                Label(item.title, systemImage: item.symbol).tag(item.id)
            }
        }.disabled(model.busy)
    }
    private var newFolderSection: some View {
        Section("新建文件夹") {
            TextField("文件夹名称",text:$name).focused($editingName).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(model.busy)
            if !name.isEmpty && !validName { Text(DownloadFolderManagementError.invalidName.message).font(.footnote).foregroundStyle(.red) }
            Button {
                Task {
                    if await model.createFolder(name: name) {
                        name = ""
                        editingName = false
                    }
                }
            } label: {
                Text("创建并选中").appAccentForeground()
            }
            .disabled(!model.loaded || model.busy || !validName)
            if !downloadSheet { Text(moving ? "创建立即保存文件夹；取消移动会保留新建的空文件夹，下载归属不变。" : "创建立即保存文件夹；随后取消不会创建下载任务，但会保留你新建的空文件夹。").font(.footnote).foregroundStyle(.secondary) }
        }
    }

}
