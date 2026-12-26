import Foundation
import ErosCore

/// The archive is app-written. Its seal is in the private database, never inferred from Files.
public struct DownloadArchiveSeal: Codable, Equatable, Sendable {
    public let count: Int
    public let bytes: Int
    public let digest: String
    public init(count: Int, bytes: Int, digest: String) throws {
        guard (1...100_000).contains(count), bytes > 0, digest.count == 64 else { throw AppError.invalidInput }
        self.count = count; self.bytes = bytes; self.digest = digest
    }
}

public struct DownloadMediaState: Codable, Equatable, Sendable {
    public let revision: UUID?
    public let archive: DownloadArchiveSeal?
    public let automatic: Bool
    public let journal: Data?
    public init(revision: UUID? = nil, archive: DownloadArchiveSeal? = nil, automatic: Bool = false, journal: Data? = nil) {
        self.revision = revision; self.archive = archive; self.automatic = automatic; self.journal = journal
    }
}

extension SQLiteDatabase {
    static let mediaTable = """
        CREATE TABLE IF NOT EXISTS download_media(
            jobID TEXT PRIMARY KEY REFERENCES download_jobs(id) ON DELETE CASCADE,
            revision TEXT NOT NULL, archive BLOB, automatic INTEGER NOT NULL, journal BLOB
        )
        """

    public func mediaState(_ id: UUID, owner: AccountID, includingJournal: Bool = true) throws -> DownloadMediaState {
        try Task.checkCancellation()
        let field = includingJournal ? "m.journal" : "NULL"
        guard let row = try connection.rows("""
            SELECT m.revision,m.archive,m.automatic,\(field) FROM download_jobs j
            LEFT JOIN download_media m ON j.id=m.jobID WHERE j.id=? AND j.account=?
            """, [.text(id.uuidString), .text(owner.value.uuidString)]).first else { throw AppError.notFound }
        if case .null = row[0] { return DownloadMediaState() }
        guard case .text(let value) = row[0], let revision = UUID(uuidString: value),
              case .integer(let automatic) = row[2] else { throw PersistenceError.corruptRecord }
        let seal: DownloadArchiveSeal?
        if case .null = row[1] { seal = nil }
        else { seal = try decode([row[1]], as: DownloadArchiveSeal.self) }
        let journal: Data?
        if case .blob(let payload) = row[3] { journal = payload }
        else if case .null = row[3] { journal = nil }
        else { throw PersistenceError.corruptRecord }
        return DownloadMediaState(revision: revision, archive: seal, automatic: automatic == 1, journal: journal)
    }

    public func switchMedia(_ snapshot: DownloadSnapshot, expected: DownloadMediaState,
                            to next: DownloadMediaState) throws {
        try Task.checkCancellation()
        let job = snapshot.job
        guard let revision = next.revision, revision != expected.revision, job.state == .completed,
              next.archive == nil || next.archive?.count == job.totalPages.value else { throw AppError.invalidInput }
        try connection.transaction {
            guard try download(jobID: job.id, scope: job.scope) == snapshot,
                  try mediaState(job.id, owner: job.scope.accountID) == expected else { throw AppError.staleSession }
            let seal: SQLValue = try next.archive.map { .blob(try JSONEncoder().encode($0)) } ?? .null
            try Task.checkCancellation()
            try connection.execute("""
                INSERT INTO download_media(jobID,revision,archive,automatic,journal) VALUES(?,?,?,?,?)
                ON CONFLICT(jobID) DO UPDATE SET revision=excluded.revision,archive=excluded.archive,
                    automatic=excluded.automatic,journal=excluded.journal
                """, [.text(job.id.uuidString), .text(revision.uuidString), seal, .integer(next.automatic ? 1 : 0),
                      next.journal.map(SQLValue.blob) ?? .null])
        }
        if expected.archive != next.archive { galleryDownloadChanged(job) }
    }
}

extension SQLiteDatabase {
    public func watchPacking(owner: AccountID) -> AsyncStream<Void> {
        let (updates, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard connection.acceptsWork else { wake.finish(); return updates }
        let id = UUID()
        packingObservers[id] = (owner, wake)
        wake.onTermination = { [weak self] _ in Task { await self?.stopPackingWatch(id) } }
        wake.yield()
        return updates
    }

    private func stopPackingWatch(_ id: UUID) { packingObservers[id] = nil }

    public func wakePacking(_ owner: AccountID) {
        for (account, wake) in packingObservers.values where account == owner { wake.yield() }
    }

    public func pendingPacking(owner: AccountID) throws -> [UUID] {
        try Task.checkCancellation()
        return try connection.rows("""
            SELECT m.jobID FROM download_media m JOIN download_jobs j ON j.id=m.jobID
            WHERE j.account=? AND j.state='completed' AND m.automatic=1 AND m.archive IS NULL AND m.journal IS NULL
            ORDER BY m.jobID
            """, [.text(owner.value.uuidString)]).map {
            guard case .text(let raw) = $0[0], let id = UUID(uuidString: raw) else { throw PersistenceError.corruptRecord }
            return id
        }
    }
}
