import Foundation
import ErosCore
import ErosPersistence
#if canImport(Darwin)
import Darwin
#else
import Glibc

@_silgen_name("renameat2")
private func renameDirectoryNoReplace(_ oldFD: Int32, _ old: UnsafePointer<CChar>,
                                      _ newFD: Int32, _ new: UnsafePointer<CChar>, _ flags: UInt32) -> Int32
#endif

/// Only directories detached into a private, uniquely named operation can be erased.
struct DownloadFileDeletion: Sendable {
    typealias Identity = DownloadStorageFiles.DirectoryIdentity
    struct Record: Codable, Sendable {
        let operation: UUID
        let job: UUID
        let owner: AccountID
        let site: Site
        let gid: GalleryID
        let source: DownloadSourceKind
        let variant: DownloadVariant
        let generation: UInt64
        let root: Identity
        let registration: UUID?
        let directory: Identity

        func matches(_ current: DownloadJob) -> Bool {
            current.id == job && current.scope == StorageScope(accountID: owner, site: site)
                && current.reference.key.galleryID == gid && current.sourceKind == source
                && current.variant == variant && current.generation == generation
        }
    }

    final class Target: Sendable {
        let rootFD: Int32
        let jobFD: Int32
        let root: Identity?
        let job: Identity?
        init(rootFD: Int32, jobFD: Int32) {
            self.rootFD = rootFD; self.jobFD = jobFD
            root = rootFD >= 0 ? Identity.inspect(descriptor: rootFD) : nil
            job = jobFD >= 0 ? Identity.inspect(descriptor: jobFD) : nil
        }
        deinit {
            if jobFD >= 0 { _ = close(jobFD) }
            if rootFD >= 0 { _ = close(rootFD) }
        }
    }
    struct Operation: Sendable {
        let job: UUID
        let id: UUID
    }

