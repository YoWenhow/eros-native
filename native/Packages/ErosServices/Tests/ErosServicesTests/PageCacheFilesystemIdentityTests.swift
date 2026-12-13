import ErosCore
@testable import ErosServices
import Foundation
import Testing

struct PageCacheFilesystemIdentityTests {
    @Test func coldLookupReusesFileIndexedFromAnAbsoluteURL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let relativeRoot = URL(fileURLWithPath: root.lastPathComponent, isDirectory: true,
                               relativeTo: root.deletingLastPathComponent())
        let account = AccountID(UUID())
        let key = try sampleKey(account: account)
        let value = "cached detail"
        let expectedBytes = Int64(try JSONEncoder().encode(value).count)

        let writer = PageCache(root: relativeRoot)
        let ticket = await writer.begin(key)
        await writer.save(value, ticket: ticket)
        try #require(try await writer.bytes(account: account) == expectedBytes)

        let reopened = PageCache(root: relativeRoot)
        try #require(try await reopened.bytes(account: account) == expectedBytes,
                     "The cold index must have found the saved file")
        #expect(await reopened.load(String.self, key) == value)
        #expect(try await reopened.bytes(account: account) == expectedBytes)
        try await reopened.clear(account: account)
        #expect(try await reopened.bytes(account: account) == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(key.partition).path) == false)
    }

    @Test func evictionRemovesExpiredFileFromTheColdIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountID(UUID())
        let key = try sampleKey(account: account)
        let savedAt = Date(timeIntervalSince1970: 1_000)
        let writer = PageCache(root: root, lifetime: 30, now: { savedAt })
        let ticket = await writer.begin(key)
        await writer.save("expired detail", ticket: ticket)
        let reopened = PageCache(root: root, lifetime: 30, now: { savedAt.addingTimeInterval(31) })
        try #require(try await reopened.bytes(account: account) > 0)

        try await reopened.configure(mebibytes: 64)
        #expect(try await reopened.bytes(account: account) == 0)
        let entry = root.appendingPathComponent(key.partition).appendingPathComponent(key.gallery)
            .appendingPathComponent(key.entry + ".json")
        #expect(FileManager.default.fileExists(atPath: entry.path) == false)
    }

    private func sampleKey(account: AccountID) throws -> PageCache.Key {
        let scope = SessionScope(storage: StorageScope(accountID: account, site: .eh), generation: 1)
        let reference = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(42)),
                                             token: SensitiveText("demotoken"))
        let state = SessionState(scope: scope, authentication: .guest, pageCacheAuthority: .persistent(UUID()))
        let requestURL = try #require(URL(string: "https://e-hentai.org/g/42/demotoken/"))
        return try #require(PageCache.Key(state: state, reference: reference, kind: "detail", requestURL: requestURL))
    }
}
