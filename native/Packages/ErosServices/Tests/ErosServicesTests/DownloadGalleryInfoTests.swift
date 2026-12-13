import ErosCore
import ErosPersistence
import Foundation
import Testing
@testable import ErosServices

@Suite struct DownloadGalleryInfoTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)

        func summary() throws -> GallerySummary {
            try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(7)),
                token: SensitiveText("private-token-fixture")), title: "資料 & <sample>", uploader: "Uploader",
                pageCount: NonnegativeCount(1), sourceTitles: GallerySourceTitles(gn: "English", gj: "日本語"))
        }

        func enqueue(_ db: SQLiteDatabase, summary: GallerySummary, info: DownloadGalleryInfo? = nil) async throws -> DownloadJob {
            let job = try DownloadJob(id: UUID(), scope: scope.storage, reference: summary.reference, state: .queued,
                totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(0), generation: 1)
            let page = try DownloadPage(jobID: job.id, index: PageIndex(0), state: .pending)
            let metadata = try DownloadLibraryMetadata.from(detail: GalleryDetail(summary: summary, tags: []),
                                                            fetchedAt: DownloadLibraryTimestamp(1))
            #expect(try await db.insertDownloadWithLibrary(summary: summary, snapshot: DownloadSnapshot(job: job, pages: [page]),
                                                           metadata: metadata, galleryInfo: info) == .inserted(job.id))
            return job
        }

        func makeDatabase() async throws -> SQLiteDatabase {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return try await SQLiteDatabase.open(url: root.appendingPathComponent("library.sqlite"))
        }

        func complete(_ job: DownloadJob, db: SQLiteDatabase) async throws -> DownloadSnapshot {
            let receiver = BackgroundReceiptReceiver(database: db, root: root, validate: MigrationFixture.validator)
            let ticket = BackgroundTransferTicket(jobID: job.id, generation: job.generation, index: try PageIndex(0), storage: job.scope)
            return try await receiver.accept(ticket: ticket, bytes: MigrationFixture.image)
        }

        func file(_ job: DownloadJob) -> URL {
            root.appendingPathComponent(job.id.uuidString).appendingPathComponent(DownloadGalleryInfo.fileName)
        }
    }

    @Test func retainedSnapshotPublishesOnReceiptWithOriginalTagOrderAndNoCredentialFields() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let summary = try fixture.summary()
        let groups: [TagGroup] = [
            .init(namespace: "language", tags: ["日本語", "translated"]),
            .init(namespace: "other", tags: []),
            .init(namespace: nil, tags: ["空白 label"])
        ]
        let saved = DownloadGalleryInfo(detail: GalleryDetail(summary: summary, tags: groups),
                                       sourceSite: .ex, capturedAt: DownloadLibraryTimestamp(10))
        let db = try await fixture.makeDatabase()
        let job = try await fixture.enqueue(db, summary: summary, info: saved)
        #expect(!FileManager.default.fileExists(atPath: fixture.file(job).path))
        await db.close()
        let reopened = try await fixture.makeDatabase()
        let completed = try await fixture.complete(job, db: reopened)
        let data = try Data(contentsOf: fixture.file(job))
        #expect(String(decoding: data, as: UTF8.self).contains("日本語"))
        #expect(!String(decoding: data, as: UTF8.self).contains("private-token-fixture"))
        let store = DownloadGalleryInfoStore(database: reopened, root: fixture.root, publicRoot: nil)
        let info = try await store.read(jobID: job.id, account: job.scope.accountID, gid: summary.reference.key.galleryID)
        #expect(info == saved)
        #expect(try await store.read(jobID: job.id, account: AccountID(UUID()), gid: summary.reference.key.galleryID) == nil)
        #expect(completed.job.state == .completed && completed.job.generation == job.generation)
        await reopened.close()
    }

    @Test func occupiedFileRetriesLocallyAndOlderResponsesOrDeletedJobsCannotReplaceIt() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let db = try await fixture.makeDatabase(), summary = try fixture.summary()
        let newer = DownloadGalleryInfo(detail: GalleryDetail(summary: summary), sourceSite: .eh,
                                        capturedAt: DownloadLibraryTimestamp(20))
        let older = DownloadGalleryInfo(detail: GalleryDetail(summary: summary, tags: [.init(namespace: "artist", tags: ["old"])]),
                                        sourceSite: .eh, capturedAt: DownloadLibraryTimestamp(10))
        let job = try await fixture.enqueue(db, summary: summary, info: newer)
        try FileManager.default.createDirectory(at: fixture.file(job), withIntermediateDirectories: true)
        let finished = try await fixture.complete(job, db: db)
        #expect(finished.job.state == .completed)
        #expect(try await db.pendingDownloadGalleryInfo(account: job.scope.accountID).map(\.id) == [job.id])
        try await db.stageDownloadGalleryInfo(older, expected: job)
        try FileManager.default.removeItem(at: fixture.file(job))
        let store = DownloadGalleryInfoStore(database: db, root: fixture.root, publicRoot: nil)
        try await store.publish(finished.job)
        #expect(try await store.read(jobID: job.id, account: job.scope.accountID, gid: summary.reference.key.galleryID) == newer)
        try await db.removeDownload(jobID: job.id, scope: job.scope)
        try FileManager.default.removeItem(at: fixture.file(job).deletingLastPathComponent())
        await #expect(throws: AppError.staleSession) { try await store.publish(finished.job) }
        #expect(!FileManager.default.fileExists(atPath: fixture.file(job).deletingLastPathComponent().path))
        await db.close()
    }

    @Test func existingTitlesAndSortTagsStillAllowExplicitRepairOfMissingOrForeignFile() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let db = try await fixture.makeDatabase(), summary = try fixture.summary()
        let job = try await fixture.enqueue(db, summary: summary)
        _ = try await fixture.complete(job, db: db)
        let original = try #require(await db.downloadLibraryItem(jobID: job.id, account: job.scope.accountID))
        #expect(!original.hasUnknownInformation)
        let sessions = MutableSessionProvider(SessionState(scope: fixture.scope, authentication: .authenticated))
        let repo = GalleryInfoFixtureRepository()
        let service = DownloadMetadataRefreshService(database: db, repository: repo, sessions: sessions, downloadsRoot: fixture.root)
        for attempt in 1...2 {
            let plan = try await service.prepare(jobIDs: [job.id], scope: fixture.scope)
            #expect(plan.jobIDs == [job.id])
            #expect(try await service.run(plan).succeeded == 1)
            #expect(await repo.calls == attempt)
            if attempt == 1 { try Data("{}".utf8).write(to: fixture.file(job)) }
        }
        let stored = try #require(await db.downloadLibraryItem(jobID: job.id, account: job.scope.accountID))
        #expect(stored.metadata == original.metadata && stored.addedAt == original.addedAt)
        #expect(try await db.storedDownloadJob(jobID: job.id, account: job.scope.accountID)?.generation == job.generation)
        await db.close()
    }
}

private actor GalleryInfoFixtureRepository: GalleryRepository {
    private(set) var calls = 0
    func detail(request: GalleryRequest) throws -> GalleryDetail {
        calls += 1
        let summary = try GallerySummary(reference: request.reference, title: "Recovered", pageCount: NonnegativeCount(1))
        return GalleryDetail(summary: summary, tags: [.init(namespace: "artist", tags: ["合成"])])
    }
    func list(request: GalleryListRequest) throws -> PagedResult<GallerySummary> { throw AppError.notFound }
    func readerPages(request: ReaderPagesRequest) throws -> PagedResult<ReaderPage> { throw AppError.notFound }
    func thumbnails(request: ReaderPagesRequest) throws -> PagedResult<GalleryThumbnail> { throw AppError.notFound }
}
