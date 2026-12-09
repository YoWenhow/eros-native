import Foundation
import XCTest
import Testing
import ErosCore
import ErosServices

final class ImageBlockServiceTests: XCTestCase, @unchecked Sendable {
    func testFileStreamMatchesBytesEmptyFailsAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = ImageBlockService(url: root.appendingPathComponent("rules.sqlite"))
        let data = Data(repeating: 27, count: 200003)
        let file = root.appendingPathComponent("page")
        try data.write(to: file)
        let streamed = try await service.digest(file: file)
        let memory = try await service.digest(data)
        XCTAssertEqual(streamed, memory)
        do { _ = try await service.digest(Data()); XCTFail("Empty data accepted") } catch {}
        try Data().write(to: file)
        do { _ = try await service.digest(file: file); XCTFail("Empty file accepted") } catch {}
        let work = Task { try await service.digest(Data(repeating: 7, count: 8 * 1024 * 1024)) }
        work.cancel()
        do { _ = try await work.value; XCTFail("Cancellation ignored") } catch is CancellationError {} catch { XCTFail("\(error)") }
    }
    func testSameBytesDifferentEncodingOwnerAndRuleRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ImageBlockService(url: root.appendingPathComponent("rules.sqlite"))
        let owner = AccountID(UUID()), other = AccountID(UUID())
        let original = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4AWP4z8DwHwAFAAH/e+m+7wAAAABJRU5ErkJggg==")!
        let digest = try await service.digest(original)
        let otherEncoding = try await service.digest(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP4z8DwHwAFAAH/VscvDQAAAABJRU5ErkJggg==")!)
        XCTAssertNotEqual(digest, otherEncoding)
        let entry = try await service.add(digest: digest, owner: owner, note: "local")
        let duplicate = try await service.add(digest: digest, owner: owner)
        XCTAssertEqual(duplicate.id, entry.id)
        let reopened = ImageBlockService(url: root.appendingPathComponent("rules.sqlite"))
        let match = try await reopened.match(digest: digest, owner: owner)
        XCTAssertEqual(match, entry)
        let noOwnerMatch = try await reopened.match(digest: digest, owner: other)
        XCTAssertNil(noOwnerMatch)
        let differentEncoding = try await reopened.match(digest: otherEncoding, owner: owner)
        XCTAssertNil(differentEncoding)
        do { try await service.remove(entry, owner: other); XCTFail("Cross-owner delete") } catch {}
        try await service.remove(entry, owner: owner)
        let removed = try await reopened.match(digest: digest, owner: owner)
        XCTAssertNil(removed)
    }

    func testPreviewSurvivesReopenAndCannotAttachToForeignOrReplacedRule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("rules.sqlite")
        let service = ImageBlockService(url: url)
        let owner = AccountID(UUID()), other = AccountID(UUID())
        let digest = try await service.digest(Data("synthetic matching source".utf8))
        let rule = try await service.add(digest: digest, owner: owner, note: "legacy rule")
        let otherRule = try await service.add(digest: digest, owner: other)
        let missing = try await service.preview(rule, owner: owner)
        XCTAssertNil(missing)
        do {
            _ = try await service.savePreview(Data(repeating: 0, count: ImageBlockService.maximumPreviewBytes + 1), for: rule, owner: owner)
            XCTFail("Oversized preview accepted")
        } catch AppError.unsupportedContent {}
        let preview = Data("synthetic encoded preview".utf8)
        do {
            _ = try await service.savePreview(preview, for: rule, owner: other)
            XCTFail("Cross-owner preview accepted")
        } catch AppError.scopeMismatch {}
        let saved = try await service.savePreview(preview, for: rule, owner: owner)
        XCTAssertTrue(saved)
        let ownerDirectory = root.appendingPathComponent("LocalPreviews-v1").appendingPathComponent(owner.value.uuidString)
        let orphan = ownerDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try preview.write(to: orphan)
        let reopened = ImageBlockService(url: url)
        let entries = try await reopened.entries(owner: owner)
        XCTAssertEqual(entries, [rule])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let restored = try await reopened.preview(rule, owner: owner)
        XCTAssertEqual(restored, preview)
        let foreignPreview = try await reopened.preview(otherRule, owner: other)
        XCTAssertNil(foreignPreview)
        do {
            _ = try await reopened.preview(rule, owner: other)
            XCTFail("Foreign preview exposed")
        } catch AppError.scopeMismatch {}
        let overwrite = try await service.savePreview(Data("other".utf8), for: rule, owner: owner)
        XCTAssertFalse(overwrite)

        try await reopened.remove(rule, owner: owner)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ownerDirectory.path), [])
        let replacement = try await service.add(digest: digest, owner: owner)
        XCTAssertNotEqual(replacement.id, rule.id)
        let stale = try await service.savePreview(preview, for: rule, owner: owner)
        XCTAssertFalse(stale)
        let replacedPreview = try await reopened.preview(replacement, owner: owner)
        XCTAssertNil(replacedPreview)
    }

}

