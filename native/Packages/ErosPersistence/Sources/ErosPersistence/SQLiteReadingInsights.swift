import Foundation
import ErosCore

extension SQLiteDatabase {
    static func installReadingInsights(_ connection: SQLiteConnection) throws {
        try connection.execute("""
            CREATE TABLE IF NOT EXISTS reading_intervals(
                account TEXT NOT NULL, id TEXT NOT NULL, gid INTEGER NOT NULL CHECK(gid>0),
                endedMs INTEGER NOT NULL, seconds TEXT NOT NULL, pages INTEGER NOT NULL CHECK(pages>0),
                total INTEGER CHECK(total>=pages), artists BLOB NOT NULL,
                PRIMARY KEY(account,id))
            """)
        try connection.execute("CREATE INDEX IF NOT EXISTS reading_intervals_end ON reading_intervals(account,endedMs)")
    }

    public func appendReadingInterval(_ interval: ReadingInterval) throws {
        guard let end = Int64(exactly: (interval.end.timeIntervalSince1970 * 1000).rounded()) else {
            throw AppError.invalidInput
        }
        let artists = try JSONEncoder().encode(interval.artists.sorted())
        try connection.transaction {
            try connection.execute("""
                INSERT INTO reading_intervals(account,id,gid,endedMs,seconds,pages,total,artists)
                VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(account,id) DO NOTHING
                """, [.text(interval.owner.value.uuidString), .text(interval.id.uuidString), .integer(interval.gallery.value),
                      .integer(end), .text(String(interval.seconds)), .integer(Int64(interval.pages)),
                      interval.total.map { .integer(Int64($0)) } ?? .null, .blob(artists)])
        }
    }

    public func readingIntervals(owner: AccountID) throws -> [ReadingInterval] {
        try Task.checkCancellation()
        return try connection.rows("""
            SELECT id,gid,endedMs,seconds,pages,total,artists FROM reading_intervals
            WHERE account=? ORDER BY endedMs,rowid
            """, [.text(owner.value.uuidString)]).map { row in
            try Task.checkCancellation()
            guard case .text(let key) = row[0], let id = UUID(uuidString: key),
                  case .integer(let gid) = row[1], case .integer(let end) = row[2],
                  case .text(let duration) = row[3], let seconds = Double(duration),
                  case .integer(let pages) = row[4], case .blob(let data) = row[6]
            else { throw PersistenceError.corruptRecord }
            let total: Int?
            switch row[5] {
            case .integer(let count): total = Int(count)
            case .null: total = nil
            default: throw PersistenceError.corruptRecord
            }
            return try ReadingInterval(owner: owner, id: id, gallery: GalleryID(gid),
                end: Date(timeIntervalSince1970: Double(end) / 1000), seconds: seconds, pages: Int(pages),
                total: total, artists: JSONDecoder().decode([String].self, from: data))
        }
    }
}
