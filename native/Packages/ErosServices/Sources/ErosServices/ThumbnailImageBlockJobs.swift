import Foundation
import ErosCore

/// Owns image-block submissions independently of the detail view and its menu.
@MainActor public final class ThumbnailImageBlockJobs {
    public enum Outcome: Equatable, Sendable {
        case added, failed
    }

    private struct Job {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var scope: SessionScope?
    private var jobs: [ReaderPageKey: Job] = [:]

    public init() {}

    @discardableResult
    public func use(_ scope: SessionScope?) -> Bool {
        guard self.scope != scope else { return false }
        self.scope = scope
        for job in jobs.values { job.task.cancel() }
        jobs.removeAll()
        return true
    }

    @discardableResult
    public func submit(_ key: ReaderPageKey, scope: SessionScope,
                       operation: @escaping @MainActor () async throws -> Void,
                       completion: @escaping @MainActor (Outcome) -> Void) -> Task<Void, Never>? {
        guard self.scope == scope, key.gallery.site == scope.storage.site, jobs[key] == nil else { return nil }

        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            let outcome: Outcome?
            let diagnostic: AppOperationOutcome
            do {
                try Task.checkCancellation()
                try await operation()
                outcome = .added
                diagnostic = .succeeded
            } catch AppError.staleSession {
                outcome = nil
                diagnostic = .cancelled
            } catch {
                outcome = .failed
                diagnostic = .failed(.from(error))
            }

            guard let self, self.jobs[key]?.id == id else { return }
            self.jobs[key] = nil
            guard !Task.isCancelled, self.scope == scope else { return }
            AppLog.shared.scheduleOperation(area: "reader", phase: "thumbnailBlock", outcome: diagnostic, request: id)
            if let outcome { completion(outcome) }
        }
        jobs[key] = Job(id: id, task: task)
        return task
    }
}
