import SwiftUI
import ErosCore
import ErosSession

struct SiteConfigurationRows: View {
    let model: SiteConfigurationViewModel
    let manager: SessionManager
    let disabled: Bool
    @State private var showSettings = false

    var body: some View {
        Group {
            if let page = model.page, page.canManage {
                SiteProfilePicker(page: page) { model.change(.select($0)) }
                    .disabled(disabled || model.busy || model.needsReload)
            } else if model.scope != nil, model.page == nil, model.message != nil {
                Button { model.reload() } label: {
                    LabeledContent {
                        Text("重新读取").appAccentForeground()
                    } label: {
                        Text("配置选择")
                    }
                }
                .disabled(disabled || model.busy)
            } else {
                LabeledContent("配置选择", value: model.page?.selected.name ?? selectionStatus)
            }
            Button {
                showSettings = true
            } label: {
                LabeledContent {
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                } label: {
                    Text("站点设置").appAccentForeground()
                }
            }
            .disabled(disabled || model.scope == nil)
            .sheet(isPresented: $showSettings) {
                SiteConfigurationEditor(model: model, manager: manager)
            }
            .onChange(of: model.scope?.storage) { _, _ in showSettings = false }
        }
    }

    private var selectionStatus: String {
        if model.scope == nil { return "未验证" }
        return model.busy ? "正在读取…" : "待载入"
    }
}

private struct SiteProfilePicker: View {
    let page: SiteConfigurationPage
    let select: (String) -> Void

    var body: some View {
        Picker("配置选择", selection: Binding(
            get: { page.selected.id },
            set: { if $0 != page.selected.id { select($0) } }
        )) {
            ForEach(page.profiles) { profile in
                Text(verbatim: profile.id == page.defaultID ? "\(profile.name) · 默认" : profile.name)
                    .tag(profile.id)
                    .disabled(!profile.canSelect)
            }
        }
        .pickerStyle(.menu)
        .tint(.primary)
    }
}

private struct SiteConfigurationEditor: View {
    private enum NameAction: Equatable { case create, rename }
    private enum Destination { case close, select(String), manage(SiteConfigurationChange), web }
    private struct WebRequest: Identifiable {
        let scope: SessionScope
        var id: SessionScope { scope }
    }

    let model: SiteConfigurationViewModel
    let manager: SessionManager
    @Environment(\.dismiss) private var dismiss
    @State private var nameAction: NameAction?
    @State private var profileName = ""
    @State private var confirmDelete = false
    @State private var discardDestination: Destination?
    @State private var webRequest: WebRequest?

    var body: some View {
        NavigationStack {
            Form {
                if let page = model.page { profileSection(page) }
                if model.busy || model.message != nil {
                    Section {
                        if model.busy { ProgressView("正在与网站同步…") }
                        if let message = model.message {
                            Text(verbatim: message).foregroundStyle(.secondary)
                                .accessibilityAddTraits(.updatesFrequently)
                        }
                        if model.needsReload || model.page == nil {
                            Button {
                                model.reload()
                            } label: {
                                Text("重新读取").appAccentForeground()
                            }.disabled(model.busy)
                        }
                    }
                }
                if let page = model.page { fields(page) }
                Section {
                    Button {
                        proceed(.web)
                    } label: {
                        AppAccentLabel("在网页中打开", systemImage: "globe")
                    }
                        .disabled(model.busy || model.scope == nil || model.needsReload)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("站点设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { proceed(.close) }.disabled(model.busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.busy {
                        ProgressView().accessibilityLabel("正在与网站同步")
                    } else {
                        Button {
                            model.change(.save(model.edits))
                        } label: {
                            Text("保存").appAccentForeground()
                        }
                            .disabled(!model.hasChanges || model.needsReload || model.page == nil)
                    }
                }
            }
            .alert(nameAction == .rename ? "配置改名" : "新建配置", isPresented: Binding(
                get: { nameAction != nil }, set: { if !$0 { nameAction = nil } }
            ), presenting: nameAction) { action in
                TextField("配置名称", text: $profileName)
                Button("取消", role: .cancel) {}
                Button(action == .rename ? "改名" : "新建") {
                    let change: SiteConfigurationChange = action == .rename ? .rename(profileName) : .create(profileName)
                    proceed(.manage(change))
                }
                .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert("删除配置？", isPresented: $confirmDelete) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { proceed(.manage(.delete)) }
            } message: {
                if let name = model.page?.selected.name { Text(verbatim: name) }
            }
            .confirmationDialog("放弃未保存的修改？", isPresented: Binding(
                get: { discardDestination != nil }, set: { if !$0 { discardDestination = nil } }
            ), titleVisibility: .visible, presenting: discardDestination) { destination in
                Button("放弃修改", role: .destructive) { commit(destination) }
                Button("继续编辑", role: .cancel) {}
            }
            .sheet(item: $webRequest) { request in
                SiteConfigurationWebSheet(manager: manager, scope: request.scope) { selectedID in
                    model.refreshAfterWeb(scope: request.scope, selectedID: selectedID)
                }
            }
        }
        .interactiveDismissDisabled(model.busy || model.hasChanges)
    }

    private func profileSection(_ page: SiteConfigurationPage) -> some View {
        Section {
            if page.canManage {
                SiteProfilePicker(page: page) { proceed(.select($0)) }
                Button {
                    profileName = ""
                    nameAction = .create
                } label: {
                    Text("新建配置").appAccentForeground()
                }
                Button {
                    profileName = page.selected.name
                    nameAction = .rename
                } label: {
                    Text("改名").appAccentForeground()
                }
                .disabled(!page.selected.canSelect)
                if page.selected.canSelect && page.defaultID != page.selected.id {
                    Button {
                        proceed(.manage(.makeDefault))
                    } label: {
                        Text("设为默认配置").appAccentForeground()
                    }
                    Button("删除配置", role: .destructive) { confirmDelete = true }
                }
            } else {
                LabeledContent("配置选择", value: page.selected.name)
            }
        } header: {
            Text(verbatim: "\(page.scope.storage.site.rawValue.uppercased()) · \(page.selected.name)")
                .textCase(nil)
        }
        .disabled(model.busy || model.needsReload)
    }

