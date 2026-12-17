import Foundation
import Testing
import ErosCore
@testable import ErosPersistence

struct ArchiveOperationStoreTests {
    @Test func journalSurvivesReopenAndDeduplicatesByFullArchiveIdentity() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let url=root.appendingPathComponent("archive.sqlite"), owner=AccountID(UUID())
        let store=try ArchiveOperationStore(url:url)
        let first=try ArchiveOperation(owner:owner,gallery:GalleryID(42),variant:.original,addedAt:Date())
        let inserted=try await store.insert(first)
        let duplicate=try ArchiveOperation(owner:owner,gallery:GalleryID(42),variant:.original,addedAt:Date())
        #expect(try await store.insert(duplicate) == inserted)
        let display=try ArchiveOperation(owner:owner,gallery:GalleryID(42),variant:.display,addedAt:Date())
        #expect(try await store.insert(display).id != inserted.id)
        let scope=SessionScope(storage:StorageScope(accountID:owner,site:.ex),generation:1)
        var changed=first; try changed.beginQuote(scope:scope)
        try await store.replace(changed,expected:first)
        await #expect(throws:AppError.staleSession) { try await store.replace(changed,expected:first) }
        let reopened=try ArchiveOperationStore(url:url)
        #expect(try await reopened.operation(key:first.contentKey) == changed)
        #expect(try await reopened.operation(key:DownloadContentKey(account:AccountID(UUID()),gallery:GalleryID(42),sourceKind:.archive,variant:.original)) == nil)
    }
    @Test func creatingJournalRestoresAsUnknownWithoutSecrets() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try ArchiveOperationStore(url:root.appendingPathComponent("journal.sqlite")), owner=AccountID(UUID()), now=Date()
        let scope=SessionScope(storage:StorageScope(accountID:owner,site:.ex),generation:1)
        let initial=try ArchiveOperation(owner:owner,gallery:GalleryID(42),variant:.original,addedAt:now)
        _=try await store.insert(initial)
        let q=try ArchiveQuote(scope:scope,gallery:GalleryID(42),variant:.original,price:.free,sizeLabel:"1 MiB",serverBinding:SensitiveText("synthetic-private"),acquiredAt:now,expiresAt:now.addingTimeInterval(30))
        var changed=initial; try changed.beginQuote(scope:scope); try changed.receiveQuote(q,scope:scope)
        try changed.authorizeCreation(confirmed:q,fresh:q,scope:scope,now:now)
        try await store.replace(changed,expected:initial)
        var loaded=try #require(try await store.operation(key:initial.contentKey))
        try loaded.recover(scope:scope)
        #expect(loaded.state == .creationUnknown && loaded.purchaseAttempted)
    }

    @Test func newAttemptArchivesOnlyTheMatchingSnapshotAndRollsBackOnConflict() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("archive.sqlite")
        let store = try ArchiveOperationStore(url: url)
        let owner = AccountID(UUID()), now = Date(), gallery = try GalleryID(42)
        let scope = SessionScope(storage: StorageScope(accountID: owner, site: .eh), generation: 1)
        let quote = try ArchiveQuote(scope: scope, gallery: gallery, variant: .display, price: .free,
            sizeLabel: "1 MiB", serverBinding: SensitiveText("synthetic-private"),
            acquiredAt: now, expiresAt: now.addingTimeInterval(30))
        func preparing(_ initial: ArchiveOperation) throws -> ArchiveOperation {
            var op = initial
            try op.beginQuote(scope: scope)
            try op.receiveQuote(quote, scope: scope)
            try op.authorizeCreation(confirmed: quote, fresh: quote, scope: scope, now: now)
            return op
        }
        let first = try ArchiveOperation(owner: owner, gallery: gallery, variant: .display, addedAt: now)
        _ = try await store.insert(first)
        var unknown = try preparing(first)
        try unknown.creationUncertain(scope: scope, lastConfirmed: .attemptRecorded)
        try await store.replace(unknown, expected: first)
        let other = try ArchiveOperation(owner: owner, gallery: gallery, variant: .original, addedAt: now)
        _ = try await store.insert(other)
        let conflict = try preparing(ArchiveOperation(id: other.id, owner: owner, gallery: gallery,
                                                      variant: .display, addedAt: now))
        await #expect(throws: PersistenceError.self) { try await store.beginNewAttempt(conflict, replacing: unknown) }
        #expect(try await store.operation(key: first.contentKey) == unknown)
        let next = try preparing(ArchiveOperation(owner: owner, gallery: gallery, variant: .display, addedAt: now))
        let second = try ArchiveOperationStore(url: url)
        try await store.beginNewAttempt(next, replacing: unknown)
        await #expect(throws: AppError.staleSession) { try await second.beginNewAttempt(next, replacing: unknown) }
        await #expect(throws: AppError.staleSession) { try await second.replace(unknown, expected: unknown) }
        #expect(try await second.operation(key: first.contentKey) == next)
        #expect(try await second.operation(key: other.contentKey) == other)
        let reader = try SQLiteConnection(path: url.path, migrations: [Migration(version: 1, statements: [])])
        let rows = try reader.rows("SELECT payload FROM archive_operation_history")
        #expect(rows.count == 1)
        guard case .blob(let data) = rows.first?.first else { Issue.record("missing historical attempt"); return }
        #expect(try JSONDecoder().decode(ArchiveOperation.self, from: data) == unknown)
        #expect(!String(decoding: data, as: UTF8.self).contains("synthetic-private"))
    }
}
