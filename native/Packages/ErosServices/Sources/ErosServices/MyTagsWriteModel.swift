import Foundation
import Observation
import ErosCore
import ErosNetworking

@MainActor @Observable public final class MyTagsWriteModel {
    public private(set) var batch: MyTagsMutationBatch?
    public private(set) var snapshot: MyTagsSnapshot?
    public private(set) var cacheSaveFailed = false
    public private(set) var busy = false
    public private(set) var loaded = false
    public private(set) var stopRequested = false
    public private(set) var message = ""
    public let scope: SessionScope

    private let service: MyTagsWriteService
    private let sessions: any SessionProvider
    private var cancelWork: (() -> Void)?

    public init(service: MyTagsWriteService, sessions: any SessionProvider, scope: SessionScope) {
        self.service = service
        self.sessions = sessions
        self.scope = scope
    }

    public var canStage: Bool { loaded && !busy }

    public func validateScope() async -> Bool {
        guard (try? await sessions.current().scope) == scope else {
            cancelWaiting()
            batch = nil
            snapshot = nil
            loaded = false
            message = "会话已变化，请重新打开。"
            return false
        }
        return true
    }

    public func load() async {
        do {
            try await service.store.prepare(scope: scope)
            guard await validateScope(), !Task.isCancelled else { return }
            loaded = true
            if !busy { message = "" }
        } catch {
            guard await validateScope(), !Task.isCancelled else { return }
            message = "本机写入状态暂时无法读取，请稍后重试。"
        }
    }

    public func submit(_ actions: [MyTagsMutation]) async {
        guard canStage else { return }
        begin()
        defer { busy = false; cancelWork = nil }
        do {
            let staged = try await service.store.stage(actions, scope: scope)
            if await validateScope() { await execute(staged) }
            await service.store.abandon(batchID: staged.id, owner: scope.storage.accountID)
        } catch {
            guard await validateScope(), !Task.isCancelled else { return }
            message = errorMessage(error)
        }
    }

    private func begin() {
        busy = true
        stopRequested = false
        message = ""
        snapshot = nil
        cacheSaveFailed = false
        batch = nil
    }

    private func execute(_ staged: MyTagsMutationBatch) async {
        batch = staged
        var confirmed = 0
        for step in staged.steps {
            if stopRequested || Task.isCancelled { break }
            let task = Task { try await service.perform(batchID: staged.id, stepID: step.id, scope: scope) }
            cancelWork = { task.cancel() }
            do {
                let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                guard await validateScope(), !Task.isCancelled else { return }
                batch = result.batch
                if let snapshot = result.snapshot {
                    self.snapshot = snapshot
                    cacheSaveFailed = result.cacheSaveFailed
                }
                guard let finished = result.batch.steps.first(where: { $0.id == step.id }) else { return }
                switch finished.state {
                case .confirmed:
                    confirmed += 1
                    continue
                case .conflict:
                    message = "网站上的标签已变化，请刷新后重试。"
                case .unknown:
                    message = "结果暂未确认，请刷新查看。"
                case .draft, .cancelled:
                    message = "操作已停止。"
                default:
                    message = "网站未能保存这项更改，请稍后重试。"
                }
                if confirmed > 0 { message = "已保存 \(confirmed) 项。\(message)" }
                return
            } catch {
                guard await validateScope(), !Task.isCancelled else { return }
                message = errorMessage(error)
                return
            }
        }
        if confirmed == staged.steps.count { message = confirmed == 1 ? "已保存。" : "已保存 \(confirmed) 项。" }
        else { message = confirmed == 0 ? "操作已停止。" : "已保存 \(confirmed) 项，其余未发送。" }
    }

    public func stopAfterCurrent() {
        stopRequested = true
        message = "当前项处理后停止。"
    }

    public func cancelWaiting() {
        stopRequested = true
        cancelWork?()
    }

    public func reconcile(_ snapshot: MyTagsSnapshot) async {
        try? await service.reconcile(snapshot, scope: scope)
    }

    public func changeTagSet(_ action: MyTagsTagSetAction, in snapshot: MyTagsSnapshot) async {
        guard canStage else { return }
        begin()
        let task = Task { try await service.changeTagSet(action, in: snapshot, scope: scope) }
        cancelWork = { task.cancel() }
        defer { busy = false; cancelWork = nil }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard await validateScope(), !Task.isCancelled else { return }
            switch result.status {
            case .confirmed:
                self.snapshot = result.readback?.snapshot
                cacheSaveFailed = result.readback?.cacheSaveFailed ?? false
                message = "已保存。"
            case .unknown:
                message = "结果暂未确认，请刷新查看。"
            case .rejected(let reason):
                switch reason {
                case .collectionLimit: message = "已达到网站允许的标签集数量。"
                case .createUnavailable: message = "网站当前不允许此账号新增标签集。"
                case .invalidName: message = "网站拒绝了这个标签集名称。"
                default: message = "网站当前不允许这项更改。"
                }
            }
        } catch {
            guard await validateScope(), !Task.isCancelled else { return }
            message = errorMessage(error)
        }
    }

    private func errorMessage(_ error: any Error) -> String {
        if error as? CommentMutationError == .pending { return "这项更改仍待确认，请刷新查看。" }
        switch error as? AppError {
        case .invalidInput: return "请检查输入后重试。"
        case .staleSession: return "网站数据已变化，请刷新后重试。"
        default: return "暂时无法保存，请稍后重试。"
        }
    }
}
