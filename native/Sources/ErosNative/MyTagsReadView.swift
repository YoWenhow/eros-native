import SwiftUI
import ErosCore
import ErosServices

private struct MyTagsTranslationID: Hashable {
    let setID: String?
    let fetchedAt: Date?
    let version: String?
    let showsTranslations: Bool
}

struct MyTagsReadView: View {
    private enum Editor: Identifiable {
        case tags(MyTagsEditorSelection)
        case tagSet(MyTagsSetEditorSelection)

        var id: UUID {
            switch self {
            case .tags(let selection): selection.id
            case .tagSet(let selection): selection.id
            }
        }
    }

    private let services: AppContainer
    @State private var editor: Editor?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var selectionWarning = false
    @State private var requestedSelection: String?
    @State private var model: MyTagsViewModel
    @State private var reconciler: MyTagsWriteModel
    @ObservedObject private var catalog = TranslationSettingsModel.shared
    @ObservedObject private var preferences = PreferencesStore.shared
    @State private var translations: [TagTranslationKey: TagTranslationEntry] = [:]
    @ScaledMetric(relativeTo: .body) private var statusIconWidth: CGFloat = 24

    init(services: AppContainer, scope: SessionScope) {
        self.services = services
        _model = State(initialValue: MyTagsViewModel(repository: services.myTags, sessions: services.sessions, scope: scope))
        _reconciler = State(initialValue: MyTagsWriteModel(service: services.myTagsWrites, sessions: services.sessions, scope: scope))
    }

    private var visibleSnapshot: MyTagsSnapshot? {
        guard let snapshot = model.snapshot,
              requestedSelection.map({ $0 == snapshot.page.selectedSetID }) ?? true else { return nil }
        return snapshot
    }

