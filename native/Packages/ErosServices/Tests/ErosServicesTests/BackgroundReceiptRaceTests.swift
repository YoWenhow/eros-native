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
        init(count: Int, validate: @escaping ArchiveFileInstaller.ImageValidator = { data in
            guard data.starts(with: Data("image".utf8)) else { throw AppError.unsupportedContent }
        }) async throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let draft = MigrationFixture.layout(in: base)
            let layout = StorageLayout(applicationSupport: draft.applicationSupport, documents: draft.documents,
                caches: draft.caches, temporary: draft.temporary, requiresSharedDownloads: true)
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

extension BackgroundReceiptRaceTests {
    /// The session boundary supplies synthetic callbacks to the same inbox and
    /// waiter handoff used by the app's URLSession delegate.
    private final class DelegateFixture: @unchecked Sendable {
        private let lock = NSLock()
        let inbox: BackgroundDownloadInbox
        private var records: [String: BackgroundDownloadInbox.Record] = [:]
        private var admissions = BackgroundTransferAdmissions()
        private var handoff = BackgroundTransferHandoff()
        private var events = BackgroundSessionEvents()

        init(directory: URL) throws {
            inbox = BackgroundDownloadInbox(directory: directory)
            records = try inbox.load()
            _ = events.register {}
        }

        var hasPendingEvents: Bool { lock.withLock { events.isPending } }

        func stage(_ ticket: BackgroundTransferTicket, taskID: Int) throws -> BackgroundTransferAdmissions.Attempt {
            try lock.withLock {
                let attempt = try admissions.begin(ticket)
                records[ticket.key] = .init(ticket: ticket, site: ticket.storage.site, taskID: taskID,
                    complete: false, errorCode: nil)
                try inbox.save(records)
                return attempt
            }
        }

        func register(_ waiter: @escaping BackgroundTransferHandoff.Waiter, ticket: BackgroundTransferTicket, taskID: Int) {
            lock.withLock { handoff.register(waiter, for: ticket, taskID: taskID) }
        }

        func complete(_ bytes: Data, ticket: BackgroundTransferTicket, taskID: Int, route: BackgroundReceiptRoute? = nil) {
            BackgroundTransferHandoff.perform(after: lock) {
                do {
                    return try handoff.receive(bytes, ticket: ticket, taskID: taskID, inbox: inbox, records: &records, route: route)
                } catch {
                    Issue.record("Fixture inbox write failed: \(error)")
                    return nil
                }
            }
        }

        func cancel(_ attempt: BackgroundTransferAdmissions.Attempt) {
            let waiter = lock.withLock { () -> BackgroundTransferHandoff.Waiter? in
                guard admissions.end(attempt), let record = records.removeValue(forKey: attempt.ticket.key) else { return nil }
                try? inbox.remove(record.ticket)
                do { try inbox.save(records) }
                catch { Issue.record("Fixture inbox cleanup failed: \(error)") }
                return handoff.take(record.ticket, taskID: record.taskID)
            }
            waiter?(.failure(CancellationError()))
        }
    }

    private static var pixel: Data {
        // 1 x 1 PNG, unrelated to a user account or server.
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAEElEQVR4AQEFAPr/ADNm//8FAAKYIwyvggAAAABJRU5ErkJggg==")!
    }

    private func pixelLibrary() async throws -> Library {
        try await Library(count: 1) { data in
            guard data == Self.pixel else { throw AppError.unsupportedContent }
        }
    }

    private func arrived(_ semaphore: DispatchSemaphore, seconds: Double = 2) -> Bool {
        semaphore.wait(timeout: .now() + seconds) == .success
    }

