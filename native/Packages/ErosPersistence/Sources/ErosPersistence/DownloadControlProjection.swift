import Foundation
import ErosCore

public struct DownloadControlProjection: Sendable {
    public let id: UUID
    public let site: Site
    public let generation: UInt64
    public let state: DownloadJobState
    public let source: DownloadSourceKind
    public let failures: [AppError]
}

extension SQLiteDatabase {
    /// No page payload reads for healthy jobs. Include only controllable primaries and archives.
    public func controlProjections(account: AccountID) throws -> [DownloadControlProjection] {
        try Task.checkCancellation()
        let rows = try connection.rows("""
            SELECT j.id,j.site,j.generation,j.state,j.sourceKind,p.payload
            FROM download_jobs j LEFT JOIN download_pages p
              ON j.sourceKind='pages' AND p.jobID=j.id AND p.state='failed'
            WHERE j.account=? AND j.state!='completed'
            """ + slotVisibilityClause + " ORDER BY j.id", [.text(account.value.uuidString)])
        var result: [DownloadControlProjection] = []
        var failures: [AppError] = []
        for row in rows {
            guard case .text(let key) = row[0], let id = UUID(uuidString: key),
                  case .text(let rawSite) = row[1], let site = Site(rawValue: rawSite),
                  case .text(let rawGeneration) = row[2], let generation = UInt64(rawGeneration),
                  case .text(let rawState) = row[3], let state = DownloadJobState(rawValue: rawState),
                  case .text(let rawKind) = row[4], let source = DownloadSourceKind(rawValue: rawKind)
            else { throw PersistenceError.corruptRecord }
            if result.last?.id == id { result.removeLast() } else { failures = [] }
            if case .blob = row[5] {
                let page = try decode([row[5]], as: DownloadPage.self)
                guard page.jobID == id else { throw PersistenceError.corruptRecord }
                failures.append(page.error ?? .invalidInput)
            }
            result.append(.init(id: id, site: site, generation: generation, state: state, source: source, failures: failures))
        }
        return result
    }
}
