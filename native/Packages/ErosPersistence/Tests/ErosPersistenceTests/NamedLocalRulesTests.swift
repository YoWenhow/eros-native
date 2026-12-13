import ErosCore
import ErosPersistence
import Foundation
import Testing

@Suite struct NamedLocalRulesTests {
    @Test func repeatAndReenableKeepTheOriginalIdentityAndSeparateCommentsFromGalleries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("rules.sqlite")
        let account = AccountID(UUID())
        let store = try LocalRuleStore(url: url)
        try await store.enableName("  Namé", kind: .uploader, account: account)
        let original = try #require(await store.rules(account: account).first)
        let disabled = try LocalDisplayRule(id: original.id, account: account, version: 2, createdAt: original.createdAt,
            enabled: false, kind: .uploader, value: original.value)
        try await store.save(disabled, expectedVersion: 1)
        try await store.enableName("NAME\u{301} ", kind: .uploader, account: account)
        try await store.enableName("namé", kind: .uploader, account: account)
        try await store.enableName("namé", kind: .commentAuthor, account: account)
        let reopened = try LocalRuleStore(url: url)
        let rules = try await reopened.rules(account: account)
        #expect(rules.count == 2)
        let uploader = try #require(rules.first { $0.kind == .uploader })
        #expect(uploader.id == original.id && uploader.version == 3 && uploader.enabled)
        #expect(try await reopened.rules(account: AccountID(UUID())).isEmpty)
        #expect(rules.contains { $0.kind == .commentAuthor && $0.value == uploader.value })
        await #expect(throws: AppError.invalidInput) { try await reopened.delete(disabled) }
        try await reopened.checkpointAndClose()
        try await store.checkpointAndClose()
    }
}