    @Test(.timeLimit(.minutes(1)))
    func completionLetsExpirationAndProtectedDataReadProceedBeforeResuming() async throws {
        let lib = try await pixelLibrary()
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, ticket) = try await lib.insert()
        let delegate = try DelegateFixture(directory: lib.storage.layout.inbox)
        let taskID = 17
        let attempt = try delegate.stage(ticket, taskID: taskID)
        let registered = DispatchSemaphore(value: 0)
        let deliveryStarted = DispatchSemaphore(value: 0)
        let releaseDelivery = DispatchSemaphore(value: 0)
        let deliveryFinished = DispatchSemaphore(value: 0)
        let cancellationFinished = DispatchSemaphore(value: 0)
        let protectedDataRead = DispatchSemaphore(value: 0)
        let deliveries = Mutex(0)
        defer { releaseDelivery.signal() }
        let worker = Task {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.register({ result in
                        deliveries.withLock { $0 += 1 }
                        deliveryStarted.signal()
                        // Stand in for waiting on the Swift task-status lock.
                        #expect(self.arrived(releaseDelivery, seconds: 10))
                        continuation.resume(with: result)
                    }, ticket: ticket, taskID: taskID)
                    registered.signal()
                }
            } onCancel: {
                delegate.cancel(attempt)
            }
        }
        try #require(arrived(registered))
        DispatchQueue.global().async {
            delegate.complete(Self.pixel, ticket: ticket, taskID: taskID)
            deliveryFinished.signal()
        }
        try #require(arrived(deliveryStarted))
        // At delivery entry the receipt and manifest must already be durable.
        #expect(try delegate.inbox.read(ticket) == Self.pixel)
        #expect(try delegate.inbox.load()[ticket.key]?.complete == true)
        DispatchQueue.global().async {
            worker.cancel()
            cancellationFinished.signal()
        }
        Task { @MainActor in
            #expect(delegate.hasPendingEvents)
            protectedDataRead.signal()
        }
        #expect(arrived(cancellationFinished), "Expiration waited for a completion that still held the inbox lock")
        #expect(arrived(protectedDataRead), "Main actor could not read protected-data event state during delivery")
        releaseDelivery.signal()
        try #require(arrived(deliveryFinished))
        #expect(try await worker.value == Self.pixel)
        // Cancellation retires the inbox record; the selected waiter retained its own bytes.
        delegate.complete(Self.pixel, ticket: ticket, taskID: taskID)
        delegate.cancel(attempt)
        #expect(deliveries.withLock { $0 } == 1)
        #expect(try delegate.inbox.load().isEmpty)
        #expect(throws: (any Error).self) { try delegate.inbox.read(ticket) }
        #expect(try await lib.storage.database.committedDisplayPage(jobID: job.id, scope: ticket.storage,
            generation: ticket.generation, index: ticket.index) == nil)
        try await lib.storage.closeForMaintenance()
    }

    @Test func cancellationAndDeletionRejectLateAndReplacedTaskCallbacks() async throws {
        let lib = try await pixelLibrary()
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, ticket) = try await lib.insert()
        let delegate = try DelegateFixture(directory: lib.storage.layout.inbox)
        let first = try delegate.stage(ticket, taskID: 17)
        let failures = Mutex(0)
        delegate.register({ result in
            if case .failure(is CancellationError) = result { failures.withLock { $0 += 1 } }
        }, ticket: ticket, taskID: 17)
        delegate.cancel(first)
        delegate.complete(Self.pixel, ticket: ticket, taskID: 17)
        #expect(failures.withLock { $0 } == 1)
        #expect(try delegate.inbox.load().isEmpty)

        let retry = try delegate.stage(ticket, taskID: 18)
        let received = Mutex<[Data]>([])
        delegate.register({ result in
            if case .success(let data) = result { received.withLock { $0.append(data) } }
        }, ticket: ticket, taskID: 18)
        delegate.cancel(first)
        delegate.complete(Self.pixel, ticket: ticket, taskID: 17)
        #expect(try delegate.inbox.load()[ticket.key]?.complete == false)
        #expect(received.withLock { $0 }.isEmpty)
        delegate.complete(Self.pixel, ticket: ticket, taskID: 18)
        delegate.complete(Self.pixel, ticket: ticket, taskID: 18)
        #expect(received.withLock { $0 } == [Self.pixel])
        #expect(try delegate.inbox.read(ticket) == Self.pixel)

        try await lib.storage.database.removeDownload(jobID: job.id, scope: ticket.storage, expectedGeneration: ticket.generation)
        delegate.cancel(retry)
        let orphanRoute = BackgroundReceiptRoute(lease: lib.storage.lease) { delivered, bytes in
            _ = try await lib.receiver.accept(ticket: delivered, bytes: bytes)
        }
        delegate.complete(Self.pixel, ticket: ticket, taskID: 18, route: orphanRoute)
        #expect(try delegate.inbox.load().isEmpty)
        #expect(try await lib.storage.database.storedDownloadJob(jobID: job.id, account: ticket.storage.accountID) == nil)
        await #expect(throws: AppError.staleSession) { try await orphanRoute.deliver(ticket, bytes: Self.pixel) }
        try await lib.storage.closeForMaintenance()
    }

    @Test func unclaimedReceiptIsPersistedAndPublishedOnlyOnce() async throws {
        let lib = try await pixelLibrary()
        defer { try? FileManager.default.removeItem(at: lib.base) }
        let (job, ticket) = try await lib.insert()
        let delegate = try DelegateFixture(directory: lib.storage.layout.inbox)
        let acknowledged = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let attempt = try delegate.stage(ticket, taskID: 17)
        let route = BackgroundReceiptRoute(lease: lib.storage.lease) { delivered, bytes in
            #expect(calls.withLock { $0 += 1; return $0 } == 1)
            #expect(try delegate.inbox.load()[ticket.key]?.complete == true)
            #expect(try delegate.inbox.read(delivered) == bytes)
            _ = try await lib.receiver.accept(ticket: delivered, bytes: bytes)
            delegate.cancel(attempt)
            acknowledged.signal()
        }
        delegate.complete(Self.pixel, ticket: ticket, taskID: 17, route: route)
        delegate.complete(Self.pixel, ticket: ticket, taskID: 17, route: route)
        try #require(arrived(acknowledged))
        #expect(calls.withLock { $0 } == 1)
        #expect(try delegate.inbox.load().isEmpty)
        #expect(try await lib.storage.database.committedDisplayPage(jobID: job.id, scope: ticket.storage,
            generation: ticket.generation, index: ticket.index)?.state == .completed)
        let published = lib.storage.layout.downloads.appendingPathComponent("\(job.id.uuidString)/0.img")
        #expect(try Data(contentsOf: published) == Self.pixel)
        try await lib.storage.closeForMaintenance()
    }
}
