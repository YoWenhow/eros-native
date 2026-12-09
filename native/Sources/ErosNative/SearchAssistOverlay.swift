import SwiftUI
import ErosCore
import ErosServices

private struct SearchAssistRow: Identifiable {
    let formula: String
    let translation: String?
    var id: String { formula }
}

/// Use the same suggestions and expression insertion in both search fields.
struct SearchAssistOverlay: View {
    enum Mode { case search, preset }

    let draft: String
    let scope: SessionScope
    let services: AppContainer
    var mode: Mode = .search
    var enabled = true
    var isCurrent: @MainActor () -> Bool = { true }
    let choose: (String) -> Void

    @ObservedObject private var catalog = TranslationSettingsModel.shared
    @State private var rows: [SearchAssistRow] = []
    @State private var loading = false
    @State private var error: String?
    @State private var revision = UUID()
    @State private var remotePausedUntil: Date?
    @State private var loadedIdentity: LoadIdentity?

    private struct LoadIdentity: Equatable {
        let scope: SessionScope
        let draft: String
        let catalogHash: String?
        let revision: UUID
    }

    private var history: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var historyTitle: String { history ? "搜索历史" : "搜索候选" }
    private var fallback: String { mode == .search ? "直接搜索" : "继续手工输入" }
    private var identity: LoadIdentity {
        LoadIdentity(scope: scope, draft: draft, catalogHash: catalog.installed?.hash, revision: revision)
    }

    var body: some View {
        Group {
            if enabled {
                if mode == .search {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(historyTitle).font(.headline)
                                Spacer()
                                if history && loadedIdentity == identity && !rows.isEmpty {
                                    Button("清空") {
                                        SearchHistoryStore().clear(scope: scope.storage)
                                        revision = UUID()
                                    }
                                }
                            }.padding()
                            if !history {
                                Button { choose(draft) } label: {
                                    Label("搜索当前输入", systemImage: "magnifyingglass")
                                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                                }
                                Divider()
                            }
                            if loadedIdentity == identity {
                                ForEach(rows) { row in
                                    HStack {
                                        rowButton(row)
                                        if history {
                                            Button {
                                                SearchHistoryStore().remove(row.formula, scope: scope.storage)
                                                revision = UUID()
                                            } label: {
                                                Image(systemName: "xmark").padding(10)
                                            }
                                            .accessibilityLabel("删除此搜索历史")
                                        }
                                    }.padding(.horizontal)
                                    if history {
                                        Divider().opacity(0)
                                            .overlay(Color(uiColor: .opaqueSeparator))
                                            .padding(.leading)
                                    } else {
                                        Divider().padding(.leading)
                                    }
                                }
                                status.padding()
                            }
                        }
                    }
                    .scrollDismissesKeyboard(.never)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background { Color(uiColor: .systemBackground).ignoresSafeArea() }
                } else {
                    Section(historyTitle) {
                        if loadedIdentity == identity {
                            ForEach(rows) { rowButton($0) }
                            status
                        } else {
                            ProgressView(history ? "正在读取搜索历史…" : "正在查找候选…")
                        }
                    }
                }
            }
        }
        .task(id: enabled ? identity : nil) {
            guard enabled else {
                loadedIdentity = nil
                return
            }
            await load()
        }
    }

    private func rowButton(_ row: SearchAssistRow) -> some View {
        Button {
            guard enabled, loadedIdentity == identity, isCurrent() else { return }
            choose(history ? row.formula : SearchAssistance.inserting(row.formula, into: draft))
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: row.formula).foregroundStyle(.primary)
                if let translation = row.translation {
                    if history && mode == .search {
                        Divider().opacity(0)
                            .overlay(Color(uiColor: .separator).opacity(0.55))
                    } else {
                        Divider()
                    }
                    Text(verbatim: translation).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.vertical, 12)
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var status: some View {
        if loading { ProgressView("正在查找候选…") }
        if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        if !loading && rows.isEmpty {
            Text(history ? "暂无搜索历史" : "暂无匹配候选，可\(fallback)").foregroundStyle(.secondary)
        }
    }

    private func translated(_ keys: [TagTranslationKey], snapshot: TranslationReadSnapshot?) -> String? {
        let names = keys.compactMap { key -> String? in
            guard let text = snapshot?.entries[key]?.localizedText, text != key.original,
                  SearchAssistance.containsLocalTagCharacters(text) else { return nil }
            return text
        }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    private var canPublish: Bool { !Task.isCancelled && loadedIdentity == identity && isCurrent() }

    private func load() async {
        guard !Task.isCancelled, isCurrent() else { return }
        loadedIdentity = identity
        rows = []
        error = nil
        loading = !history
        if history {
            let values = SearchHistoryStore().load(scope: scope.storage, migrateLegacy: mode == .search)
            let keys = Array(Set(values.flatMap { SearchAssistance.keys(in: $0) }).prefix(512))
            let snapshot = await catalog.lookup(keys)
            guard canPublish else { return }
            rows = values.map { SearchAssistRow(formula: $0, translation: translated(SearchAssistance.keys(in: $0), snapshot: snapshot)) }
            return
        }
        let fragment = SearchAssistance.fragment(draft)
        if mode == .preset && SearchAssistance.lookupParts(fragment).1.isEmpty {
            loading = false
            return
        }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard canPublish else { return }
        let local = await catalog.suggestions(fragment)
        guard canPublish else { return }
        let localSnapshot = TranslationReadSnapshot(installation: nil, entries: Dictionary(uniqueKeysWithValues: local.map { ($0.key, $0) }))
        rows = local.compactMap { entry in
            SearchAssistance.formula(entry.key).map { SearchAssistRow(formula: $0, translation: translated([entry.key], snapshot: localSnapshot)) }
        }
        if SearchAssistance.containsLocalTagCharacters(fragment) {
            loading = false
            if catalog.installed == nil { error = "请先在设置的标签翻译中安装中文词库。" }
            return
        }
        if let until = remotePausedUntil, until > Date() {
            error = "网站候选请求暂缓，可使用本地候选或\(fallback)。"
            loading = false
            return
        }
        do {
            let remote = try await TagSuggestionService(client: services.client, sessions: services.sessions).suggestions(text: fragment, scope: scope)
            guard canPublish else { return }
            let snapshot = await catalog.lookup(remote)
            guard canPublish else { return }
            var seen = Set(rows.map(\.formula))
            for key in remote {
                if let formula = SearchAssistance.formula(key), seen.insert(formula).inserted {
                    rows.append(SearchAssistRow(formula: formula, translation: translated([key], snapshot: snapshot)))
                }
            }
            rows = Array(rows.prefix(50))
        } catch {
            guard canPublish else { return }
            if case .rateLimited(let delay) = error as? AppError {
                remotePausedUntil = Date().addingTimeInterval(max(60, min(delay ?? 60, 3600)))
            }
            self.error = "网站候选暂不可用，可使用本地候选或\(fallback)。"
        }
        loading = false
    }
}
