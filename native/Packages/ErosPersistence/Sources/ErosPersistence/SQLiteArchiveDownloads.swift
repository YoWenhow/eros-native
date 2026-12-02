import ErosCore
import Foundation

extension SQLiteDatabase {
    /// Only an interrupted archive can require foreground recovery. Ordinary page jobs, completed
    /// archives and other owners must not be materialized just to discover an empty recovery plan.
    public func recoverableArchiveDownloads(account: AccountID) throws -> [DownloadSnapshot] {
        try Task.checkCancellation()
        let rows = try connection.rows("""
            SELECT id,site FROM download_jobs
            WHERE account=? AND site IN ('eh','ex') AND sourceKind='archive' AND state IN ('queued','downloading')
            ORDER BY site,id
            """, [.text(account.value.uuidString)])
        return try rows.map { row in
            let snapshot = try archiveSnapshot(row, account: account)
            guard snapshot.job.state == .queued || snapshot.job.state == .downloading else { throw PersistenceError.corruptRecord }
            return snapshot
        }
    }

    public func archiveDownload(key: DownloadContentKey) throws -> DownloadSnapshot? {
        try Task.checkCancellation()
        guard key.sourceKind == .archive else { throw AppError.invalidInput }
        // Preserve the former EH-then-EX ordering for retained legacy duplicates.
        guard let row = try connection.rows("""
            SELECT id,site FROM download_jobs WHERE account=? AND gid=? AND sourceKind='archive' AND variant=?
            ORDER BY site,id LIMIT 1
            """, [.text(key.account.value.uuidString), .integer(key.gallery.value), .text(key.variant.rawValue)]).first
        else { return nil }
        let snapshot = try archiveSnapshot(row, account: key.account)
        guard snapshot.job.contentKey == key else { throw PersistenceError.corruptRecord }
        return snapshot
    }

    private func archiveSnapshot(_ row: [SQLValue], account: AccountID) throws -> DownloadSnapshot {
        guard case .text(let rawID) = row[0], let id = UUID(uuidString: rawID),
              case .text(let rawSite) = row[1], let site = Site(rawValue: rawSite),
              let snapshot = try download(jobID: id, scope: StorageScope(accountID: account, site: site)),
              snapshot.job.sourceKind == .archive else { throw PersistenceError.corruptRecord }
        return snapshot
    }
}