    var body: some View {
        let snapshot = visibleSnapshot
        let selectionRequest = requestedSelection
        let translationLookup = MyTagsTranslationID(
            setID: snapshot?.page.selectedSetID,
            fetchedAt: snapshot?.fetchedAt,
            version: catalog.installed?.hash,
            showsTranslations: preferences.value.tagTranslationDisplay != .original
        )
        let freshSnapshot = model.fromCache ? nil : snapshot
        List {
            if !model.collections.isEmpty {
                Section { collectionPicker.background(NativeMainScrollAnchor()) }
            }
            if let snapshot {
                collectionDetails(snapshot)
                if snapshot.page.entries.isEmpty {
                    Text("当前标签集为空").frame(maxWidth: .infinity, minHeight: 180).listRowBackground(Color.clear)
                } else {
                    Section("网站标签") {
                        ForEach(snapshot.page.entries) { entry in
                            row(entry, snapshot: snapshot)
                        }
                    }
                }
            }
            if let error = model.error {
                Section {
                    Text(message(error)).foregroundStyle(.secondary).background(NativeMainScrollAnchor())
                    Button {
                        Task { await model.refresh() }
                    } label: {
                        Text("重试").appAccentForeground()
                    }.disabled(model.loading)
                }
            }
            if model.cacheSaveFailed {
                Text("当前数据已加载，离线缓存未能保存。").font(.footnote).foregroundStyle(.secondary)
            }
            if visibleSnapshot == nil && (model.loading || requestedSelection != nil) {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear).background(NativeMainScrollAnchor())
            }
        }
        .navigationTitle("我的标签")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(selecting ? "取消选择" : "选择") {
                    selecting.toggle()
                    selected = []
                }.disabled(visibleSnapshot == nil || model.loading)
            }
            ToolbarItem(placement: .topBarTrailing) { tagActions }
        }
        .sheet(item: $editor) { editor in
            switch editor {
            case .tags(let selection):
                MyTagsEditSheet(selection: selection, services: services, scope: model.scope) { value, failed in
                    await model.acceptWriteReadback(value, cacheSaveFailed: failed, from: selection.base)
                }
            case .tagSet(let selection):
                MyTagsSetEditSheet(selection: selection, services: services, scope: model.scope) { value, failed in
                    await model.acceptTagSetReadback(value, cacheSaveFailed: failed, from: selection.base)
                }
            }
        }
        .alert("每批最多选择50项", isPresented: $selectionWarning) { Button("好", role: .cancel) {} }
        .onChange(of: model.selectedSetID) { _, _ in
            selected = []
            selecting = false
        }
        .refreshable { await model.refresh() }
        .task { await model.start() }
        .task(id: selectionRequest) {
            guard !Task.isCancelled, let id = selectionRequest else { return }
            await model.select(id)
            if !Task.isCancelled, requestedSelection == id { requestedSelection = nil }
        }
        .task {
            while !Task.isCancelled {
                guard await model.validateScope() else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .task(id: freshSnapshot?.fetchedAt) {
            if let freshSnapshot { await reconciler.reconcile(freshSnapshot) }
        }
        .task(id: translationLookup) {
            await loadTranslations(translationLookup, entries: snapshot?.page.entries ?? [])
        }
        .onDisappear { model.cancel() }
        .nativeTabPage()
    }

    private var collectionPicker: some View {
        HStack {
            Text("标签集").fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 12)
            Picker("标签集", selection: Binding(
                get: { requestedSelection ?? model.selectedSetID ?? "" },
                set: { requestedSelection = $0 }
            )) {
                ForEach(model.collections) { set in
                    let count = set.tagCount.map { " (\($0))" } ?? ""
                    Text(verbatim: collectionName(set) + count).tag(set.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .lineLimit(1)
            .accessibilityIdentifier("my-tags.set-picker")

            if let snapshot = visibleSnapshot {
                Menu {
                    Button("新建标签集", systemImage: "plus") { editSet(.create, snapshot: snapshot) }
                    Button("标签集改名", systemImage: "pencil") { editSet(.rename, snapshot: snapshot) }
                    if let enabled = snapshot.page.enabled {
                        Button(enabled ? "关闭标签集" : "启用标签集", systemImage: enabled ? "pause.circle" : "play.circle") {
                            editSet(.setEnabled(!enabled), snapshot: snapshot)
                        }
                    }
                } label: {
                    Label("管理标签集", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(model.loading)
                .accessibilityIdentifier("my-tags.set-actions")
            }
        }
    }

    private func collectionDetails(_ snapshot: MyTagsSnapshot) -> some View {
        Section {
            Text((model.fromCache ? "缓存 · 上次更新 " : "上次更新 ") + timestamp(snapshot.fetchedAt))
                .font(.footnote).foregroundStyle(.secondary)
            LabeledContent("标签集状态", value: snapshot.page.enabled.map { $0 ? "已启用" : "未启用" } ?? "未知")
            colorRow("标签集颜色", color: snapshot.page.defaultColor)
            if snapshot.page.matchesDeclaredCount == false {
                Text("网站声明数量与本次返回的 \(snapshot.page.entries.count) 项不同。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var tagActions: some View {
        Menu {
            if let snapshot = visibleSnapshot, !model.loading {
                if selecting {
                    let entries = snapshot.page.entries.filter { selected.contains($0.id) }
                    Button("修改所选 \(entries.count) 项", systemImage: "pencil") {
                        editTags(.batchEdit, snapshot: snapshot, entries: entries)
                    }.disabled(entries.isEmpty)
                    Button("移除所选 \(entries.count) 项", systemImage: "trash", role: .destructive) {
                        editTags(.batchRemove, snapshot: snapshot, entries: entries)
                    }.disabled(entries.isEmpty)
                }
                Button("添加标签", systemImage: "plus") { editTags(.add, snapshot: snapshot, entries: []) }
            }
            Button("刷新", systemImage: "arrow.clockwise") { Task { await model.refresh() } }.disabled(model.loading)
        } label: {
            Label("标签操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }.accessibilityIdentifier("my-tags.actions")
    }

    private func row(_ entry: MyTagsEntry, snapshot: MyTagsSnapshot) -> some View {
        let status = tagStatus(for: entry)
        return HStack(spacing: 12) {
            Button {
                if selecting {
                    toggleSelection(entry.id)
                } else {
                    editTags(.edit, snapshot: snapshot, entries: [entry])
                }
            } label: {
                HStack(spacing: 12) {
                    if selecting {
                        Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.tint)
                            .appAccentTint()
                            .accessibilityHidden(true)
                    }
                    Image(systemName: status.symbol)
                        .font(.body)
                        .foregroundStyle(status.color)
                        .frame(width: statusIconWidth)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: entry.canonicalName).font(.subheadline)
                        if let localized = translatedName(entry) {
                            Text(verbatim: localized).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(status.label)
            .accessibilityAddTraits(selecting && selected.contains(entry.id) ? .isSelected : [])

            if !selecting {
                Menu {
                    Button("编辑", systemImage: "pencil") { editTags(.edit, snapshot: snapshot, entries: [entry]) }
                    Button("移除", systemImage: "trash", role: .destructive) { editTags(.remove, snapshot: snapshot, entries: [entry]) }
                } label: {
                    Label("标签操作", systemImage: "ellipsis").labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless)
            }
        }.disabled(model.loading)
    }

    private func tagStatus(for entry: MyTagsEntry) -> (symbol: String, color: Color, label: Text) {
        switch (entry.hidden, entry.watched) {
        case (true?, _): ("nosign", .red, Text("已隐藏"))
        case (_, true?): ("eye", .accentColor, Text("已关注"))
        case (false?, false?): ("circle.fill", .secondary, Text("未设置关注或隐藏"))
        default: ("circle.fill", .secondary, Text("关注和隐藏状态未知"))
        }
    }

    private func editTags(_ mode: MyTagsEditorMode, snapshot: MyTagsSnapshot, entries: [MyTagsEntry]) {
        editor = .tags(MyTagsEditorSelection(mode: mode, base: snapshot, entries: entries))
    }

    private func editSet(_ mode: MyTagsSetEditorMode, snapshot: MyTagsSnapshot) {
        editor = .tagSet(MyTagsSetEditorSelection(mode: mode, base: snapshot))
    }

    private func collectionName(_ set: MyTagsSet) -> String {
        model.collections.contains { $0.id != set.id && $0.name == set.name } ? set.name + " #\(set.id)" : set.name
    }

    private func translationKey(_ entry: MyTagsEntry) -> TagTranslationKey? {
        entry.namespace.flatMap { try? TagTranslationKey(namespace: $0, original: entry.original) }
    }

    private func translatedName(_ entry: MyTagsEntry) -> String? {
        guard preferences.value.tagTranslationDisplay != .original,
              let name = translationKey(entry).flatMap({ translations[$0]?.localizedText })?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              name != entry.original, name != entry.canonicalName else { return nil }
        return name
    }

    private func loadTranslations(_ lookup: MyTagsTranslationID, entries: [MyTagsEntry]) async {
        guard !Task.isCancelled else { return }
        translations = [:]
        guard lookup.showsTranslations else { return }
        let keys = entries.compactMap(translationKey)
        var result: [TagTranslationKey: TagTranslationEntry] = [:]
        // The catalog accepts up to 512 keys per snapshot.
        for start in stride(from: 0, to: keys.count, by: 512) {
            let batch = Array(keys[start..<min(start + 512, keys.count)])
            guard !Task.isCancelled, let value = await catalog.lookup(batch),
                  value.installation?.hash == lookup.version else { return }
            result.merge(value.entries) { _, latest in latest }
        }
        if !Task.isCancelled { translations = result }
    }

    private func toggleSelection(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else if selected.count < 50 {
            selected.insert(id)
        } else {
            selectionWarning = true
        }
    }

    private func colorRow(_ title: String, color: MyTagsColor) -> some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let hex = color.hexRGB, let value = UInt32(hex.dropFirst(), radix: 16) {
                Circle().fill(Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255))
                    .frame(width: 12, height: 12).accessibilityHidden(true)
                Text(hex).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(color.usesDefault == true ? "默认" : color.raw == nil ? "未知" : "未识别的颜色值")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private func message(_ error: AppError) -> String {
        switch error {
        case .authenticationRequired, .accessDenied: "请在「设置 → 当前账号」检查登录与站点权限。"
        case .staleSession: "会话已变化，请返回后重新打开。"
        case .parseMismatch, .unsupportedContent: "暂时无法读取网站标签，请重试。"
        default: visibleSnapshot == nil ? "读取失败，请检查网络后重试。" : "刷新失败，当前显示缓存内容。"
        }
    }
}
