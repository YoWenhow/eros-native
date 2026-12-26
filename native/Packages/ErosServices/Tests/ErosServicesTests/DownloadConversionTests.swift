import Foundation
import Testing
import Synchronization
import ErosCore
import ErosPersistence
@testable import ErosServices

@Suite(.serialized) struct DownloadConversionTests {
    typealias Converter = DownloadConversion
    struct Fixture: Sendable {
        let root: URL
        init(_ directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) {
            self.root = directory
        }
        let owner = AccountID(UUID())
        let id = UUID()
        var directory: URL { root.appendingPathComponent(id.uuidString) }
        var archive: URL { directory.appendingPathComponent(DownloadCBZ.filename) }
        var info: DownloadGalleryInfo { get throws { try DownloadGalleryInfo(summary: CBZTests.summary()) } }
        func open() async throws -> SQLiteDatabase { try await SQLiteDatabase.open(url: root.appendingPathComponent("db.sqlite")) }
        func setup(automatic: Bool = false, storage: LibraryStorage? = nil) async throws -> DownloadSnapshot {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database: SQLiteDatabase
            if let storage { database = storage.database } else { database = try await open() }
            let summary = try CBZTests.summary()
            let job = try DownloadJob(id: id, scope: StorageScope(accountID: owner, site: .eh), reference: summary.reference,
                state: .queued, totalPages: NonnegativeCount(2), completedPages: NonnegativeCount(0), generation: 1)
            let pages = try (0..<2).map { try DownloadPage(jobID: id, index: PageIndex($0), state: .pending) }
            let initial = try DownloadSnapshot(job: job, pages: pages)
            _ = try await database.insertDownloadWithLibrary(summary: summary, snapshot: initial, galleryInfo: info, packWhenComplete: automatic)
            _ = try await database.insertDownloadWithLibrary(summary: summary, snapshot: initial, packWhenComplete: !automatic)
            #expect(try await database.mediaState(id, owner: owner).automatic == automatic)
            #expect(try await database.pendingPacking(owner: owner).isEmpty)
            let done = try CBZTests.images.enumerated().map { i, bytes in
                try bytes.write(to: directory.appendingPathComponent("\(i).img"))
                return try DownloadPage(jobID: id, index: PageIndex(i), state: i == 0 ? .completed : .skipped,
                    relativePath: RelativePath("\(id.uuidString)/\(i).img"), size: NonnegativeCount(bytes.count),
                    contentDigest: DownloadStorageFiles.digest(bytes))
            }
            let snapshot = try DownloadStateMachine.replacing(initial, state: .completed, pages: done)
            try await database.updateDownload(snapshot, expectedGeneration: 1)
            return snapshot
        }
        func converter() async throws -> Converter {
            try await Converter(database: open(), root: root, publicRoot: nil, validate: { data in
                guard CBZTests.images.contains(data) else { throw AppError.parseMismatch }
            }, check: { try Task.checkCancellation() }, scratchRoot: root)
        }
        func verify(_ book: DownloadSnapshot, packed: Bool, finished: Bool = true) async throws {
            DownloadCBZ.evict(archive)
            let database = try await open()
            let media = try await database.mediaState(id, owner: owner)
            #expect((media.archive != nil) == packed)
            if finished {
                #expect(media.journal == nil)
                #expect(FileManager.default.fileExists(atPath: archive.path) == packed)
                for i in 0...1 { #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(i).img").path) != packed) }
            }
            #expect(try await database.download(jobID: id, account: owner) == book)
            for page in book.pages {
                let bytes = try await DownloadMediaReader.bytes(page, root: root, publicRoot: nil, database: database, owner: owner)
                #expect(bytes == CBZTests.images[page.index.value])
            }
            await #expect(throws: AppError.notFound) { _ = try await database.mediaState(id, owner: AccountID(UUID())) }
        }
        func remove() { DownloadCBZ.evict(archive); try? FileManager.default.removeItem(at: root) }
    }

