import Foundation
import Testing
import ErosCore
import ErosNetworking
import ErosOfflineDemo
import ErosServices
@testable import ErosPersistence

#if DEBUG
private extension SQLiteDatabase {
    func takeArchiveMetrics() -> [Int] {
        let result = [connection.diagnosticStatementCount, diagnosticPageDecodeAttempts]
        connection.diagnosticStatementCount = 0
        diagnosticPageDecodeAttempts = 0
        return result
    }
}

struct ArchiveDownloadQueryTests {
    private struct Harness {
        let root: URL
        let db: SQLiteDatabase
        let store: ArchiveOperationStore
        let owner = AccountID(UUID())
        let scope: SessionScope
        let archive: ArchiveOperationService
        let coordinator: DownloadCoordinator

        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            db = try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
            store = try ArchiveOperationStore(url: root.appendingPathComponent("operations.sqlite"))
            scope = SessionScope(storage: StorageScope(accountID: owner, site: .eh), generation: 1)
            let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let transport = FixtureTransport()
            let client = HTTPClient(transport: transport, policy: NetworkPolicy())
            archive = ArchiveOperationService(store: store, quoteReader: ArchiveQuoteService(client: client, sessions: sessions),
                client: client, sessions: sessions, database: db)
            coordinator = DownloadCoordinator(database: db, repository: FixtureGalleryRepository(transport: transport, sessions: sessions),
                sessions: sessions, root: root.appendingPathComponent("downloads"), validate: { _ in },
                load: { _, _ in throw AppError.invalidInput }, archiveOperations: archive)
        }

        @discardableResult
        func add(_ gid: Int64, pages: Int, kind: DownloadSourceKind = .pages, state: DownloadJobState = .queued,
                 site: Site = .eh, owner other: AccountID? = nil,
                 variant: DownloadVariant = .display) async throws -> DownloadJob {
            let scope = StorageScope(accountID: other ?? owner, site: site), id = UUID()
            let ref = try GalleryReference(key: GalleryKey(site: site, galleryID: GalleryID(gid)), token: SensitiveText("fixture"))
            let job = try DownloadJob(id: id, scope: scope, reference: ref, state: state, totalPages: NonnegativeCount(pages),
                completedPages: NonnegativeCount(state == .completed ? pages : 0), generation: 1, sourceKind: kind, variant: variant)
            let rows = try (0..<pages).map { n in
                if state == .completed {
                    return try DownloadPage(jobID: id, index: PageIndex(n), state: .completed,
                        relativePath: RelativePath("\(id.uuidString)/\(n).img"), size: NonnegativeCount(1))
                }
                return try DownloadPage(jobID: id, index: PageIndex(n), state: .pending)
            }
            try await db.saveDownload(DownloadSnapshot(job: job, pages: rows))
            return job
        }

