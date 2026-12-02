import Foundation
import Testing
import ErosCore
import ErosPersistence
import ErosOfflineDemo
import ErosNetworking
@testable import ErosServices
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct DownloadFileDeletionTests {
    private struct Library {
        let base: URL
        let db: SQLiteDatabase
        let owner: AccountID
        var root: URL { base.appendingPathComponent("Downloads") }
        var journal: DownloadFileDeletion { DownloadFileDeletion(root: root, publicRoot: nil) }
        init(_ base: URL, owner: AccountID = AccountID(UUID())) async throws {
            self.base = base; self.owner = owner
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            self.db = try await SQLiteDatabase.open(url: base.appendingPathComponent("library.sqlite"))
        }
        func scope(_ account: AccountID) -> SessionScope {
            SessionScope(storage: StorageScope(accountID: account, site: .eh), generation: 1)
        }
        func coordinator(_ account: AccountID) -> DownloadCoordinator {
            let sessions = MutableSessionProvider(SessionState(scope: scope(account), authentication: .authenticated))
            return DownloadCoordinator(database: db, repository: FixtureGalleryRepository(transport: FixtureTransport(), sessions: sessions),
                sessions: sessions, root: root, validate: { _ in }, load: { _, _ in throw AppError.invalidInput })
        }
        func insert(_ gid: Int64, account: AccountID? = nil) async throws -> DownloadJob {
            let account = account ?? owner, id = UUID()
            let ref = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(gid)), token: SensitiveText("fixture"))
            let job = try DownloadJob(id: id, scope: scope(account).storage, reference: ref, state: .completed,
                totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(1), generation: 3)
            let page = try DownloadPage(jobID: id, index: PageIndex(0), state: .completed,
                relativePath: RelativePath("\(id.uuidString)/0.img"), size: NonnegativeCount(3))
            try await db.saveDownload(DownloadSnapshot(job: job, pages: [page]))
            let dir = root.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: dir.appendingPathComponent("0.img"))
            return job
        }
        func stageRemoval(_ job: DownloadJob, rollback: Bool = false) async throws {
            let journal = self.journal, target = try journal.target(job.id)
            try await db.removeDownload(jobID: job.id, scope: job.scope, expectedGeneration: job.generation) { live in
                try journal.stage(live, expected: target)
                if rollback { throw AppError.cancelled }
            }
        }
    }
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func committedRemovalRecoversOnOwnerActivationAndNeverErasesReusedPublicPath() async throws {
        let base = temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let old = try await Library(base)
        let target = try await old.insert(1), otherOwner = AccountID(UUID())
        let other = try await old.insert(2, account: otherOwner)
        let outside = base.appendingPathComponent("outside")
        try Data("outside".utf8).write(to: outside)
        let original = old.root.appendingPathComponent(target.id.uuidString)
        try fm.createSymbolicLink(at: original.appendingPathComponent("external-link"), withDestinationURL: outside)
        // The database commit succeeded, then the process stopped before recursive cleanup.
        try await old.stageRemoval(target)
        #expect(try old.journal.operations(owner: old.owner, jobID: target.id).count == 1)
        let replacement = try await old.insert(1)
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        try Data("foreign".utf8).write(to: original.appendingPathComponent("0.img"))
        await old.db.close()
        let new = try await Library(base, owner: old.owner)
        let wrong = new.coordinator(otherOwner)
        await wrong.activate(scope: new.scope(otherOwner), foreground: true)
        try await wrong.delete(id: target.id, scope: new.scope(otherOwner))
        #expect(try new.journal.operations(owner: new.owner, jobID: target.id).count == 1)
        let right = new.coordinator(new.owner)
        await right.activate(scope: new.scope(new.owner), foreground: true)
        #expect(try new.journal.operations(owner: new.owner, jobID: target.id).isEmpty)
        try await right.delete(id: target.id, scope: new.scope(new.owner))
        #expect(try Data(contentsOf: original.appendingPathComponent("0.img")) == Data("foreign".utf8))
        #expect(try Data(contentsOf: outside) == Data("outside".utf8))
        for job in [replacement, other] {
            #expect(try await new.db.download(jobID: job.id, account: job.scope.accountID)?.job == job)
            #expect(try Data(contentsOf: new.root.appendingPathComponent("\(job.id.uuidString)/0.img")) == Data("old".utf8))
        }
        let late = try DownloadPage(jobID: target.id, index: PageIndex(0), state: .completed,
            relativePath: RelativePath("\(target.id.uuidString)/0.img"), size: NonnegativeCount(3))
        await #expect(throws: AppError.staleSession) {
            _ = try await new.db.acceptBackgroundPage(jobID: target.id, scope: target.scope, generation: target.generation, page: late) {
                Issue.record("Deleted generation must never promote files")
            }
        }
        await new.db.close()
    }

    @Test func rolledBackRemovalRestoresOnColdOpenButNeverOverwritesAnOccupiedName() async throws {
        let base = temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let old = try await Library(base)
        let job = try await old.insert(7)
        await #expect(throws: AppError.cancelled) { try await old.stageRemoval(job, rollback: true) }
        let original = old.root.appendingPathComponent(job.id.uuidString)
        #expect(!fm.fileExists(atPath: original.path))
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        let foreign = original.appendingPathComponent("foreign")
        try Data([0x33]).write(to: foreign)
        await old.db.close()
        let new = try await Library(base, owner: old.owner)
        let coordinator = new.coordinator(new.owner)
        await coordinator.activate(scope: new.scope(new.owner), foreground: true)
        #expect(try Data(contentsOf: foreign) == Data([0x33]))
        #expect(try new.journal.operations(owner: new.owner, jobID: job.id).count == 1)
        try fm.moveItem(at: original, to: base.appendingPathComponent("preserved"))
        await coordinator.activate(scope: nil, foreground: false)
        await coordinator.activate(scope: new.scope(new.owner), foreground: true)
        #expect(try Data(contentsOf: original.appendingPathComponent("0.img")) == Data("old".utf8))
        #expect(try await new.db.download(jobID: job.id, account: new.owner)?.job == job)
        #expect(try new.journal.operations(owner: new.owner, jobID: job.id).isEmpty)
        await new.db.close()
    }

    @Test(arguments: [false, true]) func rootOrJobReplacementBetweenCaptureAndCommitKeepsBothDirectories(_ replaceRoot: Bool) async throws {
        let base = temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let lib = try await Library(base), job = try await lib.insert(1)
        let journal = lib.journal, original = lib.root.appendingPathComponent(job.id.uuidString)
        let expected = try journal.target(job.id)
        let moved = base.appendingPathComponent("retained")
        try fm.moveItem(at: replaceRoot ? lib.root : original, to: moved)
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: original.appendingPathComponent("0.img"))
        await #expect(throws: StorageDocumentError.invalidFile) {
            try await lib.db.removeDownload(jobID: job.id, scope: job.scope, expectedGeneration: job.generation) {
                try journal.stage($0, expected: expected)
            }
        }
        let old = replaceRoot ? moved.appendingPathComponent(job.id.uuidString) : moved
        #expect(try Data(contentsOf: old.appendingPathComponent("0.img")) == Data("old".utf8))
        #expect(try Data(contentsOf: original.appendingPathComponent("0.img")) == Data("new".utf8))
        #expect(try await lib.db.download(jobID: job.id, account: lib.owner)?.job == job)
        await lib.db.close()
    }

    @Test func backgroundReceiptRestoresStillLiveDirectoryBeforeForegroundRecovery() async throws {
        let base = temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let lib = try await Library(base), job = try await lib.insert(8)
        let dir = lib.root.appendingPathComponent(job.id.uuidString)
        let otherFile = dir.appendingPathComponent("kept")
        try Data([0x11]).write(to: otherFile)
        await #expect(throws: AppError.cancelled) { try await lib.stageRemoval(job, rollback: true) }
        await lib.db.close()
        let reopened = try await Library(base, owner: lib.owner)
        let receiver = BackgroundReceiptReceiver(database: reopened.db, root: reopened.root, validate: { _ in })
        let ticket = try BackgroundTransferTicket(jobID: job.id, generation: job.generation,
            index: PageIndex(0), storage: job.scope)
        _ = try await receiver.accept(ticket: ticket, bytes: Data("old".utf8))
        #expect(try Data(contentsOf: otherFile) == Data([0x11]))
        #expect(try reopened.journal.operations(owner: lib.owner, jobID: job.id).isEmpty)
        await reopened.db.close()
    }

    @Test func archiveStagingAndPublishedPagesMoveTogetherAndSymbolicLinkCannotBeDeleted() async throws {
        let base = temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let draft = MigrationFixture.layout(in: base)
        let layout = StorageLayout(applicationSupport: draft.applicationSupport, documents: draft.documents,
            caches: draft.caches, temporary: draft.temporary, requiresSharedDownloads: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: { _ in })
        let lib = try await LibraryStorage.open(layout: layout, validateImage: { _ in })
        let registered = try #require(lib.publicDownloads)
        let owner = AccountID(UUID()), scope = SessionScope(storage: StorageScope(accountID: owner, site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let archiveStore = try ArchiveOperationStore(url: base.appendingPathComponent("operations.sqlite"))
        let client = HTTPClient(transport: FixtureTransport(), policy: NetworkPolicy())
        let installer = ArchiveFileInstaller(stagingRoot: layout.archiveStaging, downloadsRoot: registered.directory,
            validate: { _ in }, publicRoot: registered)
        let archive = ArchiveOperationService(store: archiveStore, quoteReader: ArchiveQuoteService(client: client, sessions: sessions),
            client: client, sessions: sessions, database: lib.database, installer: installer)
        let coordinator = DownloadCoordinator(database: lib.database,
            repository: FixtureGalleryRepository(transport: FixtureTransport(), sessions: sessions),
            sessions: sessions, root: layout.downloads, validate: { _ in }, load: { _, _ in throw AppError.invalidInput },
            archiveOperations: archive, storageLease: lib.lease, publicRoot: registered)
        let id = UUID()
        let ref = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(9)), token: SensitiveText("fixture"))
        let job = try DownloadJob(id: id, scope: scope.storage, reference: ref, state: .paused,
            totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(0), generation: 4,
            sourceKind: .archive, variant: .original)
        try await lib.database.saveDownload(DownloadSnapshot(job: job, pages: [DownloadPage(jobID: id, index: PageIndex(0), state: .pending)]))
        let published = registered.directory.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: published, withIntermediateDirectories: false)
        let page = published.appendingPathComponent("0.img")
        try Data([1,2]).write(to: page)
        let staged = try installer.prepare(jobID: id), zip = staged.appendingPathComponent("downloaded.zip")
        try Data([3,4]).write(to: zip)
        let moved = base.appendingPathComponent("outside")
        try fm.moveItem(at: staged, to: moved)
        try fm.createSymbolicLink(at: staged, withDestinationURL: moved)
        await #expect(throws: (any Error).self) { try await coordinator.delete(id: id, scope: scope) }
        #expect(try await lib.database.download(jobID: id, account: owner)?.job == job)
        #expect(try Data(contentsOf: moved.appendingPathComponent("downloaded.zip")) == Data([3,4]))
        #expect(try Data(contentsOf: page) == Data([1,2]))
        try fm.removeItem(at: staged)
        try fm.moveItem(at: moved, to: staged)
        if geteuid() != 0 {
            // Published pages are detached first. Refusing the second rename rolls the SQL
            // transaction back and returns the first directory without dropping the archive.
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: layout.archiveStaging.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: layout.archiveStaging.path) }
            await #expect(throws: (any Error).self) { try await coordinator.delete(id: id, scope: scope) }
            #expect(try await lib.database.download(jobID: id, account: owner)?.job == job)
            #expect(try Data(contentsOf: zip) == Data([3,4]))
            #expect(try Data(contentsOf: page) == Data([1,2]))
        }
        try await coordinator.delete(id: id, scope: scope)
        #expect(try await lib.database.download(jobID: id, account: owner) == nil)
        #expect(!fm.fileExists(atPath: staged.path) && !fm.fileExists(atPath: published.path))
        #expect(registered.deletionJournal.path.hasPrefix(layout.applicationSupport.path + "/"))
        await coordinator.stopForMaintenance()
        try await lib.closeForMaintenance()
        try await archiveStore.checkpointAndClose()
    }

    @Test(.enabled(if: geteuid() != 0), arguments: [false, true])
    func permissionFailuresRetryThroughDeleteAndColdActivation(_ cold: Bool) async throws {
        let fm = FileManager.default, base = temporary()
        defer { try? fm.removeItem(at: base) }
        let lib = try await Library(base), job = try await lib.insert(1), scope = lib.scope(lib.owner)
        let coordinator = lib.coordinator(lib.owner)
        let original = lib.root.appendingPathComponent(job.id.uuidString)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lib.root.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.root.path) }
        await #expect(throws: (any Error).self) { try await coordinator.delete(id: job.id, scope: scope) }
        #expect(try await lib.db.download(jobID: job.id, account: lib.owner)?.job == job)
        #expect(try Data(contentsOf: original.appendingPathComponent("0.img")) == Data("old".utf8))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.root.path)
        // The top directory can be renamed; a child denies unlink after COMMIT.
        let nested = original.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: nested.appendingPathComponent("page"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: nested.path)
        await #expect(throws: (any Error).self) { try await coordinator.delete(id: job.id, scope: scope) }
        #expect(try await lib.db.download(jobID: job.id, account: lib.owner) == nil)
        let operation = try #require(try lib.journal.operations(owner: lib.owner, jobID: job.id).first)
        let data = lib.root.deletingLastPathComponent().appendingPathComponent(".Downloads-deletions-v1/\(lib.owner.value.uuidString)/\(operation.job.uuidString)/\(operation.id.uuidString)/files")
        #expect(try Data(contentsOf: data.appendingPathComponent("nested/page")) == Data("old".utf8))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.appendingPathComponent("nested").path)
        if cold {
            await lib.db.close()
            let reopened = try await Library(base, owner: lib.owner)
            await reopened.coordinator(lib.owner).activate(scope: scope, foreground: true)
            await reopened.db.close()
        } else {
            try await coordinator.delete(id: job.id, scope: scope)
            try await coordinator.delete(id: job.id, scope: scope)
            await lib.db.close()
        }
        #expect(!fm.fileExists(atPath: data.path))
        #expect(try lib.journal.operations(owner: lib.owner, jobID: job.id).isEmpty)
    }
}
