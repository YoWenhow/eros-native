import Foundation
import XCTest
import ErosCore
import ErosServices

@MainActor private final class ThumbnailImageReadGate {
    private var reader: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func holdRead() async {
        await withCheckedContinuation { continuation in
            reader = continuation
            waiter?.resume()
            waiter = nil
        }
    }

    func waitForRead() async {
        if reader == nil { await withCheckedContinuation { waiter = $0 } }
    }

    func finishRead() {
        reader?.resume()
        reader = nil
    }
}

@MainActor final class ThumbnailImageBlockJobsTests: XCTestCase {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)

    private func page() throws -> ReaderPageKey {
        ReaderPageKey(gallery: GalleryKey(site: .eh, galleryID: try GalleryID(42)), index: try PageIndex(2))
    }

    func testSubmitReturnsWhileReadIsPendingAndCoalescesSamePage() async throws {
        let jobs = ThumbnailImageBlockJobs()
        jobs.use(scope)
        let page = try page()
        let gate = ThumbnailImageReadGate()
        var results: [ThumbnailImageBlockJobs.Outcome] = []

        let first = try XCTUnwrap(jobs.submit(page, scope: scope) {
            await gate.holdRead()
        } completion: { results.append($0) })

        await gate.waitForRead()
        XCTAssertTrue(results.isEmpty)
        XCTAssertNil(jobs.submit(page, scope: scope) { XCTFail("Duplicate started") } completion: { results.append($0) })

        gate.finishRead()
        await first.value
        XCTAssertEqual(results, [.added])

        let failed = try XCTUnwrap(jobs.submit(page, scope: scope) {
            throw AppError.transport(code: -1009)
        } completion: { results.append($0) })
        await failed.value
        let retry = try XCTUnwrap(jobs.submit(page, scope: scope) {} completion: { results.append($0) })
        await retry.value
        XCTAssertEqual(results, [.added, .failed, .added])
    }

    func testReadCancelledWhileScopeRemainsActiveReportsFailure() async throws {
        let jobs = ThumbnailImageBlockJobs()
        jobs.use(scope)
        let page = try page()
        var outcome: ThumbnailImageBlockJobs.Outcome?

        let job = try XCTUnwrap(jobs.submit(page, scope: scope) {
            throw CancellationError()
        } completion: { outcome = $0 })

        await job.value
        XCTAssertEqual(outcome, .failed)
    }

    func testRevokedReadDoesNotPublishOrRetireReplacementJob() async throws {
        let jobs = ThumbnailImageBlockJobs()
        jobs.use(scope)
        let page = try page()
        let previousRead = ThumbnailImageReadGate()
        let replacementRead = ThumbnailImageReadGate()
        var results: [ThumbnailImageBlockJobs.Outcome] = []

        let previous = try XCTUnwrap(jobs.submit(page, scope: scope) {
            await previousRead.holdRead()
        } completion: { results.append($0) })
        await previousRead.waitForRead()

        jobs.use(nil)
        XCTAssertTrue(previous.isCancelled)
        XCTAssertNil(jobs.submit(page, scope: scope) {} completion: { results.append($0) })

        let newScope = try scope.advanced()
        jobs.use(newScope)
        let replacement = try XCTUnwrap(jobs.submit(page, scope: newScope) {
            await replacementRead.holdRead()
        } completion: { results.append($0) })
        await replacementRead.waitForRead()

        previousRead.finishRead()
        await previous.value
        XCTAssertTrue(results.isEmpty)
        XCTAssertNil(jobs.submit(page, scope: newScope) { XCTFail("Replacement was retired") } completion: { results.append($0) })

        replacementRead.finishRead()
        await replacement.value
        XCTAssertEqual(results, [.added])
    }
}