    let root: URL
    let publicRoot: PublicDownloadRoot?
    private var journal: URL {
        publicRoot?.deletionJournal ?? root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent)-deletions-v1", isDirectory: true)
    }
    private func ownerDirectory(_ owner: AccountID) -> URL { journal.appendingPathComponent(owner.value.uuidString) }
    private func jobDirectory(_ owner: AccountID, _ job: UUID) -> URL { ownerDirectory(owner).appendingPathComponent(job.uuidString) }
    private func operationDirectory(_ record: Record) -> URL { jobDirectory(record.owner, record.job).appendingPathComponent(record.operation.uuidString) }

    private func openRoot() throws -> Int32 {
        if let publicRoot { return try publicRoot.openPublicationRoot() }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno != ENOENT { throw failure() }
        return fd
    }
    private func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private func move(_ fromFD: Int32, _ from: String, _ toFD: Int32, _ to: String) throws {
        #if canImport(Darwin)
        let result = renameatx_np(fromFD, from, toFD, to, UInt32(RENAME_EXCL))
        #else
        let result = renameDirectoryNoReplace(fromFD, from, toFD, to, 1) // RENAME_NOREPLACE
        #endif
        guard result == 0 else { throw failure() }
    }

    /// Pin both inodes across archive cancellation and actor hops, preventing inode reuse
    /// from identifying a newly created directory as the original one.
    func target(_ job: UUID) throws -> Target {
        let rootFD = try openRoot()
        guard rootFD >= 0 else { return Target(rootFD: -1, jobFD: -1) }
        let jobFD = openat(rootFD, job.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if jobFD < 0 && errno != ENOENT {
            let error = failure()
            _ = close(rootFD)
            throw error
        }
        let captured = Target(rootFD: rootFD, jobFD: jobFD)
        guard captured.root != nil, jobFD < 0 || captured.job != nil else { throw StorageDocumentError.invalidFile }
        return captured
    }

    /// Called synchronously under the SQLite remove transaction after generation and slot checks.
    func stage(_ job: DownloadJob, expected: Target) throws {
        let current = try target(job.id)
        guard current.root == expected.root, current.job == expected.job else { throw StorageDocumentError.invalidFile }
        guard let rootID = current.root, let directoryID = current.job else { return }
        try withExtendedLifetime(current) {
            try detach(job, rootFD: current.rootFD, rootID: rootID, directoryID: directoryID)
        }
    }

    private func detach(_ job: DownloadJob, rootFD: Int32, rootID: Identity, directoryID: Identity) throws {
        let name = job.id.uuidString
        let owner = ownerDirectory(job.scope.accountID)
        for path in [journal, owner, jobDirectory(job.scope.accountID, job.id)] {
            if try Identity.inspect(path) == nil { try StorageLayout.createPrivateDirectory(path) }
            try StorageLayout.requireDirectory(path)
        }
        try StorageBackupPolicy.excluded.apply(toDirectory: journal)
        let record = Record(operation: UUID(), job: job.id, owner: job.scope.accountID, site: job.scope.site,
            gid: job.reference.key.galleryID, source: job.sourceKind, variant: job.variant, generation: job.generation,
            root: rootID, registration: publicRoot?.registrationID, directory: directoryID)
        let directory = operationDirectory(record)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        defer { _ = close(fd) }
        try StorageDocuments.write(JSONEncoder().encode(record), to: directory.appendingPathComponent("intent.json"), atomic: true)
        try move(rootFD, name, fd, "files")
        // The open descriptors pin both identities throughout the rename. Files can exchange a
        // public entry concurrently; return that entry without replacing anything and roll back.
        guard (try? Identity.inspect(directory.appendingPathComponent("files"))) == directoryID else {
            try move(fd, "files", rootFD, name)
            throw StorageDocumentError.invalidFile
        }
        try publicRoot?.check()
    }

    func operations(owner: AccountID, jobID: UUID?) throws -> [Operation] {
        let fm = FileManager.default
        func IDs(in directory: URL) throws -> [UUID] {
            guard try Identity.inspect(directory) != nil else { return [] }
            return try fm.contentsOfDirectory(atPath: directory.path).compactMap { name in
                UUID(uuidString: name).flatMap { $0.uuidString == name ? $0 : nil }
            }
        }
        // Most receipts have no matching operation. The UUID lookup never enumerates the library.
        if let jobID {
            return try IDs(in: jobDirectory(owner, jobID)).map { Operation(job: jobID, id: $0) }
        }
        return try IDs(in: ownerDirectory(owner)).flatMap { job in
            try IDs(in: jobDirectory(owner, job)).map { Operation(job: job, id: $0) }
        }
    }

    func record(owner: AccountID, operation: Operation) throws -> Record? {
        let directory = jobDirectory(owner, operation.job).appendingPathComponent(operation.id.uuidString)
        guard try Identity.inspect(directory) != nil else { return nil }
        let intent = directory.appendingPathComponent("intent.json")
        if !FileManager.default.fileExists(atPath: intent.path) {
            // A crash before writing the intent cannot have detached files. rmdir accepts only an empty directory.
            guard rmdir(directory.path) == 0 || errno == ENOENT else { throw failure() }
            return nil
        }
        let r = try JSONDecoder().decode(Record.self, from: StorageDocuments.read(intent, maximumBytes: 4096))
        guard r.operation == operation.id, r.job == operation.job, r.owner == owner else { throw StorageDocumentError.wrongOwner }
        return r
    }

    func recover(owner: AccountID, jobID: UUID? = nil, database: SQLiteDatabase, lease: StorageLease?) async throws {
        var firstError: (any Error)?
        for operation in try operations(owner: owner, jobID: jobID) {
            try Task.checkCancellation()
            try lease?.check()
            do {
                guard let record = try self.record(owner: owner, operation: operation) else { continue }
                try await database.reconcileDownloadRemoval(jobID: record.job, account: owner) { live in
                    try self.restore(record, live: live)
                }
                try finish(record)
            } catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    /// A crash before the SQLite commit leaves the live row. Restore only the quarantined
    /// directory to its original, empty name on the same registered root.
    func restore(_ record: Record, live: DownloadJob) throws {
        let directory = operationDirectory(record)
        let files = directory.appendingPathComponent("files")
        guard let identity = try Identity.inspect(files) else { return }
        guard record.matches(live), identity == record.directory, record.registration == publicRoot?.registrationID else {
            throw StorageDocumentError.invalidFile
        }
        let rootFD = try openRoot()
        guard rootFD >= 0 else { throw StorageDocumentError.invalidFile }
        defer { _ = close(rootFD) }
        guard Identity.inspect(descriptor: rootFD) == record.root else { throw StorageDocumentError.invalidFile }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        defer { _ = close(fd) }
        try move(fd, "files", rootFD, record.job.uuidString)
        try publicRoot?.check()
    }

    /// Only the private operation's pinned directory is eligible; never rediscover files by public UUID.
    func finish(_ record: Record) throws {
        let directory = operationDirectory(record)
        guard try Identity.inspect(directory) != nil else { return }
        let files = directory.appendingPathComponent("files")
        if let identity = try Identity.inspect(files) {
            guard identity == record.directory else { throw StorageDocumentError.invalidFile }
            try FileManager.default.removeItem(at: files)
        }
        let intent = directory.appendingPathComponent("intent.json")
        if unlink(intent.path) != 0 && errno != ENOENT { throw failure() }
        if rmdir(directory.path) != 0 && errno != ENOENT { throw failure() }
        if rmdir(jobDirectory(record.owner, record.job).path) != 0 && errno != ENOENT && errno != ENOTEMPTY { throw failure() }
    }
}
