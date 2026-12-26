import SwiftUI
import ErosCore
import ErosPersistence
import ErosServices

struct DownloadConversionRequest: Identifiable {
    let id = UUID()
    let title: String
    let target: DownloadLibraryTarget?
    let item: UUID?

    init(title: String, target: DownloadLibraryTarget? = nil, item: UUID? = nil) {
        self.title = title
        self.target = target
        self.item = item
    }
}

struct DownloadConversionSheet: View {
    private struct Row: Identifiable {
        let item: DownloadLibraryItem
        let preview: DownloadConversionPreview?
        var id: UUID { item.jobID }

        func skip(_ packing: Bool) -> String? {
            guard item.state == .completed else { return "未完成" }
            guard let preview else { return "文件缺失或资料无法核对" }
            if preview.busy { return "占用中" }
            if let pending = preview.pending { return pending == packing ? nil : "需先完成上次转换" }
            if preview.packed == packing { return "已是目标格式" }
            return nil
        }
    }

    private struct Batch: Codable {
        let jobs: [UUID]
        let packing: Bool
    }

    let request: DownloadConversionRequest
    let scope: SessionScope
    let database: SQLiteDatabase
    let coordinator: DownloadCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var packing = true
    @State private var rows: [Row] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var progress: [UUID: String] = [:]
    @State private var current: UUID?
    @State private var pending: ArraySlice<UUID>?
    @State private var completed = 0
    @State private var failed = 0
    @State private var worker: Task<Void, Never>?

    private var key: String {
        let target = request.item?.uuidString ?? request.target?.storageKey ?? "missing"
        return "download.convert.\(scope.storage.accountID.value.uuidString).\(target)"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("范围", value: request.title)
                    Picker("转换方向", selection: $packing) {
                        Text("独立图片转 CBZ").tag(true)
                        Text("CBZ 转独立图片").tag(false)
                    }.disabled(loading || pending != nil || !progress.isEmpty)
                    if loading { ProgressView("核对下载记录…") }
                    else { summary }
                    if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
                } footer: {
                    Text("逐本在本机转换，校验并读回成功后才清理原文件。取消后可从同一范围继续。")
                }
                Section {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.item.summary.title).lineLimit(2)
                            Text(detail(row)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("转换存储格式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(worker != nil) } }
            .interactiveDismissDisabled(worker != nil)
            .task(id: request.id) { await load() }
            .onChange(of: scenePhase) { if scenePhase == .background { worker?.cancel() } }
            .onDisappear { worker?.cancel() }
        }
    }

    @ViewBuilder private var summary: some View {
        let eligible = rows.filter { $0.skip(packing) == nil }
        let remaining = pending?.count ?? (progress.isEmpty ? eligible.count : 0)
        let estimate = eligible.compactMap { $0.preview?.requiredSpace }.max() ?? 0
        if estimate > 0 {
            LabeledContent("单本预计最多需预留", value: ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file))
        }
        if progress.isEmpty && pending == nil {
            Text("可转换 \(eligible.count) · 跳过 \(rows.count - eligible.count)")
        } else {
            ProgressView(value: Double(completed + failed), total: Double(max(1, completed + failed + remaining)))
            Text("成功 \(completed) · 失败 \(failed) · 剩余 \(remaining)")
        }
        if let worker {
            Button("取消转换", role: .cancel) { worker.cancel() }
        } else if remaining > 0 {
            Button(pending != nil ? "继续上次转换" : request.target == .all ? "开始转换当前账号全部符合条件的下载" : "开始转换") {
                let ids = pending.map(Array.init) ?? eligible.map(\.id)
                worker = Task { await run(ids) }
            }
        }
    }

    private func detail(_ row: Row) -> String {
        if current == row.id { return "正在转换和校验…" }
        if let message = progress[row.id] ?? row.skip(packing) { return message }
        if row.preview?.pending != nil { return "继续未完成的转换" }
        return row.preview?.packed == true ? "CBZ → 独立图片" : "独立图片 → CBZ"
    }

    private func load() async {
        defer { loading = false }
        do {
            let items: [DownloadLibraryItem]
            if let id = request.item {
                guard let item = try await database.downloadLibraryItem(jobID: id, account: scope.storage.accountID) else {
                    throw AppError.notFound
                }
                items = [item]
            } else if let target = request.target, target != .unfinished {
                items = try await database.listItems(target: target, account: scope.storage.accountID)
            } else { throw AppError.invalidInput }
            let saved = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Batch.self, from: $0) }
            let frozen = saved.map { Set($0.jobs.dropFirst(max(0, UserDefaults.standard.integer(forKey: key + ".next")))) }
            var result: [Row] = []
            for item in items where frozen?.contains(item.jobID) != false {
                try Task.checkCancellation()
                let preview = item.state == .completed ? try? await coordinator.conversionPreview(item, scope: scope) : nil
                result.append(Row(item: item, preview: preview))
            }
            try Task.checkCancellation()
            rows = result
            if let saved {
                packing = saved.packing
                pending = rows.filter { $0.skip(packing) == nil }.map(\.id)[...]
                if pending?.isEmpty == true { finishBatch() }
            } else if let first = result.first?.preview, request.item != nil {
                packing = first.pending ?? !first.packed
            }
        } catch { errorMessage = "下载范围已变化，请重新选择。" }
    }

    private func finishBatch() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: key + ".next")
        pending = nil
    }

    private func run(_ ids: [UUID]) async {
        defer { worker = nil; current = nil }
        let defaults = UserDefaults.standard
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.item) })
        guard let data = try? JSONEncoder().encode(Batch(jobs: ids, packing: packing)) else { return }
        defaults.set(0, forKey: key + ".next")
        defaults.set(data, forKey: key)
        pending = ids[...]
        errorMessage = nil
        for (offset, id) in ids.enumerated() {
            guard !Task.isCancelled, let item = byID[id] else { break }
            current = id
            do {
                try await coordinator.convert(id: id, scope: scope, toCBZ: packing, membership: item.membershipRevision)
                progress[id] = "已转换并校验"
                completed += 1
            } catch is CancellationError { break }
            catch AppError.staleSession { errorMessage = "账号或下载已变化，转换已停止。"; break }
            catch DownloadConversionIssue.space { errorMessage = "可用空间不足，释放空间后可继续。"; break }
            catch {
                if Task.isCancelled { break }
                if (error as NSError).code == NSFileWriteOutOfSpaceError {
                    errorMessage = "可用空间不足，释放空间后可继续。"
                    break
                }
                switch error as? DownloadConversionIssue {
                case .busy: progress[id] = "占用中，稍后可重试"
                case .sameFormat: progress[id] = "已是目标格式"
                case .changed: progress[id] = "任务或文件已变化，已保留文件"
                case .otherDirection: progress[id] = "需先完成上次转换"
                default: progress[id] = "缺页、文件损坏或无法安全转换，已保留原件"
                }
                failed += 1
            }
            defaults.set(offset + 1, forKey: key + ".next")
            pending?.removeFirst()
        }
        if pending?.isEmpty == true { finishBatch() }
    }
}
