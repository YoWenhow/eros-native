import Foundation
import Testing
import ErosCore
@testable import ErosPersistence

struct ReadingIntervalTests {
    @Test func upgradeReopenRollbackAndSeparateHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("db.sqlite")
        let migrations = Schema.migrations + [SQLitePageSlots.migration(downloadRoot: folder, isReadableImage: { _ in true })]
        let owner = AccountID(UUID()), gallery = try GalleryID(12)
        let scope = StorageScope(accountID: owner, site: .eh)
        let database = try SQLiteDatabase(url: file, migrations: migrations)
        let summary = try GallerySummary(reference: .init(key: .init(site: .eh, galleryID: gallery),
            token: SensitiveText("fixture")), title: "Sample", pageCount: NonnegativeCount(12))
        try await database.saveGallery(summary, scope: scope)
        try await database.saveProgress(.init(scope: scope, galleryID: gallery, index: PageIndex(1),
            fraction: UnitFraction(0), readingMode: .vertical, updatedAt: Date()))
        try await database.runInsightsTestSQL("DROP TABLE reading_intervals")
        await database.close()
        let reopened = try SQLiteDatabase(url: file, migrations: migrations)
        #expect(await reopened.pageSlotsEnabled)
        #expect(try await reopened.accountProgressList(account: owner).count == 1)
        #expect(try await reopened.readingIntervals(owner: owner).isEmpty)
        let value = try ReadingInterval(owner: owner, gallery: gallery, end: Date(timeIntervalSince1970: 100),
            seconds: 3.45, pages: 2, total: 12, artists: [" A  b ", "a b"])
        try await reopened.runInsightsTestSQL("CREATE TRIGGER fail_read AFTER INSERT ON reading_intervals BEGIN SELECT RAISE(ABORT,'test'); END")
        await #expect(throws: PersistenceError.self) { try await reopened.appendReadingInterval(value) }
        #expect(try await reopened.readingIntervals(owner: owner).isEmpty)
        try await reopened.runInsightsTestSQL("DROP TRIGGER fail_read")
        try await reopened.appendReadingInterval(value)
        try await reopened.appendReadingInterval(value)
        try await reopened.removeAccountProgress(galleryID: gallery, account: owner)
        #expect(try await reopened.readingIntervals(owner: owner) == [value])
        try await reopened.clearAccountProgress(account: owner)
        await reopened.close()
        let again = try SQLiteDatabase(url: file, migrations: migrations)
        #expect(try await again.readingIntervals(owner: owner) == [value])
        #expect(try await again.readingIntervals(owner: AccountID(UUID())).isEmpty)
        #expect(try await again.accountProgressList(account: owner).isEmpty)
        await again.close()
    }
}

private extension SQLiteDatabase {
    func runInsightsTestSQL(_ sql: String) throws { try connection.execute(sql) }
}
