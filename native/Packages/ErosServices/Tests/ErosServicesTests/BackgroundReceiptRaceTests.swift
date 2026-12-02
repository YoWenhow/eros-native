import Foundation
import Synchronization
import Testing
import ErosCore
import ErosPersistence
import ErosOfflineDemo
@testable import ErosServices

struct BackgroundReceiptRaceTests {
    private let bytes = Data("image-one".utf8)

    private struct Library {
        let base: URL
        let storage: LibraryStorage
        let scope: SessionScope
        let receiver: BackgroundReceiptReceiver
        let summary: GallerySummary
        init(count: Int) async throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let draft = MigrationFixture.layout(in: base)
            let layout = StorageLayout(applicationSupport: draft.applicationSupport, documents: draft.documents,
                caches: draft.caches, temporary: draft.temporary, requiresSharedDownloads: true)
            let validate: ArchiveFileInstaller.ImageValidator = { data in
                guard data.starts(with: Data("image".utf8)) else { throw AppError.unsupportedContent }
            }
            try await DownloadStorageMigration.prepareSharedDownloads(in: layout, validateImage: validate)
            storage = try await LibraryStorage.open(layout: layout, validateImage: validate)
            scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
            let ref = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(42)), token: SensitiveText("fixture"))
            summary = try GallerySummary(reference: ref, title: "Fixture", pageCount: NonnegativeCount(count))
            receiver = BackgroundReceiptReceiver(database: storage.database, root: storage.layout.downloads, validate: validate,
                imageBlocks: storage.imageBlocks, storageLease: storage.lease, publicRoot: storage.publicDownloads)
        }
        func insert() async throws -> (DownloadJob, BackgroundTransferTicket) {
            let count = try #require(summary.pageCount), id = UUID()
            let job = try DownloadJob(id: id, scope: scope.storage, reference: summary.reference, state: .queued,
                totalPages: count, completedPages: NonnegativeCount(0), generation: 1)
            let pages = try (0..<count.value).map { try DownloadPage(jobID: id, index: PageIndex($0), state: .pending) }
            _ = try await storage.database.insertDownloadWithLibrary(summary: summary, snapshot: DownloadSnapshot(job: job, pages: pages))
            return (job, BackgroundTransferTicket(jobID: id, generation: 1, index: try PageIndex(0), storage: scope.storage))
        }
    }

    @Test func ackBeforeRegistrationIgnoresLateCheckpointsAndUsesPublishedBytes() async throws {
        let lib = try await Library(count: 2)
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, ticket) = try await lib.insert(), db = lib.storage.database
        _ = try await lib.receiver.accept(ticket: ticket, bytes: bytes)
        var admissions = BackgroundTransferAdmissions()
        admissions.retire(ticket)  // No live admission exists yet.
        for state: DownloadPageState in [.resolving, .downloading, .verifying] {
            let intermediate = try DownloadPage(jobID: job.id, index: ticket.index, state: state)
            let current = try await db.checkpointPageDownload(job: job, page: intermediate, state: .downloading)
            #expect(current.completedPages.value == 1)
        }
        let attempt = try admissions.begin(ticket)
        let value = try await lib.receiver.loadUnlessCommitted(ticket: ticket) {
            Issue.record("A valid durable receipt must prevent the media GET")
            throw AppError.invalidInput
        }
        #expect(value == bytes)
        #expect(try await db.committedDisplayPage(jobID: job.id, scope: job.scope, generation: 1, index: ticket.index)?.state == .completed)
        let oldGeneration = BackgroundTransferTicket(jobID: job.id, generation: 0, index: ticket.index, storage: ticket.storage)
        await #expect(throws: AppError.staleSession) {
            _ = try await lib.receiver.loadUnlessCommitted(ticket: oldGeneration) { throw AppError.invalidInput }
        }
        _ = admissions.end(attempt)
        try await lib.storage.closeForMaintenance()
    }

    @Test func ackDuringAdmissionTurnsRevokedStartIntoTheVerifiedReceipt() async throws {
        let lib = try await Library(count: 2)
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (_, ticket) = try await lib.insert()
        let state = Mutex(BackgroundTransferAdmissions())
        let attempt = try state.withLock { try $0.begin(ticket) }
        let value = try await lib.receiver.loadUnlessCommitted(ticket: ticket) {
            _ = try await lib.receiver.accept(ticket: ticket, bytes: self.bytes)
            state.withLock { $0.retire(ticket) }
            guard state.withLock({ $0.contains(attempt) }) else { throw CancellationError() }
            Issue.record("A retired attempt cannot submit")
            throw AppError.invalidInput
        }
        #expect(value == bytes && state.withLock { $0.count } == 0)
        let next = BackgroundTransferTicket(jobID: ticket.jobID, generation: ticket.generation, index: try PageIndex(1), storage: ticket.storage)
        await #expect(throws: CancellationError.self) {
            _ = try await lib.receiver.loadUnlessCommitted(ticket: next) { throw CancellationError() }
        }
        try await lib.storage.closeForMaintenance()
    }

    @Test func changedOrMissingPageUsesTransferAndCanRestoreMatchingCompletedFile() async throws {
        let lib = try await Library(count: 1)
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, ticket) = try await lib.insert(), db = lib.storage.database
        _ = try await lib.receiver.accept(ticket: ticket, bytes: bytes)
        let root = try #require(lib.storage.publicDownloads)
        let file = root.directory.appendingPathComponent("\(job.id.uuidString)/0.img")
        let foreign = Data("image-two".utf8) // Same size, decodes, different digest.
        try foreign.write(to: file)
        let transfers = Mutex(0)
        let recover: @Sendable () async throws -> Data = { transfers.withLock { $0 += 1 }; return self.bytes }
        #expect(try await lib.receiver.loadUnlessCommitted(ticket: ticket, transfer: recover) == bytes)
        #expect(try Data(contentsOf: file) == foreign)
        try FileManager.default.moveItem(at: file, to: lib.base.appendingPathComponent("preserved-external-file"))
        let fetched = try await lib.receiver.loadUnlessCommitted(ticket: ticket, transfer: recover)
        #expect(transfers.withLock { $0 } == 2)
        let page = try #require(try await db.committedDisplayPage(jobID: job.id, scope: job.scope, generation: 1, index: ticket.index))
        let temporary = try root.temporaryPage()
        defer { try? FileManager.default.removeItem(at: temporary) }
        try fetched.write(to: temporary)
        let repaired = try await db.checkpointPageDownload(job: job, page: page, state: .downloading) {
            try root.publishFile(temporary, to: file)
        }
        #expect(repaired.state == .completed && repaired.completedPages.value == 1)
        #expect(try await lib.receiver.loadUnlessCommitted(ticket: ticket) { throw AppError.invalidInput } == bytes)
        try await lib.storage.closeForMaintenance()
    }

    @Test func foregroundWorkerCompletesWithoutRedownloadingOrOverwritingDaemonPage() async throws {
        let lib = try await Library(count: 2)
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, _) = try await lib.insert()
        let sessions = MutableSessionProvider(SessionState(scope: lib.scope, authentication: .authenticated))
        let submitted = Mutex<[Int]>([])
        let worker = DownloadCoordinator(database: lib.storage.database,
            repository: FixtureGalleryRepository(transport: FixtureTransport(), sessions: sessions), sessions: sessions,
            root: lib.storage.layout.downloads, validate: { _ in }, load: { _,_ in throw AppError.invalidInput },
            backgroundLoad: { ticket, _, index in
                if index.value == 0 { _ = try await lib.receiver.accept(ticket: ticket, bytes: self.bytes) }
                return try await lib.receiver.loadUnlessCommitted(ticket: ticket) {
                    submitted.withLock { $0.append(index.value) }
                    return self.bytes
                }
            }, imageBlocks: lib.storage.imageBlocks, storageLease: lib.storage.lease,
            publicRoot: lib.storage.publicDownloads, receiptReceiver: lib.receiver)
        await worker.activate(scope: lib.scope, foreground: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var final: DownloadJob?
        while ContinuousClock.now < deadline {
            final = try await lib.storage.database.storedDownloadJob(jobID: job.id, account: lib.scope.storage.accountID)
            if final?.state == .completed || final?.state == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(final?.state == .completed && final?.completedPages.value == 2)
        #expect(submitted.withLock { $0 } == [1])
        await worker.stopForMaintenance()
        try await lib.storage.closeForMaintenance()
    }
}
