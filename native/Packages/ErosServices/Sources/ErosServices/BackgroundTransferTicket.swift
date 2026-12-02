import Foundation
import ErosCore

/// Stable task identity, deliberately excludes signed URLs and credentials.
public struct BackgroundTransferTicket: Codable, Hashable, Sendable {
    public let jobID: UUID
    public let generation: UInt64
    public let index: PageIndex
    public let storage: StorageScope
    public init(jobID: UUID, generation: UInt64, index: PageIndex, storage: StorageScope) {
        self.jobID = jobID; self.generation = generation; self.index = index; self.storage = storage
    }
    public var key: String { "\(jobID.uuidString)-\(generation)-\(index.value)" }
    public func isCurrent(in snapshot: DownloadSnapshot) -> Bool {
        snapshot.job.id == jobID && snapshot.job.generation == generation && snapshot.job.scope == storage &&
        index.value < snapshot.job.totalPages.value && ![.cancelled, .paused].contains(snapshot.job.state)
    }
}

/// Tracks only page loads which can still submit an OS transfer. BackgroundDownloads
/// serializes these mutations with record and continuation registration under its inbox lock.
public struct BackgroundTransferAdmissions: Sendable {
    public struct Attempt: Sendable {
        public let ticket: BackgroundTransferTicket
        fileprivate let id: UUID
    }

    private var attempts: [BackgroundTransferTicket: UUID] = [:]
    var count: Int { attempts.count }

    public init() {}

    public mutating func begin(_ ticket: BackgroundTransferTicket) throws -> Attempt {
        guard attempts[ticket] == nil else { throw AppError.invalidInput }
        let attempt = Attempt(ticket: ticket, id: UUID())
        attempts[ticket] = attempt.id
        return attempt
    }

    public func contains(_ attempt: Attempt) -> Bool {
        attempts[attempt.ticket] == attempt.id
    }

    @discardableResult public mutating func end(_ attempt: Attempt) -> Bool {
        guard contains(attempt) else { return false }
        attempts.removeValue(forKey: attempt.ticket)
        return true
    }

    public mutating func retire(_ ticket: BackgroundTransferTicket) {
        attempts.removeValue(forKey: ticket)
    }
}