    @Test(arguments: Converter.Checkpoint.allCases)
    func interruptedBothWays(_ checkpoint: Converter.Checkpoint) async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        for packing in [true, false] {
            var worker = try await f.converter()
            worker.fault = { if $0 == checkpoint { throw CancellationError() } }
            let interrupted = worker
            await #expect(throws: CancellationError.self) { try await interrupted.convert(book, info: f.info, packing: packing) }
            let committed = [.switched, .readBack, .cleaning, .cleaned].contains(checkpoint)
            try await f.verify(book, packed: committed ? packing : !packing, finished: false)
            try await f.converter().convert(book, info: f.info, packing: packing)
            try await f.verify(book, packed: packing)
            await #expect(throws: DownloadConversionIssue.sameFormat) { try await f.converter().convert(book, info: f.info, packing: packing) }
            try await f.verify(book, packed: packing)
        }
        try await f.converter().convert(book, info: f.info, packing: true)
        try await f.verify(book, packed: true)
    }

    @Test(arguments: [true, false])
    func cancelDuringWriteReleasesPrivateScratchWithoutDeletingUnknownFiles(_ packing: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        if !packing { try await f.converter().convert(book, info: f.info, packing: true) }
        let visits = Mutex(0)
        let fm = FileManager.default
        var first = try await f.converter()
        first.fault = { point in
            guard point == .writing, visits.withLock({ $0 += 1; return $0 }) == 2 else { return }
            let name = try #require(fm.contentsOfDirectory(atPath: f.root.path).first { $0.hasPrefix("Ehako-conversion-") })
            let scratch = f.root.appendingPathComponent(name)
            try Data([127]).write(to: scratch.appendingPathComponent("unrelated"))
            throw CancellationError()
        }
        let interrupted = first
        await #expect(throws: CancellationError.self) {
            try await interrupted.convert(book, info: f.info, packing: packing)
        }
        let folder = try #require(fm.contentsOfDirectory(atPath: f.root.path).first { $0.hasPrefix("Ehako-conversion-") })
        let scratch = f.root.appendingPathComponent(folder)
        #expect(try fm.contentsOfDirectory(atPath: scratch.path) == ["unrelated"])
        try await f.verify(book, packed: !packing, finished: false)
        try await f.converter().convert(book, info: f.info, packing: packing)
        try await f.verify(book, packed: packing)
        #expect(try Data(contentsOf: scratch.appendingPathComponent("unrelated")) == Data([127]))
    }

    @Test func unpublishedScratchIsReleasedAfterDiskFullAndVerifiedStageCanResume() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        var failed = try await f.converter()
        failed.fault = { if $0 == .writing { throw CocoaError(.fileWriteOutOfSpace) } }
        let full = failed
        await #expect(throws: CocoaError.self) { try await full.convert(book, info: f.info, packing: true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).allSatisfy { !$0.hasPrefix("Ehako-conversion-") })
        var ready = try await f.converter()
        ready.fault = { if $0 == .verified { throw CancellationError() } }
        let stop = ready
        await #expect(throws: CancellationError.self) { try await stop.convert(book, info: f.info, packing: true) }
        try await f.verify(book, packed: false, finished: false)
        var again = try await f.converter()
        again.available = { _ in 0 }
        try await again.convert(book, info: f.info, packing: true)
        try await f.verify(book, packed: true)
    }

    @Test func automaticPreferencePersistsAcrossDuplicatesAndSites() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup(automatic: true)
        let db = try await f.open()
        #expect(try await db.pendingPacking(owner: f.owner) == [f.id])
        #expect(try await db.pendingPacking(owner: AccountID(UUID())).isEmpty)
        let scope = SessionScope(storage: StorageScope(accountID: f.owner, site: .ex), generation: 12)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let coordinator = DownloadCoordinator(database: db, repository: EPUBUnusedRepository(), sessions: sessions, root: f.root,
            validate: { _ in }, load: { _, _ in throw AppError.notFound })
        await coordinator.activate(scope: SessionScope(storage: book.job.scope, generation: 10), foreground: true)
        for _ in 0..<200 {
            let media = try await db.mediaState(f.id, owner: f.owner)
            if media.archive != nil, media.journal == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await f.verify(book, packed: true)
        #expect(try await coordinator.localPage(id: f.id, index: PageIndex(0), scope: scope) == CBZTests.images[0])
        try await coordinator.convert(id: f.id, scope: scope, toCBZ: false)
        #expect(try await db.pendingPacking(owner: f.owner).isEmpty)
        await coordinator.activate(scope: nil, foreground: false)
        try await f.verify(book, packed: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["EROS_P2X01_FIXTURE_ROOT"] != nil))
    func migrateReviewRenameRepairAndReverse() async throws {
        let fixture = try MigrationFixture("empty-schema4")
        defer { fixture.remove() }
        let validate: DownloadCoordinator.Validator = { bytes in
            guard CBZTests.images.contains(bytes) else { throw AppError.parseMismatch }
        }
        let layout = fixture.layout
        let storage = try await LibraryStorage.open(layout: layout, validateImage: validate)
        let f = Fixture(layout.downloads)
        let book = try await f.setup(storage: storage)
        let first = Converter(database: storage.database, root: layout.downloads, publicRoot: nil, validate: validate, check: {})
        try await first.convert(book, info: f.info, packing: true)
        try await storage.closeForMaintenance()
        try await DownloadStorageMigration.moveToDocuments.perform(in: layout, validateImage: validate)
        let shared = try await LibraryStorage.open(layout: layout, resuming: true, validateImage: validate)
        let url = shared.layout.downloads.appendingPathComponent(f.id.uuidString).appendingPathComponent(DownloadCBZ.filename)
        let moved = url.deletingLastPathComponent().appendingPathComponent("renamed.cbz")
        try FileManager.default.moveItem(at: url, to: moved)
        try await shared.closeForMaintenance()
        let review = DownloadFileReconciliation(layout: layout, validate: validate)
        let issues = try await review.review(owner: f.owner)
        let finding = try #require(issues.first)
        #expect(issues.count == 1 && finding.isCBZ && finding.issue == .missing)
        try await review.restore(finding, from: finding.renamedFile, owner: f.owner)
        #expect(try await review.review(owner: f.owner).isEmpty)
        let after = try await LibraryStorage.open(layout: layout, resuming: true, validateImage: validate)
        let last = Converter(database: after.database, root: after.layout.downloads, publicRoot: after.publicDownloads,
                             validate: validate, check: {})
        try await last.convert(book, info: f.info, packing: false)
        #expect(try Data(contentsOf: moved) == Data(contentsOf: f.archive))
        #expect(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("1.img")) == CBZTests.images[1])
        try await after.closeForMaintenance()
    }

    private actor Pause {
        private var signal: CheckedContinuation<Void, Never>?
        var waiting: Bool { signal != nil }
        func suspend() async {
            await withCheckedContinuation { signal = $0 }
        }
        func release() { signal?.resume(); signal = nil }
    }

    @Test(arguments: [false, true])
    func concurrentStartAndInterruptedPublication(_ deleting: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup(), database = try await f.open()
        let gate = Pause()
        let published = Mutex(false)
        var converter = Converter(database: database, root: f.root, publicRoot: nil, validate: { _ in }, check: {
            if published.withLock({ $0 }) { await gate.suspend() }
            try Task.checkCancellation()
        }, scratchRoot: f.root)
        converter.fault = { if $0 == .published { published.withLock { $0 = true } } }
        let worker = converter
        let task = Task { try await worker.convert(book, info: f.info, packing: true) }
        for _ in 0..<300 where !(await gate.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.waiting)
        await #expect(throws: DownloadConversionIssue.busy) { try await f.converter().convert(book, info: f.info, packing: true) }
        if deleting {
            try await database.removeDownload(jobID: f.id, scope: book.job.scope, expectedGeneration: book.job.generation)
        } else { task.cancel() }
        published.withLock { $0 = false }
        await gate.release()
        if deleting {
            await #expect(throws: DownloadConversionIssue.changed) { try await task.value }
            #expect(try await database.download(jobID: f.id, account: f.owner) == nil)
            await #expect(throws: AppError.notFound) { _ = try await database.mediaState(f.id, owner: f.owner) }
            #expect(try Data(contentsOf: f.directory.appendingPathComponent("0.img")) == CBZTests.images[0])
        } else {
            await #expect(throws: CancellationError.self) { try await task.value }
            try await f.verify(book, packed: false, finished: false)
            try await f.converter().convert(book, info: f.info, packing: true)
            try await f.verify(book, packed: true)
        }
    }


    @Test(arguments: [false, true])
    func resumeUnpackingAfterFirstPageAndMetadataChange(_ replace: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        try await f.converter().convert(book, info: f.info, packing: true)
        let original = try Data(contentsOf: f.archive)
        var first = try await f.converter()
        first.fault = { if $0 == .publishing { throw CancellationError() } }
        let interrupted = first
        await #expect(throws: CancellationError.self) {
            try await interrupted.convert(book, info: f.info, packing: false)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
        let stage = try #require(names.first { $0.hasPrefix(".conversion-") })
        let pending = f.directory.appendingPathComponent(stage).appendingPathComponent("1.img")
        let published = f.directory.appendingPathComponent("0.img")
        let prior = try MediaFileIdentity(pending)
        try await Task.sleep(for: .milliseconds(10))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: published.path)
        let changed = try MediaFileIdentity(pending)
        try #require(prior != changed && prior.sameFile(changed))
        if replace {
            try CBZTests.images[1].write(to: pending, options: .atomic)
            await #expect(throws: DownloadConversionIssue.changed) {
                try await f.converter().convert(book, info: f.info, packing: false)
            }
            #expect(try Data(contentsOf: pending) == CBZTests.images[1])
            #expect(try Data(contentsOf: f.archive) == original)
            try await f.verify(book, packed: true, finished: false)
        } else {
            try await f.converter().convert(book, info: f.info, packing: false)
            try await f.verify(book, packed: false)
        }
    }

    @Test func rejectOccupiedOrLinkedDestination() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        try FileManager.default.createSymbolicLink(at: f.archive, withDestinationURL: f.directory.appendingPathComponent("1.img"))
        await #expect(throws: DownloadConversionIssue.changed) { try await f.converter().convert(book, info: f.info, packing: true) }
        #expect(try Data(contentsOf: f.archive) == CBZTests.images[1])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.archive.path).hasSuffix("/1.img"))
    }

    @Test func lowSpaceAndReaderPin() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        var worker = try await f.converter()
        worker.available = { _ in 0 }
        let full = worker
        await #expect(throws: DownloadConversionIssue.space) { try await full.convert(book, info: f.info, packing: true) }
        try await f.verify(book, packed: false)
        try await DownloadMediaReader.withReader(f.id) {
            await #expect(throws: DownloadConversionIssue.busy) { try await f.converter().convert(book, info: f.info, packing: true) }
            try await f.verify(book, packed: true, finished: false)
            #expect(try Data(contentsOf: f.directory.appendingPathComponent("0.img")) == CBZTests.images[0])
        }
        try await f.converter().convert(book, info: f.info, packing: true)
        try await f.verify(book, packed: true)
    }

    @Test func corruptPublishedFileRollsBackToIntactSource() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup()
        var worker = try await f.converter()
        worker.fault = { if $0 == .switched { try Data([7]).write(to: f.archive, options: .atomic) } }
        let changed = worker
        await #expect(throws: (any Error).self) { try await changed.convert(book, info: f.info, packing: true) }
        try await f.verify(book, packed: false, finished: false)
        #expect(try Data(contentsOf: f.archive) == Data([7]))
        try FileManager.default.removeItem(at: f.archive)
        try await f.converter().convert(book, info: f.info, packing: true)
        try await f.verify(book, packed: true)
    }

    @Test func replacedSourceIsNeverRemoved() async throws {
        let f = Fixture()
        defer { f.remove() }
        let book = try await f.setup(), first = f.directory.appendingPathComponent("0.img")
        var worker = try await f.converter()
        worker.fault = { if $0 == .readBack { try Data([7]).write(to: first, options: .atomic) } }
        let changed = worker
        await #expect(throws: DownloadConversionIssue.changed) { try await changed.convert(book, info: f.info, packing: true) }
        try await f.verify(book, packed: true, finished: false)
        #expect(try Data(contentsOf: first) == Data([7]))
    }
}
