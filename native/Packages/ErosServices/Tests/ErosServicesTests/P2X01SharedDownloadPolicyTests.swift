import ErosCore
import ErosOfflineDemo
import ErosPersistence
import Foundation
import Testing
@testable import ErosServices

@Suite struct P2X01SharedDownloadPolicyTests {
    private static let validator = MigrationFixture.validator
    private static let fixtureAvailable = ProcessInfo.processInfo.environment["EROS_P2X01_FIXTURE_ROOT"] != nil
    private enum Interrupted: Error { case stopped }

    private func shared(_ base: StorageLayout) -> StorageLayout {
        StorageLayout(applicationSupport: base.applicationSupport, documents: base.documents,
            caches: base.caches, temporary: base.temporary, requiresSharedDownloads: true)
    }

    @Test func firstLaunchAndDaemonRequireRegisteredDocuments() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let layout = shared(MigrationFixture.layout(in: root))
        let recovery = BackgroundDownloadRecovery(layout: layout, validateImage: Self.validator) { generation in
            #expect(generation.storage.publicDownloads != nil)
        }

        await #expect(throws: StorageMaintenanceError.sharedDownloadsNeedPreparation) {
            _ = try await recovery.prepare(protectedStorageAvailable: true)
        }
        #expect(!files.fileExists(atPath: layout.downloads.path))
        #expect(!files.fileExists(atPath: layout.documentsDownloads.path))
        try await recovery.prepareSharedDownloads()
        let opened = try await recovery.prepare(protectedStorageAvailable: true)
        #expect(opened.storage.layout.downloads == layout.documentsDownloads)
        #expect(try layout.storageControl.load()?.root == .documents)
        #expect(files.fileExists(atPath: layout.publicLibrary.appendingPathComponent("UserNotes").path))
        #expect(!files.fileExists(atPath: layout.downloads.path))
        try await opened.storage.closeForMaintenance()
        await #expect(throws: DownloadStorageMigrationError.maintenanceRequired) {
            try await DownloadStorageMigration.restorePrivate.perform(in: layout, validateImage: Self.validator)
        }
        let reopened = try await recovery.prepare(protectedStorageAvailable: true, resuming: true)
        #expect(reopened.storage.lease.id != opened.storage.lease.id)
        #expect(reopened.storage.layout.downloads == layout.documentsDownloads)
        try await reopened.storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable), arguments: [
        DownloadStorageMigration.Checkpoint.journalSaved, .snapshotsSaved, .planSaved, .fileCopied(2),
        .verified, .renamed, .published, .activated
    ])
    func privateUpgradeResumesEachInterruptedPhase(_ stop: DownloadStorageMigration.Checkpoint) async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let originalFiles = try MigrationFixture.files(in: layout.downloads)
        let original = try await fixture.open()
        let folders = try await original.database.listFolders(account: MigrationFixture.primaryOwner)
        try await original.closeForMaintenance()

        await #expect(throws: Interrupted.stopped) {
            try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator,
                capacity: { _ in Int64.max }, reached: { if $0 == stop { throw Interrupted.stopped } })
        }
        let before = try fixture.record()
        if stop != .activated {
            await #expect(throws: StorageMaintenanceError.sharedDownloadsNeedPreparation) {
                _ = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
            }
        }
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let reopened = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        #expect(reopened.layout.downloads == layout.documentsDownloads)
        #expect(try fixture.record().activationID == before.maintenanceID)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == originalFiles.filter { $0.key.hasSuffix(".img") })
        #expect(try MigrationFixture.files(in: layout.downloads) == originalFiles)
        #expect(try await reopened.database.listFolders(account: MigrationFixture.primaryOwner) == folders)
        let retained = try await reopened.database.download(jobID: MigrationFixture.retainedID, account: MigrationFixture.primaryOwner)
        #expect(retained?.job.variant == .original)
        try await reopened.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable), arguments: ["schema1", "schema2", "schema3", "schema4-wal"])
    func productionUpgradeAcceptsOldSchemaAndWAL(_ name: String) async throws {
        let fixture = try MigrationFixture(name)
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let original = try MigrationFixture.files(in: layout.downloads)
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let storage = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        #expect(try await storage.database.schemaVersion() == 4)
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == original.filter { $0.key.hasSuffix(".img") })
        try await storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func occupyingParentAndLowSpaceKeepOriginalBytesAndResume() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let blocker = Data("an existing document".utf8)
        try blocker.write(to: layout.publicLibrary)
        let original = try MigrationFixture.files(in: layout.downloads)
        await #expect(throws: DownloadStorageMigrationError.insufficientSpace) {
            try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator,
                capacity: { _ in 0 }, reached: { _ in })
        }
        let waiting = try fixture.record()
        let id = try #require(waiting.maintenanceID)
        let preserved = layout.recoveryWorkspace(id).appendingPathComponent("PreviousSharedLibrary")
        #expect(try Data(contentsOf: preserved) == blocker)
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        #expect(!FileManager.default.fileExists(atPath: layout.documentsDownloads.path))
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)

        let storage = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        #expect(try fixture.record().activationID == id)
        #expect(try Data(contentsOf: preserved) == blocker)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == original.filter { $0.key.hasSuffix(".img") })
        try await storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func repairsReplacedRootWithoutOverwritingUnknownFilesOrLosingValidSharedPages() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let files = FileManager.default
        let inbox = BackgroundDownloadInbox(directory: layout.inbox)
        let ticket = try #require(try inbox.load().values.first?.ticket)
        let target = layout.documentsDownloads.appendingPathComponent(ticket.jobID.uuidString).appendingPathComponent("1.img")
        let recovery = BackgroundDownloadRecovery(layout: layout, validateImage: Self.validator) { _ in }
        try await recovery.prepareSharedDownloads()
        let prior = try await recovery.prepare(protectedStorageAvailable: true)
        _ = try await prior.receipts.accept(ticket: ticket, bytes: inbox.read(ticket))
        #expect(try Data(contentsOf: target) == Self.image)
        let before = try MigrationFixture.files(in: layout.documentsDownloads)
        let original = try MigrationFixture.files(in: layout.downloads)

        // A copy to the same name has a different inode, including on the same disk.
        let moved = fixture.root.appendingPathComponent("outside-documents")
        try files.moveItem(at: layout.documentsDownloads, to: moved)
        try files.copyItem(at: moved, to: layout.documentsDownloads)
        let foreign = Data("user file".utf8)
        try foreign.write(to: layout.documentsDownloads.appendingPathComponent("user.txt"))

        await #expect(throws: StorageMaintenanceError.sharedDownloadsNeedPreparation) {
            _ = try await recovery.prepare(protectedStorageAvailable: true)
        }
        #expect(!prior.storage.lease.isActive)
        try await recovery.prepareSharedDownloads()
        let repaired = try await recovery.prepare(protectedStorageAvailable: true)
        #expect(repaired.storage.layout.downloads == layout.documentsDownloads)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == before)
        let id = try #require(try fixture.record().activationID)
        let displaced = layout.recoveryWorkspace(id).appendingPathComponent("PreviousSharedDownloads/user.txt")
        #expect(try Data(contentsOf: displaced) == foreign)
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        #expect(repaired.storage.publicDownloads?.missingPagesAtRegistration == 0)
        try await repaired.storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func missingDirectoryIsRecreatedWithVerifiedCopiesAndNoPrivatePublication() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let layout = shared(fixture.layout)
        let recovery = BackgroundDownloadRecovery(layout: layout, validateImage: Self.validator) { _ in }
        let inbox = BackgroundDownloadInbox(directory: layout.inbox)
        let ticket = try #require(try inbox.load().values.first?.ticket)
        let original = try MigrationFixture.files(in: layout.downloads)
        try await recovery.prepareSharedDownloads()
        let prior = try await recovery.prepare(protectedStorageAvailable: true)
        let registered = try #require(prior.storage.publicDownloads)
        var invalidations = registered.invalidationEvents().makeAsyncIterator()
        let saved = fixture.root.appendingPathComponent("removed-shared-root")
        try files.moveItem(at: layout.documentsDownloads, to: saved)
        await #expect(throws: StorageMaintenanceError.downloadRootUnavailable) {
            _ = try await prior.receipts.accept(ticket: ticket, bytes: inbox.read(ticket))
        }
        #expect(!prior.storage.lease.isActive)
        await #expect(invalidations.next() != nil)
        await #expect(invalidations.next() == nil)
        try await recovery.prepareSharedDownloads()
        let repaired = try await recovery.prepare(protectedStorageAvailable: true)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == original.filter { $0.key.hasSuffix(".img") })
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        let published = try await repaired.receipts.accept(ticket: ticket, bytes: inbox.read(ticket))
        #expect(published.job.state == .completed)
        #expect(try Data(contentsOf: layout.documentsDownloads.appendingPathComponent("\(ticket.jobID.uuidString)/1.img")) == Self.image)
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        try await repaired.storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func missingOriginalsLeaveTheLibraryIntactAndARegisteredEmptyRoot() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let files = FileManager.default
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let original = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        let rows = try await original.database.listItems(target: .all, account: MigrationFixture.primaryOwner)
        try await original.closeForMaintenance()
        // Neither directory is in a recognized recovery location after the move.
        try files.moveItem(at: layout.downloads, to: fixture.root.appendingPathComponent("old-private"))
        try files.moveItem(at: layout.documentsDownloads, to: fixture.root.appendingPathComponent("old-shared"))
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)

        let repaired = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        #expect(repaired.layout.downloads == layout.documentsDownloads)
        #expect(try files.contentsOfDirectory(atPath: layout.documentsDownloads.path).isEmpty)
        #expect((repaired.publicDownloads?.missingPagesAtRegistration ?? 0) > 0)
        #expect(try await repaired.database.listItems(target: .all, account: MigrationFixture.primaryOwner) == rows)
        #expect(!files.fileExists(atPath: layout.downloads.path))
        try await repaired.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func renamedSharedFolderReattachesTheSameRegistration() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let before = try fixture.record()
        let contents = try MigrationFixture.files(in: layout.documentsDownloads)
        try FileManager.default.moveItem(at: layout.documentsDownloads, to: layout.publicLibrary.appendingPathComponent("Downloads renamed"))
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        #expect(try fixture.record() == before)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == contents)
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func missingControlDirectoryNeverReactivatesTheOriginal() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let original = try MigrationFixture.files(in: layout.downloads)
        let prior = try fixture.record()
        try FileManager.default.moveItem(at: layout.controlDirectory, to: fixture.root.appendingPathComponent("saved-control"))
        await #expect(throws: StorageMaintenanceError.sharedDownloadsNeedPreparation) {
            _ = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        }
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let reopened = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        #expect(reopened.layout.downloads == layout.documentsDownloads)
        #expect(try fixture.record().activationID != prior.activationID)
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        #expect(try MigrationFixture.files(in: layout.documentsDownloads) == original.filter { $0.key.hasSuffix(".img") })
        try await reopened.closeForMaintenance()
    }

    @MainActor @Test(arguments: [DownloadVariant.display, .original])
    func pageWorkerPublishesAllVersionsInDocuments(_ variant: DownloadVariant) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let layout = shared(MigrationFixture.layout(in: root))
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let storage = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let repositories = FixtureGalleryRepository(transport: FixtureTransport(), sessions: sessions)
        let worker = DownloadCoordinator(database: storage.database, repository: repositories, sessions: sessions,
            root: layout.downloads, validate: Self.validator, load: { _, _ in Self.image },
            originalLoad: { _, _, _ in Self.image }, storageLease: storage.lease, publicRoot: storage.publicDownloads)
        let summary = try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(42)),
            token: SensitiveText("demotoken")), title: "Synthetic", pageCount: NonnegativeCount(3))
        let detail = GalleryDetailViewModel(repository: repositories)
        await detail.load(reference: summary.reference, scope: scope)
        let snapshot = try #require(detail.detail)
        #expect(!snapshot.tags.isEmpty)
        let metadata = try #require(detail.downloadMetadata)
        let destination = DownloadDestinationModel(store: storage.database, sessions: sessions, scope: scope,
            enqueuer: worker, summary: snapshot.summary, metadata: metadata, galleryInfo: detail.downloadGalleryInfo)
        await worker.activate(scope: scope, foreground: true)
        await destination.load()
        await destination.selectVariant(variant)
        #expect(await destination.start())
        guard case .inserted(let id) = destination.result else { throw AppError.invalidInput }
        #expect(try await storage.database.downloadLibraryItem(jobID: id, account: scope.storage.accountID)?.metadata == metadata)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var durable: DownloadJob?
        while ContinuousClock.now < deadline {
            durable = try await storage.database.download(jobID: id, scope: scope.storage)?.job
            if durable?.state == .completed || durable?.state == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(durable?.state == .completed)
        #expect(durable?.variant == variant)
        for index in 0..<3 {
            #expect(try Data(contentsOf: layout.documentsDownloads.appendingPathComponent("\(id.uuidString)/\(index).img")) == Self.image)
        }
        let infoStore = DownloadGalleryInfoStore(database: storage.database, root: layout.downloads, publicRoot: storage.publicDownloads)
        let info: DownloadGalleryInfo?
        while ContinuousClock.now < deadline {
            if (try? await infoStore.read(jobID: id, account: scope.storage.accountID, gid: summary.reference.key.galleryID)) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        info = try await infoStore.read(jobID: id, account: scope.storage.accountID, gid: summary.reference.key.galleryID)
        #expect(info?.tags == snapshot.tags)
        #expect(info?.sourceSite == .eh)
        #expect(!files.fileExists(atPath: layout.downloads.path))
        await worker.stopForMaintenance()
        try await storage.closeForMaintenance()
    }

    @Test(.enabled(if: Self.fixtureAvailable)) func archivePublicationUsesRegisteredDirectoryForPagesAndReceipt() async throws {
        let fixture = try MigrationFixture()
        defer { fixture.remove() }
        let layout = shared(fixture.layout)
        let original = try MigrationFixture.files(in: layout.downloads)
        try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: Self.validator)
        let storage = try await LibraryStorage.open(layout: layout, validateImage: Self.validator)
        let installer = ArchiveFileInstaller(stagingRoot: layout.archiveStaging, downloadsRoot: layout.downloads,
            validate: Self.validator, publicRoot: storage.publicDownloads)
        let zip = layout.archiveStaging.appendingPathComponent("\(MigrationFixture.archiveID.uuidString)/synthetic.zip")
        let published = try installer.publish(archiveURL: zip, jobID: MigrationFixture.archiveID, expectedPages: 2)
        #expect(try installer.recover(jobID: MigrationFixture.archiveID, expectedPages: 2) == published)
        #expect(published.count == 2)
        let directory = layout.documentsDownloads.appendingPathComponent(MigrationFixture.archiveID.uuidString)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["0.img", "1.img", "receipt.json"])
        #expect(try MigrationFixture.files(in: layout.downloads) == original)
        try await storage.closeForMaintenance()
    }

    private static let image = MigrationFixture.image
}
