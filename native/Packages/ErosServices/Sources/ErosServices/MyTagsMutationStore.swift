import Foundation
import ErosCore

struct MyTagsTagSetAttempt: Codable, Equatable, Sendable {
    let id: UUID
    let action: MyTagsTagSetAction
    let setID: String
    let previousSetIDs: Set<String>
    let previousTagIDs: Set<String>?
    let startedAt: Date

    init(action: MyTagsTagSetAction, page: MyTagsPage) {
        id = UUID()
        startedAt = Date()
        self.action = action
        setID = page.selectedSetID
        previousSetIDs = Set(page.sets.map(\.id))
        previousTagIDs = page.matchesDeclaredCount == true ? Set(page.entries.map(\.tagID)) : nil
    }

    func confirmedSetID(in page: MyTagsPage) -> String? {
        switch action {
        case .create(let name):
            let added = page.sets.filter { !previousSetIDs.contains($0.id) }
            return previousSetIDs.isSubset(of: Set(page.sets.map(\.id))) && added.count == 1 && added.first?.name == name
                ? added.first?.id : nil
        case .rename(let name):
            return preservesTags(in: page) && page.sets.first(where: { $0.id == setID })?.name == name ? setID : nil
        case .setEnabled(let enabled):
            return preservesTags(in: page) && page.enabled == enabled ? setID : nil
        }
    }

    private func preservesTags(in page: MyTagsPage) -> Bool {
        guard page.selectedSetID == setID else { return false }
        guard let previousTagIDs else { return true }
        return page.matchesDeclaredCount == true && Set(page.entries.map(\.tagID)) == previousTagIDs
    }

    func blocks(_ action: MyTagsTagSetAction, setID: String) -> Bool {
        switch (self.action, action) {
        case (.create(let previous), .create(let next)): previous == next
        case (.create, _), (_, .create): false
        default: self.setID == setID
        }
    }
}