        func close() async throws {
            await db.close()
            try await store.checkpointAndClose()
        }
    }

    @Test func emptyArchiveRecoveryDoesNotDecodeOrdinaryPagesOnEitherSite() async throws {
        for (jobs, pages) in [(0, 0), (4, 3), (4, 50), (8, 3)] {
            let h = try await Harness()
            defer { try? FileManager.default.removeItem(at: h.root) }
            for n in 0..<jobs { try await h.add(Int64(n + 1), pages: pages, site: n.isMultiple(of: 2) ? .eh : .ex) }
            try await h.add(99, pages: 7, owner: AccountID(UUID()))
            _ = await h.db.takeArchiveMetrics()
            try await h.archive.reconcileDownloads(scope: h.scope)
            let counts = await h.db.takeArchiveMetrics()
            print("A08_FOREGROUND jobs=\(jobs) pagesPerJob=\(pages) foreignPages=7 statements=\(counts[0]) pageDecodes=\(counts[1])")
            #expect(counts == [1, 0])
            try await h.close()
        }
    }

    @Test func recoveryPausesOnlyThisOwnersActiveArchivesAcrossSites() async throws {
        let h = try await Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let queued = try await h.add(1, pages: 2, kind: .archive)
        let running = try await h.add(2, pages: 3, kind: .archive, state: .downloading, site: .ex)
        let paused = try await h.add(3, pages: 4, kind: .archive, state: .paused)
        let complete = try await h.add(4, pages: 1, kind: .archive, state: .completed)
        let ordinary = try await h.add(5, pages: 60, site: .ex)
        let foreign = try await h.add(1, pages: 11, kind: .archive, owner: AccountID(UUID()))
        _ = await h.db.takeArchiveMetrics()
        let recovery = try await h.db.recoverableArchiveDownloads(account: h.owner)
        #expect(recovery.map(\.job.id) == [queued.id, running.id])
        #expect(await h.db.takeArchiveMetrics() == [5, 5])
        #expect(try await h.db.archiveDownload(key: running.contentKey)?.job.id == running.id)
        #expect(await h.db.takeArchiveMetrics() == [3, 3])
        try await h.archive.reconcileDownloads(scope: h.scope)
        for job in [queued, running] {
            let updated = try #require(try await h.db.storedDownloadJob(jobID: job.id, account: h.owner))
            #expect(updated.state == .paused && updated.generation == job.generation + 1)
        }
        for job in [paused, complete, ordinary, foreign] {
            #expect(try await h.db.storedDownloadJob(jobID: job.id, account: job.scope.accountID) == job)
        }
        try await h.close()
    }

    @Test func detailArchiveStatusKeepsVariantsAndPageJobsSeparateAcrossReopenAndRemoval() async throws {
        let h = try await Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let gid = try GalleryID(1)
        let other = AccountID(UUID())
        try await h.add(1, pages: 50, state: .downloading)
        try await h.add(1, pages: 10, kind: .archive, state: .paused, owner: other, variant: .original)
        try await h.add(2, pages: 100, kind: .archive, state: .downloading, variant: .original)
        #expect(try await h.db.galleryDetailDownloadStates(galleryID: gid, account: h.owner).archives.indicator == .idle)

        let verified = try await h.add(1, pages: 20, kind: .archive, state: .completed, site: .ex)
        let active = try await h.add(1, pages: 20, kind: .archive, state: .queued, variant: .original)

        _ = await h.db.takeArchiveMetrics()
        let mixed = try await h.db.galleryDetailDownloadStates(galleryID: gid, account: h.owner)
        #expect(mixed.pages == .downloading)
        #expect(mixed.archives.display == .completed && mixed.archives.original == .queued)
        #expect(mixed.archives.indicator == .active && mixed.archives.completedCount == 1)
        #expect(await h.db.takeArchiveMetrics() == [2, 0])
        #expect(try await h.db.galleryDetailDownloadStates(galleryID: gid, account: other).archives.indicator == .needsAttention)

        try await h.db.removeDownload(jobID: active.id, scope: active.scope)
        try await h.close()
        let reopened = try await SQLiteDatabase.open(url: h.root.appendingPathComponent("library.sqlite"))
        let settled = try await reopened.galleryDetailDownloadStates(galleryID: gid, account: h.owner)
        #expect(settled.pages == .downloading && settled.archives.indicator == .completed)
        try await reopened.removeDownload(jobID: verified.id, scope: verified.scope)
        let removed = try await reopened.galleryDetailDownloadStates(galleryID: gid, account: h.owner)
        #expect(removed.pages == .downloading && removed.archives.indicator == .idle)
        #expect(try await reopened.galleryDetailDownloadStates(galleryID: gid, account: other).archives.original == .paused)
        await reopened.close()
    }

    @Test func controllingOneJobDoesNotMaterializeUnrelatedOrForeignPages() async throws {
        var baseline: [[Int]]?
        for unrelatedPages in [3, 150] {
            let h = try await Harness()
            defer { try? FileManager.default.removeItem(at: h.root) }
            let target = try await h.add(1, pages: 1, site: .ex)
            try await h.add(2, pages: unrelatedPages)
            try await h.add(3, pages: unrelatedPages, kind: .archive)
            try await h.add(4, pages: unrelatedPages, owner: AccountID(UUID()))
            _ = await h.db.takeArchiveMetrics()
            try await h.coordinator.pause(id: target.id, scope: h.scope)
            let pause = await h.db.takeArchiveMetrics()
            try await h.coordinator.resume(id: target.id, scope: h.scope)
            let resume = await h.db.takeArchiveMetrics()
            print("A08_CONTROL unrelatedPagesPerJob=\(unrelatedPages) pauseSQL=\(pause[0]) pausePageDecodes=\(pause[1]) resumeSQL=\(resume[0]) resumePageDecodes=\(resume[1])")
            if let baseline { #expect([pause, resume] == baseline) } else { baseline = [pause, resume] }
            #expect(try await h.db.storedDownloadJob(jobID: target.id, account: h.owner)?.state == .queued)
            try await h.close()
        }
    }
}
#endif
