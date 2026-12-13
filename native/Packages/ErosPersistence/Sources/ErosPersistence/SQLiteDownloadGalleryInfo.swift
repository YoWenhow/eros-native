import Foundation
import ErosCore

extension SQLiteDatabase {
    // An additive feature table. Download job, slot and library schemas keep
    // their existing layouts. Deleting the owning job also deletes the snapshot.
    static let downloadGalleryInfoTable = """
        CREATE TABLE IF NOT EXISTS download_gallery_info(
            jobID TEXT PRIMARY KEY REFERENCES download_jobs(id) ON DELETE CASCADE,
            capturedAt INTEGER NOT NULL, pending BLOB, publishedDigest TEXT
        )
        """

    func stageGalleryInfo(_ info: DownloadGalleryInfo, for job: DownloadJob) throws {
        try info.validate(gid: job.reference.key.galleryID)
        guard let capturedAt = info.capturedAt else { throw AppError.invalidInput }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let bytes = try encoder.encode(info)
        guard bytes.count <= DownloadGalleryInfo.maximumBytes else { throw AppError.unsupportedContent }
        try connection.execute("""
            INSERT INTO download_gallery_info(jobID,capturedAt,pending) VALUES(?,?,?)
            ON CONFLICT(jobID) DO UPDATE SET capturedAt=excluded.capturedAt,pending=excluded.pending
            WHERE excluded.capturedAt>=download_gallery_info.capturedAt
            """, [.text(job.id.uuidString), .integer(capturedAt.value), .blob(bytes)])
    }

    public func stageDownloadGalleryInfo(_ info: DownloadGalleryInfo, expected job: DownloadJob) throws {
        try Task.checkCancellation()
        try connection.transaction {
            guard let current = try storedDownloadJob(jobID: job.id, account: job.scope.accountID),
                  current.contentKey == job.contentKey, current.scope == job.scope,
                  current.generation == job.generation else { throw AppError.staleSession }
            try stageGalleryInfo(info, for: current)
        }
    }

    public func pendingDownloadGalleryInfo(account: AccountID) throws -> [DownloadJob] {
        try connection.rows("""
            SELECT j.payload FROM download_jobs j JOIN download_gallery_info g ON g.jobID=j.id
            WHERE j.account=? AND j.state='completed' AND g.pending IS NOT NULL
            """, [.text(account.value.uuidString)]).map { try decode($0, as: DownloadJob.self) }
    }

    public func downloadGalleryInfoDigest(jobID: UUID, account: AccountID) throws -> String? {
        guard let row = try connection.rows("""
            SELECT g.publishedDigest FROM download_gallery_info g JOIN download_jobs j ON j.id=g.jobID
            WHERE g.jobID=? AND j.account=?
            """, [.text(jobID.uuidString), .text(account.value.uuidString)]).first,
            case .text(let digest) = row[0] else { return nil }
        return digest
    }

    /// Shares the deletion transaction boundary so a delayed completion cannot
    /// write into the wrong generation or recreate a detached task directory.
    public func publishDownloadGalleryInfo(expected job: DownloadJob,
        write: @Sendable (Data) throws -> String) throws {
        try Task.checkCancellation()
        try connection.transaction {
            guard let current = try storedDownloadJob(jobID: job.id, account: job.scope.accountID),
                  current.contentKey == job.contentKey, current.scope == job.scope,
                  current.generation == job.generation else { throw AppError.staleSession }
            guard current.state == .completed,
                  let row = try connection.rows("SELECT pending FROM download_gallery_info WHERE jobID=?",
                      [.text(job.id.uuidString)]).first,
                  case .blob(let bytes) = row[0] else { return }
            let digest = try write(bytes)
            try connection.execute("UPDATE download_gallery_info SET pending=NULL,publishedDigest=? WHERE jobID=?",
                [.text(digest), .text(job.id.uuidString)])
        }
    }
}