public actor MyTagsMutationStore {
    static let directoryName = "MyTagsOperations-v1"

    private struct TagAttempt: Codable {
        let batchID: UUID
        let step: MyTagsMutationStep
        var previousTagIDs: Set<String>?
        var startedAt: Date?
    }

    private struct Journal: Codable {
        var tags: [TagAttempt] = []
        var sets: [MyTagsTagSetAttempt] = []
    }

    private let root: URL
    private let sessions: any SessionProvider
    private let storageLease: StorageLease?
    private var active = Set<UUID>()
    private var batches: [AccountID: MyTagsMutationBatch] = [:]

    public init(root: URL, sessions: any SessionProvider, storageLease: StorageLease? = nil) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.sessions = sessions
        self.storageLease = storageLease
    }

    private func check(_ scope: SessionScope) async throws {
        guard try await sessions.current().scope == scope else { throw AppError.staleSession }
    }

    private func files(_ scope: SessionScope, filename: String) throws -> AccountFileLocations {
        try AccountFileLocations(root: root, owner: scope.storage.accountID, filename: filename)
    }

    private func decode<Value: Decodable>(_ type: Value.Type, at url: URL) throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 1024 * 1024 else {
            throw AppError.unsupportedContent
        }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func save(_ journal: Journal, scope: SessionScope) throws {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        let data = try JSONEncoder().encode(journal)
        guard data.count <= 1024 * 1024 else { throw AppError.unsupportedContent }
        let url = try files(scope, filename: "pending.json").current
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try StorageBackupPolicy.included.apply(toDirectory: root)
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        #endif
        try data.write(to: url, options: .atomic)
    }

    private func journal(_ scope: SessionScope) throws -> Journal {
        let url = try files(scope, filename: "pending.json").current
        if let value = try decode(Journal.self, at: url) { return value }
        let legacy = try files(scope, filename: "current.json").records { try decode(MyTagsMutationBatch.self, at: $0) }
        var migrated = Journal()
        var imported = Set<UUID>()
        for record in legacy {
            for var step in record.value.steps where step.state == .unknown || step.state == .submitting {
                try step.action.validate()
                guard imported.insert(step.attemptID ?? step.id).inserted else { continue }
                step.state = .unknown
                step.reason = .unconfirmed
                step.latest = nil
                migrated.tags.append(TagAttempt(batchID: record.value.id, step: step))
            }
        }
        if !legacy.isEmpty { try save(migrated, scope: scope) }
        return migrated
    }

    public func prepare(scope: SessionScope) async throws {
        try await check(scope)
        _ = try journal(scope)
    }

    public func stage(_ actions: [MyTagsMutation], scope: SessionScope) async throws -> MyTagsMutationBatch {
        try Task.checkCancellation()
        try await check(scope)
        try Task.checkCancellation()
        let owner = scope.storage.accountID
        guard batches[owner]?.unresolved != true else { throw CommentMutationError.pending }
        let batch = try MyTagsMutationBatch(actions: actions, generation: scope.generation)
        let unresolved = try journal(scope).tags
        guard !actions.contains(where: { action in unresolved.contains { Self.sameTarget($0.step.action, action) } }) else {
            throw CommentMutationError.pending
        }
        batches[owner] = batch
        return batch
    }

    private static func sameTarget(_ lhs: MyTagsMutation, _ rhs: MyTagsMutation) -> Bool {
        if lhs.canonical == rhs.canonical { return true }
        guard let id = lhs.base?.tagID else { return false }
        return id == rhs.base?.tagID
    }

    public func begin(batchID: UUID, stepID: UUID, scope: SessionScope) async throws -> MyTagsMutationStep {
        try Task.checkCancellation()
        try await check(scope)
        try Task.checkCancellation()
        let owner = scope.storage.accountID
        guard var batch = batches[owner], batch.id == batchID, batch.generation == scope.generation,
              !batch.unresolved, let index = batch.steps.firstIndex(where: { $0.id == stepID && $0.state == .draft })
        else { throw CommentMutationError.pending }
        let action = batch.steps[index].action
        var journal = try journal(scope)
        guard !journal.tags.contains(where: { Self.sameTarget($0.step.action, action) }) else { throw CommentMutationError.pending }
        let attempt = UUID()
        batch.steps[index].attemptID = attempt
        batch.steps[index].state = .submitting
        let step = batch.steps[index]
        journal.tags.append(TagAttempt(batchID: batchID, step: step, startedAt: Date()))
        try save(journal, scope: scope)
        active.insert(attempt)
        batches[owner] = batch
        return step
    }

    func rememberTagIDs(_ ids: Set<String>, for step: MyTagsMutationStep, scope: SessionScope) async throws {
        try await check(scope)
        var journal = try journal(scope)
        guard let index = journal.tags.firstIndex(where: { $0.step.attemptID == step.attemptID }) else { throw AppError.staleSession }
        journal.tags[index].previousTagIDs = ids
        try save(journal, scope: scope)
    }

    public func finish(
        batchID: UUID, step: MyTagsMutationStep, state: MyTagsMutationState,
        reason: MyTagsMutationReason?, latest: MyTagsEntry?, scope: SessionScope
    ) async throws -> MyTagsMutationBatch {
        let owner = scope.storage.accountID
        guard let attempt = step.attemptID else { throw AppError.staleSession }
        defer { active.remove(attempt) }
        do { try await check(scope) } catch {
            if batches[owner]?.id == batchID { batches[owner] = nil }
            throw error
        }
        guard var batch = batches[owner], batch.id == batchID,
              let index = batch.steps.firstIndex(where: { $0.id == step.id && $0.attemptID == attempt })
        else { throw AppError.staleSession }
        batch.steps[index].state = state
        batch.steps[index].reason = reason
        batch.steps[index].latest = latest
        defer {
            if state != .confirmed || !batch.hasDrafts { batches[owner] = nil }
            else { batches[owner] = batch }
        }
        if state != .unknown {
            var journal = try journal(scope)
            journal.tags.removeAll { $0.step.attemptID == attempt }
            try save(journal, scope: scope)
        }
        return batch
    }

    func abandon(batchID: UUID, owner: AccountID) {
        if batches[owner]?.id == batchID, batches[owner]?.steps.contains(where: { $0.state == .submitting }) != true {
            batches[owner] = nil
        }
    }

    func checkTagSetTarget(_ action: MyTagsTagSetAction, setID: String, scope: SessionScope) async throws {
        try await check(scope)
        guard try !journal(scope).sets.contains(where: { $0.blocks(action, setID: setID) }) else {
            throw CommentMutationError.pending
        }
    }

    func beginTagSet(_ attempt: MyTagsTagSetAttempt, scope: SessionScope) async throws {
        try await check(scope)
        try Task.checkCancellation()
        var journal = try journal(scope)
        guard !journal.sets.contains(where: { $0.blocks(attempt.action, setID: attempt.setID) }) else {
            throw CommentMutationError.pending
        }
        journal.sets.append(attempt)
        try save(journal, scope: scope)
        active.insert(attempt.id)
    }

    func finishTagSet(_ attempt: MyTagsTagSetAttempt, resolved: Bool, scope: SessionScope) async throws {
        defer { active.remove(attempt.id) }
        guard resolved else { return }
        try await check(scope)
        var journal = try journal(scope)
        journal.sets.removeAll { $0.id == attempt.id }
        try save(journal, scope: scope)
    }

    func removalsNeedingReadback(_ snapshot: MyTagsSnapshot, scope: SessionScope) async throws -> Bool {
        try await check(scope)
        try Task.checkCancellation()
        let page = snapshot.page
        guard page.site == scope.storage.site, page.sets.count > 1, page.matchesDeclaredCount == true else { return false }
        return try journal(scope).tags.contains { record in
            guard canReconcile(record, in: snapshot), case .remove(let base) = record.step.action else { return false }
            return !page.entries.contains { $0.tagID == base.tagID }
        }
    }

    private func canReconcile(_ record: TagAttempt, in snapshot: MyTagsSnapshot) -> Bool {
        !active.contains(record.step.attemptID ?? record.step.id)
            && snapshot.page.selectedSetID == record.step.action.setID
            && (record.startedAt.map { $0 <= snapshot.fetchedAt } ?? true)
    }

    func reconcile(
        _ snapshot: MyTagsSnapshot, scope: SessionScope, allTagIDs: Set<String>? = nil
    ) async throws -> Bool {
        try await check(scope)
        try Task.checkCancellation()
        let page = snapshot.page
        guard page.site == scope.storage.site else { throw AppError.scopeMismatch }
        var journal = try journal(scope)
        let counts = (journal.tags.count, journal.sets.count)
        journal.tags.removeAll { record in
            guard page.matchesDeclaredCount == true, canReconcile(record, in: snapshot) else { return false }
            let action = record.step.action
            switch action {
            case .update(let base, let properties):
                return page.entries.contains { $0.tagID == base.tagID && $0.canonicalName == action.canonical
                    && (try? MyTagsProperties(entry: $0)) == properties }
            case .add(_, _, _, let properties):
                guard let previous = record.previousTagIDs else { return false }
                return page.entries.filter { !previous.contains($0.tagID) && $0.canonicalName == action.canonical
                    && (try? MyTagsProperties(entry: $0)) == properties }.count == 1
            case .remove(let base):
                if let allTagIDs { return !allTagIDs.contains(base.tagID) }
                return page.sets.count == 1 && !page.entries.contains { $0.tagID == base.tagID }
            }
        }
        journal.sets.removeAll {
            !active.contains($0.id) && $0.startedAt <= snapshot.fetchedAt && $0.confirmedSetID(in: page) != nil
        }
        guard counts != (journal.tags.count, journal.sets.count) else { return false }
        try save(journal, scope: scope)
        return true
    }
}
