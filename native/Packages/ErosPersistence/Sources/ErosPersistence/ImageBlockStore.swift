import Foundation
import ErosCore

public actor ImageBlockStore {
    public static let maximumPreviewBytes = 512 * 1024

    private let connection: SQLiteConnection
    private let previews: URL
    private let storageLease: StorageLease?
    private var cleanedPreviews = false
    private var cachedMatcher: (owner: AccountID, matcher: ImageBlockMatcher)?
    public init(url: URL, storageLease: StorageLease? = nil) throws {
        try storageLease?.check()
        self.storageLease = storageLease
        previews = url.deletingLastPathComponent().appendingPathComponent("LocalPreviews-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        connection = try SQLiteConnection(path: url.path, migrations: [Migration(version: 1, statements: [
            "CREATE TABLE image_blocks(owner TEXT NOT NULL,digest TEXT NOT NULL,id TEXT NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(owner,digest))"
        ])], storageLease: storageLease)
    }
    public func checkpointAndClose() throws { try connection.checkpointAndClose() }
    public func entries(owner: AccountID) throws -> [BlockImageEntry] {
        if !cleanedPreviews {
            do { try removeOrphanedPreviews(); cleanedPreviews = true }
            catch { /* Retry when the rule store is next listed. */ }
        }
        return try matcher(owner: owner).entries
    }

    public func matcher(owner: AccountID) throws -> ImageBlockMatcher {
        try storageLease?.check()
        try Task.checkCancellation()
        if let cachedMatcher, cachedMatcher.owner == owner { return cachedMatcher.matcher }
        let rows = try connection.rows("SELECT payload,id,digest FROM image_blocks WHERE owner=? ORDER BY id",
                                      [.text(owner.value.uuidString)])
        let entries = try rows.map { row in
            try Task.checkCancellation()
            let entry = try decode(row, owner: owner)
            #if canImport(CoreGraphics) && canImport(ImageIO)
            if entry.perceptualHash == nil, let bytes = try? preview(entry, owner: owner),
               let hash = ImagePerceptualHash(encodedPreview: bytes) {
                try Task.checkCancellation()
                return try updatingHash(hash, for: entry)
            }
            #endif
            return entry
        }
        let matcher = ImageBlockMatcher(entries)
        cachedMatcher = (owner, matcher)
        return matcher
    }
    public func match(digest: String, owner: AccountID) throws -> BlockImageEntry? {
        guard let row = try connection.rows("SELECT payload,id,digest FROM image_blocks WHERE owner=? AND digest=?",
            [.text(owner.value.uuidString), .text(digest)]).first else { return nil }
        return try decode(row, owner: owner)
    }
    public func insert(_ entry: BlockImageEntry) throws -> BlockImageEntry {
        try Task.checkCancellation()
        if let hash = entry.perceptualHash,
           try match(digest: entry.digest, owner: entry.owner) == nil,
           let duplicate = try matcher(owner: entry.owner).match(.init(perceptualHash: hash), maximumDistance: 0) {
            return duplicate
        }
        let result = try connection.transaction {
            try connection.execute("INSERT INTO image_blocks(owner,digest,id,payload) VALUES (?,?,?,?) ON CONFLICT(owner,digest) DO NOTHING",
                [.text(entry.owner.value.uuidString), .text(entry.digest), .text(entry.id.uuidString), .blob(try JSONEncoder().encode(entry))])
            try Task.checkCancellation()
            guard let stored = try match(digest: entry.digest, owner: entry.owner) else { throw PersistenceError.corruptRecord }
            if stored.perceptualHash == nil, let hash = entry.perceptualHash {
                return try updatingHash(hash, for: stored)
            }
            return stored
        }
        cachedMatcher = nil
        return result
    }

    private func updatingHash(_ hash: ImagePerceptualHash, for entry: BlockImageEntry) throws -> BlockImageEntry {
        let updated = try BlockImageEntry(id: entry.id, owner: entry.owner, algorithmVersion: entry.algorithmVersion,
            digest: entry.digest, perceptualHash: hash, note: entry.note, createdAt: entry.createdAt)
        try connection.execute("UPDATE image_blocks SET payload=? WHERE owner=? AND digest=? AND id=?",
            [.blob(try JSONEncoder().encode(updated)), .text(entry.owner.value.uuidString),
             .text(entry.digest), .text(entry.id.uuidString)])
        return updated
    }

    public func remove(_ entry: BlockImageEntry, owner: AccountID) throws {
        guard entry.owner == owner else { throw AppError.scopeMismatch }
        try Task.checkCancellation()
        try storageLease?.admit()
        defer { storageLease?.finish() }
        try connection.transaction {
            try connection.execute("DELETE FROM image_blocks WHERE owner=? AND digest=? AND id=?",
                [.text(owner.value.uuidString), .text(entry.digest), .text(entry.id.uuidString)])
            try Task.checkCancellation()
            do { try FileManager.default.removeItem(at: previewURL(entry)) }
            catch CocoaError.fileNoSuchFile {}
        }
        cachedMatcher = nil
    }

    // Previews are held separately from the
    // portable v1 rules database. A replacement rule never inherits stale bytes.
    public func hasPreview(_ entry: BlockImageEntry, owner: AccountID) throws -> Bool {
        try Task.checkCancellation()
        guard try isCurrent(entry, owner: owner) else { return false }
        return try previewSize(entry) != nil
    }

    public func preview(_ entry: BlockImageEntry, owner: AccountID) throws -> Data? {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        try Task.checkCancellation()
        guard try isCurrent(entry, owner: owner), let size = try previewSize(entry) else { return nil }
        let file = try FileHandle(forReadingFrom: previewURL(entry))
        defer { try? file.close() }
        guard let data = try file.read(upToCount: size), data.count == size else { return nil }
        try storageLease?.check()
        try Task.checkCancellation()
        return data
    }

    @discardableResult
    public func savePreview(_ data: Data, for entry: BlockImageEntry, owner: AccountID) throws -> Bool {
        guard !data.isEmpty, data.count <= Self.maximumPreviewBytes else { throw AppError.unsupportedContent }
        try storageLease?.admit()
        defer { storageLease?.finish() }
        try Task.checkCancellation()
        let saved = try connection.transaction {
            guard try isCurrent(entry, owner: owner), try previewSize(entry) == nil else { return false }
            let destination = previewURL(entry)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try StorageBackupPolicy.excluded.apply(toDirectory: previews)
            try Task.checkCancellation()
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
            return true
        }
        if saved && entry.perceptualHash == nil { cachedMatcher = nil }
        return saved
    }

    /// Reopening a restored rule database or returning from an older app can
    /// leave files whose rules no longer exist. Never prune a current rule.
    private func removeOrphanedPreviews() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: previews.path) else { return }
        let directoryKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let root = try previews.resourceValues(forKeys: directoryKeys)
        guard root.isDirectory == true, root.isSymbolicLink != true else { throw AppError.accessDenied }
        try storageLease?.admit()
        defer { storageLease?.finish() }
        try connection.transaction {
            var expected: [String: Set<String>] = [:]
            for row in try connection.rows("SELECT owner,id FROM image_blocks") {
                guard case .text(let owner) = row[0], case .text(let id) = row[1] else { throw PersistenceError.corruptRecord }
                expected[owner, default: []].insert(id)
            }
            for directory in try files.contentsOfDirectory(at: previews, includingPropertiesForKeys: Array(directoryKeys)) {
                let owner = directory.lastPathComponent
                guard UUID(uuidString: owner)?.uuidString == owner else { continue }
                let values = try directory.resourceValues(forKeys: directoryKeys)
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    try Task.checkCancellation()
                    let id = file.deletingPathExtension().lastPathComponent
                    guard file.pathExtension == "jpg", UUID(uuidString: id)?.uuidString == id,
                          expected[owner]?.contains(id) != true else { continue }
                    try files.removeItem(at: file)
                }
            }
        }
    }

    private func isCurrent(_ entry: BlockImageEntry, owner: AccountID) throws -> Bool {
        guard entry.owner == owner else { throw AppError.scopeMismatch }
        return try match(digest: entry.digest, owner: owner)?.id == entry.id
    }

    private func previewURL(_ entry: BlockImageEntry) -> URL {
        previews.appendingPathComponent(entry.owner.value.uuidString, isDirectory: true)
            .appendingPathComponent(entry.id.uuidString + ".jpg")
    }

    private func previewSize(_ entry: BlockImageEntry) throws -> Int? {
        do {
            let values = try previewURL(entry).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 0, size <= Self.maximumPreviewBytes else { return nil }
            return size
        } catch CocoaError.fileNoSuchFile {
            return nil
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
    private func decode(_ row: [SQLValue], owner: AccountID) throws -> BlockImageEntry {
        guard case .blob(let data) = row[0], case .text(let id) = row[1], case .text(let digest) = row[2] else { throw PersistenceError.corruptRecord }
        let entry = try JSONDecoder().decode(BlockImageEntry.self, from: data)
        guard entry.owner == owner, entry.id.uuidString == id, entry.digest == digest else { throw PersistenceError.corruptRecord }
        return entry
    }
}
