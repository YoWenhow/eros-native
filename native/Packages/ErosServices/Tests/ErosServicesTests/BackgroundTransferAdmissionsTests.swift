import Foundation
import Testing
import ErosCore
@testable import ErosServices

struct BackgroundTransferAdmissionsTests {
    let owner = StorageScope(accountID: AccountID(UUID()), site: .eh)
    let job = UUID()

    private func ticket(_ page: Int, generation: UInt64 = 1) throws -> BackgroundTransferTicket {
        BackgroundTransferTicket(jobID: job, generation: generation, index: try PageIndex(page), storage: owner)
    }

    @Test func acknowledgedPagesAndDuplicateSystemCallbacksRetainNoEntries() throws {
        var admissions = BackgroundTransferAdmissions()
        for index in 0..<10_000 {
            let page = try ticket(index)
            let attempt = try admissions.begin(page)
            admissions.retire(page)
            admissions.retire(page)
            #expect(admissions.contains(attempt) == false)
        }
        #expect(admissions.count == 0)
    }

    @Test func oldCancellationAndDelayedSubmissionCannotAffectTheRetry() throws {
        var admissions = BackgroundTransferAdmissions()
        let page = try ticket(0)
        let first = try admissions.begin(page)
        do {
            _ = try admissions.begin(page)
            Issue.record("A duplicate transfer was admitted")
        } catch let error as AppError {
            #expect(error == .invalidInput)
        }
        let firstEnded = admissions.end(first)
        #expect(firstEnded)
        let retry = try admissions.begin(page)
        #expect(admissions.contains(first) == false)
        let lateCancellation = admissions.end(first)
        #expect(lateCancellation == false)
        #expect(admissions.contains(retry))
        let retryEnded = admissions.end(retry)
        #expect(retryEnded)
        #expect(admissions.count == 0)
    }

    @Test func staleAcknowledgementDoesNotCancelANewerGeneration() throws {
        var admissions = BackgroundTransferAdmissions()
        let oldPage = try ticket(0)
        let newPage = try ticket(0, generation: 2)
        let old = try admissions.begin(oldPage)
        let current = try admissions.begin(newPage)
        admissions.retire(oldPage)
        #expect(admissions.contains(old) == false)
        #expect(admissions.contains(current))
        #expect(admissions.count == 1)
        let currentEnded = admissions.end(current)
        #expect(currentEnded)
    }
}
