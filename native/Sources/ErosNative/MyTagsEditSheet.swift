import SwiftUI
import ErosCore
import ErosServices

enum MyTagsEditorMode {
    case add, edit, remove, batchEdit, batchRemove

    var isRemoval: Bool { self == .remove || self == .batchRemove }
}

struct MyTagsEditorSelection: Identifiable {
    let id = UUID()
    let mode: MyTagsEditorMode
    let base: MyTagsSnapshot
    let entries: [MyTagsEntry]
}

struct MyTagsEditSheet: View {
    let selection: MyTagsEditorSelection
    let onReadback: (MyTagsSnapshot, Bool) async -> Void
    @State private var model: MyTagsWriteModel
    @State private var watch = false
    @State private var hide = false
    @State private var color = ""
    @State private var weight = "10"
    @State private var namespace = "artist"
    @State private var original = ""
    @State private var watchMode = -1
    @State private var hideMode = -1
    @State private var changeColor = false
    @State private var changeWeight = false
    @State private var confirmRemove = false
    @State private var didSubmit = false
    @Environment(\.dismiss) private var dismiss

    init(selection: MyTagsEditorSelection, services: AppContainer, scope: SessionScope, onReadback: @escaping (MyTagsSnapshot, Bool) async -> Void) {
        self.selection = selection
        self.onReadback = onReadback
        _model = State(initialValue: MyTagsWriteModel(service: services.myTagsWrites, sessions: services.sessions, scope: scope))
        if let entry = selection.entries.first, let properties = try? MyTagsProperties(entry: entry) {
            _watch = State(initialValue: properties.watched)
            _hide = State(initialValue: properties.hidden)
            _color = State(initialValue: properties.color)
            _weight = State(initialValue: String(properties.weight))
        }
    }

    private var singleProperties: MyTagsProperties? {
        guard let number = Int(weight) else { return nil }
        return try? MyTagsProperties(watched: watch, hidden: hide, color: color, weight: number)
    }

    private var actions: [MyTagsMutation]? {
        switch selection.mode {
        case .add:
            guard let props = singleProperties,
                  let tag = try? TagMutation(namespace: namespace, original: original, direction: 1) else { return nil }
            return [.add(setID: selection.base.page.selectedSetID, namespace: tag.namespace, original: tag.original, properties: props)]
        case .remove, .batchRemove:
            return selection.entries.isEmpty ? nil : selection.entries.map { .remove(base: $0) }
        case .edit:
            guard let entry = selection.entries.first, let before = try? MyTagsProperties(entry: entry),
                  let props = singleProperties, props != before else { return nil }
            return [.update(base: entry, properties: props)]
        case .batchEdit:
            var result: [MyTagsMutation] = []
            for entry in selection.entries {
                guard let before = try? MyTagsProperties(entry: entry), let number = changeWeight ? Int(weight) : before.weight,
                      let props = try? MyTagsProperties(
                        watched: watchMode == -1 ? before.watched : watchMode == 1,
                        hidden: hideMode == -1 ? before.hidden : hideMode == 1,
                        color: changeColor ? color : before.color,
                        weight: number
                      ) else { return nil }
                if props != before { result.append(.update(base: entry, properties: props)) }
            }
            return result.isEmpty ? nil : result
        }
    }

    private var canSubmit: Bool { !didSubmit && model.canStage && actions != nil }

