import SwiftUI
import UIKit
import ErosCore
import ErosServices

struct QuickSearchSheet: View {
    let scope: SessionScope
    let services: AppContainer
    let initialFilters: SearchFilterSelection
    let isCurrent: @MainActor () -> Bool
    let onRun: @MainActor (QuickSearchPreset) throws -> Void
    var preferences = QuickSearchPreferences()
    @Environment(\.dismiss) private var dismiss
    @State private var state: LoadState = .loading
    @State private var addingPreset = false
    @State private var confirmingRepair = false
    @State private var launching = false
    @State private var actionError: String?

    private enum LoadState {
        case loading, ready(QuickSearchPreferences.Snapshot), failed(QuickSearchPreferences.ReadError)
    }

    var body: some View {
        NavigationStack {
            List {
                switch state {
                case .loading:
                    ProgressView().accessibilityLabel("正在读取快速搜索")
                case .ready(let snapshot):
                    if snapshot.damagedCount > 0 {
                        Section {
                            Text("有 \(snapshot.damagedCount) 项预设无法读取。")
                            repairButton
                        }
                    }
                    if snapshot.presets.isEmpty {
                        ContentUnavailableView("暂无快速搜索", systemImage: "magnifyingglass")
                    }
                    ForEach(snapshot.presets) { preset in
                        presetRow(preset)
                    }
                case .failed(let error):
                    Section {
                        switch error {
                        case .corrupt:
                            Text("快速搜索预设无法读取。")
                            repairButton
                        case .unsupportedVersion:
                            Text("请用支持该记录版本的 App 读取快速搜索预设。")
                        }
                        Button("重新读取", action: reload)
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("快速搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("新增", systemImage: "plus") { addingPreset = true }
                        .disabled(!canAdd || launching)
                }
            }
            .sheet(isPresented: $addingPreset) {
                QuickSearchEditor(scope: scope, services: services, filters: initialFilters, isCurrent: isCurrent,
                    preferences: preferences, onSaved: reload)
            }
            .confirmationDialog("修复快速搜索列表？", isPresented: $confirmingRepair, titleVisibility: .visible) {
                Button("修复列表", role: .destructive, action: repair)
            } message: {
                Text("修复会清除无法读取的数据，并保留可读取的预设。")
            }
            .alert("快速搜索", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
            .task { reload() }
        }
    }

    private var canAdd: Bool {
        if case .ready = state { return true }
        return false
    }

    private var account: AccountID { scope.storage.accountID }

    private var repairButton: some View {
        Button("修复预设列表") { confirmingRepair = true }
    }

    private func run(_ preset: QuickSearchPreset) {
        guard !launching else { return }
        do {
            try onRun(preset)
            launching = true
            dismiss()
        } catch { actionError = "暂时无法执行预设，请返回搜索页后重试。" }
    }

    private func presetRow(_ preset: QuickSearchPreset) -> some View {
        Button {
            run(preset)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                if !preset.terms.isEmpty { Text(verbatim: preset.terms).lineLimit(2) }
                if preset.bookmark(for: scope.storage.site) != nil {
                    Label("从保存位置继续", systemImage: "bookmark").font(.caption).foregroundStyle(.secondary)
                }
                QuickSearchFilterSummary(filters: preset.filters)
                    .font(preset.terms.isEmpty ? .body : .footnote)
                    .foregroundStyle(preset.terms.isEmpty ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(launching)
        .contextMenu {
            if preset.bookmark(for: scope.storage.site) != nil {
                Button("从最新开始", systemImage: "arrow.up.to.line") { run(preset.fromLatest) }
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            Button("删除", systemImage: "trash", role: .destructive) {
                updatePresets { try preferences.remove(preset.id, account: account) }
            }
        }
    }

    private func reload() {
        guard isCurrent() else { return }
        do { state = .ready(try preferences.load(account: account)) }
        catch let error as QuickSearchPreferences.ReadError { state = .failed(error) }
        catch { state = .failed(.corrupt) }
    }

    private func repair() {
        updatePresets { try preferences.repair(account: account) }
    }

    private func updatePresets(_ update: () throws -> Void) {
        guard isCurrent() else { return }
        do {
            try update()
            reload()
        } catch QuickSearchPreferences.EditError.conflictingID {
            reload()
            actionError = "有多条预设使用同一标识。请先修复预设列表，再删除该项。"
        } catch {
            reload()
            actionError = "暂时无法更新预设，请重试。"
        }
    }
}

struct QuickSearchEditor: View {
    let scope: SessionScope
    let services: AppContainer
    let isCurrent: @MainActor () -> Bool
    let preferences: QuickSearchPreferences
    let bookmark: QuickSearchBookmark?
    private let originalTerms: String
    private let originalFilters: SearchFilterSelection
    @State private var savesPosition = false
    private var canSavePosition: Bool { bookmark != nil && terms == originalTerms && filters == originalFilters }
    let onSaved: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var terms: String
    @State private var inputFocused = false
    @State private var composing = false
    @State private var filters: SearchFilterSelection
    @State private var filterSheet: SearchFilterSheetContext?
    @State private var showingError = false
    @State private var saved = false

    init(scope: SessionScope, services: AppContainer, terms: String = "", filters: SearchFilterSelection,
         bookmark: QuickSearchBookmark? = nil, isCurrent: @escaping @MainActor () -> Bool, preferences: QuickSearchPreferences = QuickSearchPreferences(),
         onSaved: @escaping @MainActor () -> Void = {}) {
        self.scope = scope
        self.services = services
        self.isCurrent = isCurrent
        self.preferences = preferences
        self.bookmark = bookmark
        self.originalTerms = terms
        self.originalFilters = filters
        self.onSaved = onSaved
        _terms = State(initialValue: terms)
        _filters = State(initialValue: filters)
    }

    var body: some View {
        NavigationStack {
            Form {
                QuickSearchExpressionField(text: $terms, focused: $inputFocused, composing: $composing)
                Section {
                    Button("高级筛选", systemImage: "line.3.horizontal.decrease", action: editFilters)
                    QuickSearchFilterSummary(filters: filters)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if canSavePosition { Toggle("保存当前浏览位置", isOn: $savesPosition) }
                SearchAssistOverlay(draft: terms, scope: scope, services: services, mode: .preset,
                    enabled: inputFocused && !composing && filterSheet == nil, isCurrent: isCurrent) { selected in
                    guard !composing, isCurrent() else { return }
                    terms = selected
                }
            }
            .scrollDismissesKeyboard(.never)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("新增快速搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save)
                        .disabled(saved || composing || (terms.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && filters.activeCount == 0))
                }
            }
            .sheet(item: $filterSheet) { context in
                SearchFilterSheet(context: context, preferencesMessage: nil, purpose: .quickSearch) { draft, presentedScope in
                    guard presentedScope == scope, isCurrent() else { throw AppError.scopeMismatch }
                    filters = try SearchFilterSelection(draft: draft)
                }
            }
            .alert("无法保存快速搜索", isPresented: $showingError) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请重新打开快速搜索后重试。")
            }
        }
    }

    private func editFilters() {
        guard isCurrent(), let draft = try? SearchFilterDraft(query: filters.query(terms: "")) else { return }
        filterSheet = SearchFilterSheetContext(scope: scope, draft: draft)
    }

    private func save() {
        guard !saved, !composing else { return }
        do {
            guard isCurrent() else { throw AppError.scopeMismatch }
            try preferences.save(terms: terms, filters: filters, account: scope.storage.accountID,
                                 bookmark: canSavePosition && savesPosition ? bookmark : nil)
            saved = true
            onSaved()
            dismiss()
        } catch { showingError = true }
    }
}

private struct QuickSearchExpressionField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    @Binding var composing: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(field: self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "关键词或搜索表达式"
        field.accessibilityLabel = field.placeholder
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        // Preserve literal operators while allowing the user's normal input methods.
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged), for: .editingChanged)
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingBegan), for: .editingDidBegin)
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingEnded), for: .editingDidEnd)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.field = self
        if !composing, field.markedTextRange == nil, field.text != text {
            field.text = text
        }
    }

    @MainActor final class Coordinator: NSObject {
        var field: QuickSearchExpressionField

        init(field: QuickSearchExpressionField) {
            self.field = field
        }

        @objc func editingChanged(_ input: UITextField) {
            guard input.markedTextRange == nil else {
                field.composing = true
                return
            }
            field.text = input.text ?? ""
            field.composing = false
        }

        @objc func editingBegan(_ input: UITextField) {
            field.focused = true
        }

        @objc func editingEnded(_ input: UITextField) {
            field.focused = false
            editingChanged(input)
            field.composing = false
        }
    }
}

