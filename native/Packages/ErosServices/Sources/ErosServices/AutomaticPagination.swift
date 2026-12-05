import Foundation

/// Carries a live permission check from the visible page to the repository invocation.
@MainActor public enum PaginationTrigger {
    case manual
    case automatic(when: @MainActor () -> Bool, consumeBudget: (@MainActor () -> Bool)? = nil)

    public var isAutomatic: Bool {
        if case .automatic = self { return true }
        return false
    }

    public var isAllowed: Bool {
        guard !Task.isCancelled else { return false }
        if case let .automatic(allowed, _) = self { return allowed() }
        return true
    }

    func beginRequest() -> Bool {
        guard isAllowed else { return false }
        if case let .automatic(_, consume?) = self { return consume() }
        return true
    }
}

/// Disabling auto pagination withdraws queued work. A dispatched response remains
/// subject to the model's normal scope and cursor validation.
@MainActor public final class AutomaticPagination {
    private struct Work {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var pending: Work?
    private var running: Work?

    public init() {}

    @discardableResult
    public func schedule(_ trigger: PaginationTrigger,
                         load: @escaping @MainActor (PaginationTrigger) async -> Void) -> Task<Void, Never>? {
        guard pending == nil, trigger.isAllowed else { return nil }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self, let work = self.pending, work.id == id else { return }
            self.pending = nil
            guard trigger.isAllowed else { return }
            self.running = work
            defer { if self.running?.id == id { self.running = nil } }
            await load(trigger)
        }
        pending = Work(id: id, task: task)
        return task
    }

    public func cancelPending() {
        pending?.task.cancel()
        pending = nil
    }

    public func cancel() {
        cancelPending()
        running?.task.cancel()
        running = nil
    }
}