    private var title: String {
        switch selection.mode {
        case .add: "添加标签"
        case .edit: "编辑我的标签"
        case .remove, .batchRemove: "移除标签"
        case .batchEdit: "批量修改标签"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if model.busy || !model.message.isEmpty || model.cacheSaveFailed {
                    Section {
                        if model.busy {
                            ProgressView("正在保存…")
                            if (actions?.count ?? 0) > 1 {
                                Button("处理完当前项后停止") { model.stopAfterCurrent() }.disabled(model.stopRequested)
                            }
                        }
                        if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
                        if model.cacheSaveFailed {
                            Text("已读取网站数据，离线缓存未能保存。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                editor
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.busy ? "停止等待" : didSubmit ? "关闭" : "取消") {
                        if model.busy { model.cancelWaiting() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if selection.mode.isRemoval {
                        Button("移除", role: .destructive) { confirmRemove = true }.disabled(!canSubmit)
                    } else {
                        Button("保存", action: submit).disabled(!canSubmit)
                            .accessibilityIdentifier("my-tags.edit.save")
                    }
                }
            }
            .task { await model.load() }
            .task {
                while !Task.isCancelled {
                    guard await model.validateScope() else { dismiss(); return }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            .onChange(of: watch) { _, value in if value { hide = false } }
            .onChange(of: hide) { _, value in if value { watch = false } }
            .onChange(of: watchMode) { _, value in if value == 1 { hideMode = 0 } }
            .onChange(of: hideMode) { _, value in if value == 1 { watchMode = 0 } }
            .onDisappear { model.cancelWaiting() }
            .alert("移除选中的标签配置？", isPresented: $confirmRemove) {
                Button("确认移除 \(selection.entries.count) 项", role: .destructive, action: submit)
                Button("取消", role: .cancel) {}
            } message: {
                Text("移除将删除这些标签的网站关注、隐藏、颜色和权重配置。")
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(model.busy)
    }

    private func submit() {
        guard canSubmit, let actions else { return }
        didSubmit = true
        Task {
            await model.submit(actions)
            guard let snapshot = model.snapshot else { return }
            await onReadback(snapshot, model.cacheSaveFailed)
            guard !selection.mode.isRemoval,
                  model.batch?.steps.allSatisfy({ $0.state == .confirmed }) == true,
                  await model.validateScope() else { return }
            dismiss()
        }
    }

    @ViewBuilder private var editor: some View {
        Section("目标标签集") {
            Text(verbatim: selection.base.page.displayNameOfSelectedSet)
        }
        if selection.mode == .add {
            Section("标签") {
                Picker("分类", selection: $namespace) {
                    ForEach(TagMutation.namespaces, id: \.self) { Label($0, systemImage: "tag").tag($0) }
                }
                TextField("原文标签名", text: $original).textInputAutocapitalization(.never).autocorrectionDisabled()
            }.disabled(didSubmit || !model.canStage)
            propertyFields
        } else {
            Section("已选标签") {
                ForEach(selection.entries) { entry in Text(verbatim: entry.canonicalName).textSelection(.enabled) }
            }
            if selection.mode == .edit {
                if let entry = selection.entries.first, (try? MyTagsProperties(entry: entry)) != nil {
                    propertyFields
                } else {
                    Text("部分属性未知，请刷新后再编辑。").foregroundStyle(.secondary)
                }
            }
            if selection.mode == .batchEdit { batchFields }
        }
    }

    private var propertyFields: some View {
        Section("属性") {
            Toggle("关注", isOn: $watch)
            Toggle("隐藏", isOn: $hide)
            TextField("颜色 #RRGGBB，空为默认", text: $color).textInputAutocapitalization(.characters).autocorrectionDisabled()
            TextField("权重 -99…99", text: $weight).keyboardType(.numbersAndPunctuation)
            if singleProperties == nil {
                Text("请检查颜色、权重和互斥的关注/隐藏设置。").font(.footnote).foregroundStyle(.secondary)
            }
        }.disabled(didSubmit || !model.canStage)
    }

    private var batchFields: some View {
        Section("批量修改") {
            Picker("关注", selection: $watchMode) {
                Label("保持原值", systemImage: "minus").tag(-1)
                Label("否", systemImage: "eye.slash").tag(0)
                Label("是", systemImage: "eye").tag(1)
            }
            Picker("隐藏", selection: $hideMode) {
                Label("保持原值", systemImage: "minus").tag(-1)
                Label("否", systemImage: "eye").tag(0)
                Label("是", systemImage: "eye.slash").tag(1)
            }
            Toggle("修改颜色", isOn: $changeColor)
            if changeColor {
                TextField("#RRGGBB，空为默认", text: $color).textInputAutocapitalization(.characters).autocorrectionDisabled()
            }
            Toggle("修改权重", isOn: $changeWeight)
            if changeWeight { TextField("-99…99", text: $weight).keyboardType(.numbersAndPunctuation) }
            Text("仅保存有改动的标签。若所选标签有属性未知，请刷新或逐项编辑。")
                .font(.footnote).foregroundStyle(.secondary)
        }.disabled(didSubmit || !model.canStage)
    }
}

enum MyTagsSetEditorMode {
    case create, rename, setEnabled(Bool)

    var title: String {
        switch self {
        case .create: "新建标签集"
        case .rename: "标签集改名"
        case .setEnabled(let enabled): enabled ? "启用标签集" : "关闭标签集"
        }
    }
}

struct MyTagsSetEditorSelection: Identifiable {
    let id = UUID()
    let mode: MyTagsSetEditorMode
    let base: MyTagsSnapshot
}

struct MyTagsSetEditSheet: View {
    let selection: MyTagsSetEditorSelection
    let onReadback: (MyTagsSnapshot, Bool) async -> Void
    @State private var model: MyTagsWriteModel
    @State private var name: String
    @State private var didSubmit = false
    @Environment(\.dismiss) private var dismiss

    init(selection: MyTagsSetEditorSelection, services: AppContainer, scope: SessionScope, onReadback: @escaping (MyTagsSnapshot, Bool) async -> Void) {
        self.selection = selection
        self.onReadback = onReadback
        _model = State(initialValue: MyTagsWriteModel(service: services.myTagsWrites, sessions: services.sessions, scope: scope))
        if case .rename = selection.mode {
            _name = State(initialValue: selection.base.page.nameOfSelectedSet)
        } else {
            _name = State(initialValue: "")
        }
    }

    private var action: MyTagsTagSetAction? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch selection.mode {
        case .create:
            return trimmed.isEmpty ? nil : .create(name: trimmed)
        case .rename:
            return trimmed.isEmpty || trimmed == selection.base.page.nameOfSelectedSet ? nil : .rename(name: trimmed)
        case .setEnabled(let enabled):
            return .setEnabled(enabled)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch selection.mode {
                case .create, .rename:
                    if case .rename = selection.mode {
                        LabeledContent("当前标签集", value: selection.base.page.displayNameOfSelectedSet)
                    }
                    TextField("标签集名称", text: $name).disabled(didSubmit)
                        .accessibilityIdentifier("my-tags.set.name")
                case .setEnabled(let enabled):
                    Section {
                        Text(verbatim: selection.base.page.displayNameOfSelectedSet)
                        if !enabled {
                            Text("关闭后会保留这个标签集中的所有标签。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if model.busy || !model.message.isEmpty || model.cacheSaveFailed {
                    Section {
                        if model.busy { ProgressView("正在保存…") }
                        if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
                        if model.cacheSaveFailed {
                            Text("已读取网站数据，离线缓存未能保存。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle(selection.mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.busy ? "停止等待" : didSubmit ? "关闭" : "取消") {
                        if model.busy { model.cancelWaiting() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: submit).disabled(didSubmit || !model.canStage || action == nil)
                        .accessibilityIdentifier("my-tags.set.save")
                }
            }
            .task { await model.load() }
            .task {
                while !Task.isCancelled {
                    guard await model.validateScope() else { dismiss(); return }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            .onDisappear { model.cancelWaiting() }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(model.busy)
    }

    private func submit() {
        guard !didSubmit, model.canStage, let action else { return }
        didSubmit = true
        Task {
            await model.changeTagSet(action, in: selection.base)
            if let snapshot = model.snapshot { await onReadback(snapshot, model.cacheSaveFailed) }
        }
    }
}

private extension MyTagsPage {
    var nameOfSelectedSet: String {
        sets.first { $0.id == selectedSetID }?.name ?? selectedSetID
    }

    var displayNameOfSelectedSet: String {
        let name = nameOfSelectedSet
        return sets.contains { $0.id != selectedSetID && $0.name == name } ? name + " #\(selectedSetID)" : name
    }
}
