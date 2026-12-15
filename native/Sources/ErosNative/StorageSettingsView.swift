
import SwiftUI
import ErosCore
import ErosServices

struct StorageSettingsView: View {
    let coordinator: DownloadCoordinator
    let pipeline: ImagePipeline?
    let previews: PreviewImageLoader
    let pageCache: PageCache?
    let sessions: any SessionProvider
    let scope: SessionScope
    let refreshDownloadFiles: (() async -> Void)?
    let missingPagesAtRegistration: Int?
    @State private var downloadBytes: Int64?
    @State private var cacheBytes: Int64?
    @State private var pageCacheBytes: Int64?
    @State private var logBytes: Int64?
    @State private var spaceBusy = false
    @State private var spaceError: String?
    @State private var logError: String?
    @State private var clearCache = false
    @State private var clearPages = false
    @State private var pageCacheError: String?
    @State private var clearLogs = false

    var body: some View {
        Form {
            Section {
                LabeledContent("本地下载", value: format(downloadBytes)).background(NativeMainScrollAnchor())
                LabeledContent("图片缓存", value: format(cacheBytes))
                LabeledContent("页面缓存", value: format(pageCacheBytes))
                LabeledContent("日志文件", value: format(logBytes))
                Button {
                    Task { await refreshSpace() }
                } label: {
                    Text("刷新空间统计").appAccentForeground()
                }.disabled(spaceBusy)
                Button {
                    clearCache = true
                } label: {
                    Text("清理图片缓存").appAccentForeground()
                }.disabled(pipeline == nil || spaceBusy)
                Button {
                    clearPages = true
                } label: {
                    Text("清理页面缓存").appAccentForeground()
                }.disabled(pageCache == nil || spaceBusy)
                Button("清理日志文件", role: .destructive) { clearLogs = true }.disabled(spaceBusy)
                if spaceBusy { ProgressView() }
                if let spaceError { Text(spaceError).foregroundStyle(.red) }
                if let pageCacheError { Text(pageCacheError).foregroundStyle(.red) }
                if let logError { Text(logError).foregroundStyle(.red) }
            }
            if let refreshDownloadFiles {
                Section {
                    Text("文件 → 我的 iPhone → Eros Native → ErosLibrary → Downloads")
                    if let missingPagesAtRegistration, missingPagesAtRegistration > 0 {
                        Text("最近一次迁移或修复时有 \(missingPagesAtRegistration) 页未找到可校验的原件。")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await refreshDownloadFiles() }
                    } label: {
                        Text("更新公开下载状态").appAccentForeground()
                    }
                }
            }
        }
        .navigationTitle("存储空间").navigationBarTitleDisplayMode(.inline)
        .alert("清理当前账号的图片缓存？", isPresented: $clearCache) {
            Button("清理缓存", role: .destructive) { Task { await clearReadingCache() } }
            Button("取消", role: .cancel) {}
        } message: { Text("永久下载、阅读历史和收藏会保留。") }
        .alert("清理当前账号的页面缓存？", isPresented: $clearPages) {
            Button("清理缓存", role: .destructive) { Task { await clearPageSpace() } }
            Button("取消", role: .cancel) {}
        }
        .alert("清理日志文件？", isPresented: $clearLogs) {
            Button("清理日志文件", role: .destructive) { Task { await clearLogFiles() } }
            Button("取消", role: .cancel) {}
        } message: { Text("删除现有的应用日志文件。之后的日志仍会照常记录。") }
        .task { await refreshSpace() }
        .nativeTabPage(returnsToParent: true)
    }

    private func format(_ bytes: Int64?) -> String {
        bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "尚未读取"
    }

    private func checkScope() async throws {
        guard try await sessions.current().scope == scope else { throw AppError.staleSession }
        try Task.checkCancellation()
    }

    private func refreshSpace() async {
        guard !spaceBusy else { return }
        spaceBusy = true
        defer { spaceBusy = false }
        await refreshLogSpace()
        await refreshImageSpace()
        await refreshPageSpace()
    }

    private func refreshLogSpace() async {
        do {
            let inventory = try await AppLog.shared.inventory()
            logBytes = inventory.bytes
            logError = nil
        } catch {
            logBytes = nil
            logError = "无法读取日志文件占用，请重试。"
        }
    }

    private func refreshImageSpace() async {
        do {
            try await checkScope()
            let downloads = try await coordinator.localBytes(scope: scope)
            let reader = try await pipeline?.cacheBytes(scope: scope) ?? 0
            let preview = try await previews.diskCache?.bytes(scope: scope) ?? 0
            try await checkScope()
            downloadBytes = downloads
            cacheBytes = reader + preview
            spaceError = nil
        } catch is CancellationError {
        } catch {
            spaceError = "无法读取下载或图片缓存占用，请重试。"
        }
    }

    private func refreshPageSpace() async {
        do {
            try await checkScope()
            let bytes = try await pageCache?.bytes(account: scope.storage.accountID)
            try await checkScope()
            pageCacheBytes = bytes
            pageCacheError = nil
        } catch is CancellationError {
        } catch { pageCacheError = "无法读取页面缓存占用，请重试。" }
    }

    private func clearPageSpace() async {
        guard !spaceBusy, let pageCache else { return }
        spaceBusy = true
        defer { spaceBusy = false }
        do {
            try await checkScope()
            try await pageCache.clear(account: scope.storage.accountID)
            await refreshPageSpace()
        } catch is CancellationError {
        } catch { pageCacheError = "页面缓存未能清理，请重试。" }
    }

    private func clearReadingCache() async {
        guard !spaceBusy else { return }
        spaceBusy = true
        defer { spaceBusy = false }
        do {
            try await checkScope()
            try await pipeline?.clearCache(scope: scope)
            try await previews.diskCache?.clear(scope: scope)
            await previews.clearCache()
            PreviewBitmaps.shared.memory.clear()
            await PreviewRasterDecoder.shared.clear()
            try await checkScope()
            await AppLog.shared.record(.imageCacheCleared)
            await refreshImageSpace()
            await refreshLogSpace()
        } catch is CancellationError {
        } catch {
            spaceError = "缓存未能清理，请重试。"
            await AppLog.shared.record(.imageCacheClearFailed)
        }
    }

    private func clearLogFiles() async {
        guard !spaceBusy else { return }
        spaceBusy = true
        defer { spaceBusy = false }
        do {
            try await AppLog.shared.clear()
            await refreshLogSpace()
        } catch {
            await refreshLogSpace()
            logError = "日志文件未能全部清理，请重试。"
        }
    }
}