    @ViewBuilder
    private func fields(_ page: SiteConfigurationPage) -> some View {
        let grouped = Dictionary(grouping: page.fields, by: \.group)
        let groups = page.fields.map(\.group).reduce(into: [SiteConfigurationGroup]()) { groups, group in
            if !groups.contains(group) { groups.append(group) }
        }
        ForEach(groups, id: \.self) { group in
            if group == .languages {
                if !page.languages.isEmpty {
                    Section {
                        NavigationLink("排除语言") { SiteExcludedLanguages(model: model) }
                    }
                }
            } else if let fields = grouped[group] {
                let categories = fields.filter { $0.id.hasPrefix("ct_") }
                Section {
                    if group == .favorites, fields.contains(where: { $0.id.hasPrefix("favorite_") }) {
                        NavigationLink("收藏夹分类") { SiteFavoriteNames(model: model) }
                    }
                    if !categories.isEmpty {
                        SiteDefaultCategoryControls(model: model, fields: categories, scope: page.scope)
                    }
                    ForEach(fields.filter { !$0.id.hasPrefix("favorite_") && !$0.id.hasPrefix("ct_") }) { field in
                        SiteSettingFieldRow(model: model, field: field, scope: page.scope)
                    }
                } header: {
                    Text(group.rawValue)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(fields.filter { $0.help != nil }) { field in
                            if let help = field.help { Text(help) }
                        }
                        if group == .uploaders, let limit = page.excludedUploaderLimit, let field = fields.first {
                            let entries = (model.values(for: field).first ?? "").split(whereSeparator: \.isNewline)
                            let used = entries.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
                            Text("已使用 \(used)/\(limit)。")
                        }
                    }
                }
            }
        }
    }

    private func proceed(_ destination: Destination) {
        if model.hasChanges {
            discardDestination = destination
        } else {
            commit(destination)
        }
    }

    private func commit(_ destination: Destination) {
        discardDestination = nil
        model.discard()
        switch destination {
        case .close: dismiss()
        case .select(let id): model.change(.select(id))
        case .manage(let change): model.change(change)
        case .web:
            if let scope = model.page?.scope ?? model.scope { webRequest = WebRequest(scope: scope) }
        }
    }
}

private struct SiteSettingFieldRow: View {
    let model: SiteConfigurationViewModel
    let field: SiteConfigurationField
    let scope: SessionScope

    var body: some View {
        control.disabled(model.busy || !field.canEdit)
    }

    @ViewBuilder
    private var control: some View {
        switch field.editor {
        case .text(let multiline, _):
            let text = model.text(for: field, scope: scope)
            if multiline {
                VStack(alignment: .leading, spacing: 8) {
                    Text(field.title)
                    TextField(field.title, text: text, axis: .vertical)
                        .lineLimit(2...6)
                }
            } else {
                LabeledContent(field.title) {
                    TextField(field.title, text: text, prompt: field.placeholder.map { Text(verbatim: $0) })
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                }
            }
        case .toggle(let checked):
            Toggle(field.title, isOn: Binding(
                get: { model.values(for: field).contains(checked) },
                set: { model.edit(field, values: $0 ? [checked] : [], scope: scope) }
            ))
        case .binaryToggle(let on, let off):
            Toggle(field.title, isOn: model.binarySelection(for: field, on: on, off: off, scope: scope))
        case .choice(let options, let multiple):
            if multiple {
                DisclosureGroup(field.title) {
                    ForEach(options) { option in
                        Toggle(option.title, isOn: Binding(
                            get: { (option.enabled ? model.values(for: field) : field.values).contains(option.id) },
                            set: { enabled in
                                guard option.enabled else { return }
                                var chosen = Set(model.values(for: field))
                                if enabled { chosen.insert(option.id) } else { chosen.remove(option.id) }
                                let values = options.filter { $0.enabled && chosen.contains($0.id) }.map(\.id)
                                model.edit(field, values: values, scope: scope)
                            }
                        ))
                        .disabled(!option.enabled)
                    }
                }
            } else {
                Picker(field.title, selection: Binding(
                    get: { model.values(for: field).first },
                    set: { value in
                        guard let value, options.contains(where: { $0.id == value && $0.enabled }) else { return }
                        model.edit(field, values: [value], scope: scope)
                    }
                )) {
                    if model.values(for: field).isEmpty {
                        Text("请选择").tag(nil as String?).disabled(true)
                    }
                    ForEach(options) { option in
                        Text(verbatim: option.title)
                            .tag(Optional(option.id))
                            .disabled(!option.enabled)
                    }
                }
                .pickerStyle(.menu)
                .tint(.primary)
            }
        }
    }
}

extension SiteConfigurationViewModel {
    func binarySelection(for field: SiteConfigurationField, on: String, off: String, scope: SessionScope) -> Binding<Bool> {
        Binding(
            get: { self.values(for: field) == [on] },
            set: { self.edit(field, values: [$0 ? on : off], scope: scope) }
        )
    }

    func text(for field: SiteConfigurationField, scope: SessionScope) -> Binding<String> {
        Binding(
            get: { self.values(for: field).first ?? "" },
            set: { self.edit(field, values: [$0], scope: scope) }
        )
    }
}
