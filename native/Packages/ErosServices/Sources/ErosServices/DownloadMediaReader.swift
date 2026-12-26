import Foundation
import ErosCore
import ErosPersistence
import Synchronization

/// Pin a physical read before resolving its media version. Callers receive owned bytes only.
enum DownloadMediaReader {
    private static let counts = Mutex<[UUID: Int]>([:])

    static func withReader<T: Sendable>(_ id: UUID, work: @Sendable () async throws -> T) async rethrows -> T {
        counts.withLock { $0[id, default: 0] += 1 }
        defer {
            counts.withLock { values in
                if values[id] == 1 { values[id] = nil } else { values[id, default: 1] -= 1 }
            }
        }
        return try await work()
    }

    static func idle(_ id: UUID) -> Bool { counts.withLock { $0[id] == nil } }

    static func bytes(_ page: DownloadPage, root: URL, publicRoot: PublicDownloadRoot?,
                      database: SQLiteDatabase, owner: AccountID) async throws -> Data? {
        try await withReader(page.jobID) {
            try Task.checkCancellation()
            try publicRoot?.check()
            let directory = root.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(page.jobID.uuidString)
            guard page.relativePath?.value == "\(page.jobID.uuidString)/\(page.index.value).img",
                  let size = page.size?.value, size > 0, size <= ImagePipeline.maximumBytes,
                  try DownloadStorageFiles.DirectoryIdentity.inspect(directory) != nil else { return nil }
            let seal = try await database.mediaState(page.jobID, owner: owner, includingJournal: false).archive
            return try DownloadStorageFiles.withAutoreleasePool {
                let data: Data
                if let seal {
                    data = try DownloadCBZ.read(directory.appendingPathComponent(DownloadCBZ.filename), seal: seal, page: page.index.value)
                } else {
                    guard let bytes = try? DownloadStorageFiles.read(directory.appendingPathComponent("\(page.index.value).img"), limit: size) else { return nil }
                    data = bytes
                }
                guard data.count == size else { return nil }
                try Task.checkCancellation()
                try publicRoot?.check()
                if let publicRoot { return publicRoot.matches(data, page: page) ? data : nil }
                if let digest = page.contentDigest, TranslationDigest.sha256(data) != digest { return nil }
                return data
            }
        }
    }
}