struct ReaderThumbnailBlockStateTests {
    @Test func deletingOneRuleUpdatesAllItsPagesAndKeepsOtherRulesAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("rules.sqlite")
        let service = ImageBlockService(url: url)
        let owner = AccountID(UUID()), foreign = AccountID(UUID())
        let repeated = try await service.digest(Data("same image".utf8))
        let unrelated = try await service.digest(Data("other image".utf8))
        let rule = try await service.add(digest: repeated, owner: owner)
        _ = try await service.add(digest: unrelated, owner: owner)
        _ = try await service.add(digest: repeated, owner: foreign)
        var state = ReaderThumbnailBlockState()
        state.record(page: 0, fingerprint: .init(digest: repeated), blocked: true)
        state.record(page: 4, fingerprint: .init(digest: unrelated), blocked: true)
        state.record(page: 9, fingerprint: .init(digest: repeated), blocked: true)
        #expect(state.blockedPages == [0, 4, 9])
        try await service.remove(rule, owner: owner)
        let reopened = ImageBlockService(url: url)
        state.reconcile(matcher: try await reopened.matcher(owner: owner))
        #expect(state.blockedPages == [4])
        #expect(try await reopened.match(digest: repeated, owner: foreign) != nil)
        // The same file may be blocked again later; a replaced page has its own fingerprint.
        state.record(page: 9, fingerprint: .init(digest: unrelated), blocked: true)
        let repeatedAgain = try await reopened.add(digest: repeated, owner: owner)
        state.reconcile(matcher: try await reopened.matcher(owner: owner))
        #expect(state.blockedPages == [0, 4, 9])
        state.reconcile(matcher: ImageBlockMatcher([repeatedAgain]))
        #expect(state.blockedPages == [0])
    }
}

struct PerceptualImageBlockServiceTests {
    @Test func perceptualRuleMatchesAReencodedPageAndOnlyItsOwnersThumbnails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("rules.sqlite")
        let service = ImageBlockService(url: url)
        let owner = AccountID(UUID())
        let other = AccountID(UUID())
        let base = ImagePerceptualHash(bits: 0x425935F002015050)
        let near = ImagePerceptualHash(bits: base.bits ^ 0x001FF800)
        let outside = ImagePerceptualHash(bits: base.bits ^ 0x003FF800)
        let digest = String(repeating: "a", count: 64)
        let recompressed = String(repeating: "b", count: 64)
        let rule = try await service.add(digest: digest, owner: owner, perceptualHash: base)
        let duplicate = try await service.add(digest: recompressed, owner: owner, perceptualHash: base)
        #expect(duplicate.id == rule.id)

        let reopened = ImageBlockService(url: url)
        let ownerRules = try await reopened.matcher(owner: owner)
        let otherRules = try await reopened.matcher(owner: other)
        #expect(ownerRules.entries.map(\.id) == [rule.id])
        #expect(ownerRules.match(.init(digest: recompressed, perceptualHash: near))?.id == rule.id)
        #expect(ownerRules.match(.init(perceptualHash: near))?.id == rule.id)
        #expect(ownerRules.match(.init(perceptualHash: outside)) == nil)
        #expect(otherRules.match(.init(perceptualHash: near)) == nil)

        var state = ReaderThumbnailBlockState()
        state.record(page: 2, fingerprint: .init(perceptualHash: near), blocked: true)
        state.reconcile(matcher: ownerRules)
        #expect(state.blockedPages == [2])
        try await reopened.remove(rule, owner: owner)
        state.reconcile(matcher: try await reopened.matcher(owner: owner))
        #expect(state.blockedPages.isEmpty)
    }

    @Test func enrichingALegacyRulePreservesItsIdentityAndNote() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ImageBlockService(url: root.appendingPathComponent("rules.sqlite"))
        let owner = AccountID(UUID())
        let digest = String(repeating: "e", count: 64)
        let original = try await service.add(digest: digest, owner: owner, note: "legacy rule")
        let before = try await service.matcher(owner: owner)
        #expect(before.match(.init(digest: digest))?.id == original.id)
        #expect(before.hasPerceptualRules == false)

        let hash = ImagePerceptualHash(bits: 0x12101148F12358)
        let updated = try await service.add(digest: digest, owner: owner, perceptualHash: hash, note: "new input")
        #expect(updated.id == original.id)
        #expect(updated.note == original.note)
        #expect(updated.createdAt == original.createdAt)
        let after = try await service.matcher(owner: owner)
        #expect(after.match(.init(perceptualHash: hash))?.id == original.id)
    }
}