private struct QuickSearchFilterSummary: View {
    let filters: SearchFilterSelection

    var body: some View {
        let flags = descriptions
        VStack(alignment: .leading, spacing: 3) {
            if filters.activeCount == 0 { Text("无筛选") }
            if !filters.excludedCategories.isEmpty {
                TagWrappingLayout {
                    Text("排除")
                    ForEach(filters.excludedCategories, id: \.self) { key in
                        TranslatedCategoryText(category: key)
                    }
                }
            }
            if !flags.isEmpty { Text(verbatim: flags.joined(separator: " · ")) }
        }
    }

    private var descriptions: [String] {
        guard let value = filters.filters else { return [] }
        var parts: [String] = []
        if value.requireTorrent { parts.append("仅含种子") }
        if value.includeExpunged { parts.append("包含已删除内容") }
        if let rating = value.minimumRating { parts.append("至少 \(rating.value) 星") }
        if let minimum = value.minimumPageCount { parts.append("至少 \(minimum.value) 页") }
        if let maximum = value.maximumPageCount { parts.append("最多 \(maximum.value) 页") }
        if value.disableLanguageFilter { parts.append("忽略语言过滤") }
        if value.disableUploaderFilter { parts.append("忽略上传者过滤") }
        if value.disableTagFilter { parts.append("忽略标签过滤") }
        return parts
    }
}
