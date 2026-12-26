import Foundation
import ErosCore
import Synchronization
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct PublicDownloadRoot: Sendable {
    private let layout: StorageLayout
    let registrationID: UUID
    private let identity: DownloadStorageFiles.DirectoryIdentity
    private let originalPages: [String: DownloadStorageFiles.Entry]
    private let originalReceipts: [UUID: DownloadStorageFiles.Entry]
    private let lease: StorageLease?
    private let invalidation = Invalidation()
    public let missingPagesAtRegistration: Int

    private final class Invalidation: Sendable {
        private struct State {
            var failed = false
            var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
        }
        private let state = Mutex(State())

        func events() -> AsyncStream<Void> {
            let id = UUID()
            let (stream, observer) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            observer.onTermination = { [weak self] _ in
                _ = self?.state.withLock { $0.observers.removeValue(forKey: id) }
            }
            let failed = state.withLock {
                guard !$0.failed else { return true }
                $0.observers[id] = observer
                return false
            }
            if failed { observer.yield(); observer.finish() }
            return stream
        }

        func signal() {
            let observers = state.withLock {
                $0.failed = true
                defer { $0.observers.removeAll() }
                return Array($0.observers.values)
            }
            for observer in observers {
                observer.yield()
                observer.finish()
            }
        }
    }

    init(layout: StorageLayout, registrationID: UUID, identity: DownloadStorageFiles.DirectoryIdentity,
         manifest: DownloadStorageFiles.Manifest, lease: StorageLease?) {
        self.layout = layout
        self.registrationID = registrationID
        self.identity = identity
        originalPages = Dictionary(uniqueKeysWithValues: manifest.entries.filter { $0.index != nil }.map { entry in
            ("\(entry.jobID.uuidString)/\(entry.name)", entry)
        })
        originalReceipts = Dictionary(uniqueKeysWithValues: manifest.entries.filter { $0.index == nil && $0.galleryInfo != true && $0.cbz != true }.map { ($0.jobID, $0) })
        self.lease = lease
        missingPagesAtRegistration = manifest.missingPages
    }

    var directory: URL { layout.documentsDownloads }
    var deletionJournal: URL { layout.applicationSupport.appendingPathComponent("ErosDownloadDeletions-v1") }

    /// Each observer can cancel independently. A writer's failed check also
    /// wakes foreground recovery when Files sends no presenter callback.
    public func invalidationEvents() -> AsyncStream<Void> { invalidation.events() }

    private func invalidate() {
        lease?.revoke()
        invalidation.signal()
    }

    public func check() throws {
        do {
            try layout.requireDownloadRoot(.documents)
            guard try DownloadStorageFiles.DirectoryIdentity.inspect(directory) == identity else {
                throw StorageMaintenanceError.downloadRootUnavailable
            }
        } catch {
            invalidate()
            throw StorageMaintenanceError.downloadRootUnavailable
        }
        try lease?.check()
    }

    func digest(for page: DownloadPage) -> String? {
        if let digest = page.contentDigest { return digest }
        let entry = originalPages["\(page.jobID.uuidString)/\(page.index.value).img"]
        return entry?.bytes == page.size?.value ? entry?.digest : nil
    }

    func matches(_ bytes: Data, page: DownloadPage) -> Bool {
        guard page.size?.value == bytes.count, let digest = digest(for: page) else { return false }
        return TranslationDigest.sha256(bytes) == digest
    }

    func checkReceipt(_ data: Data, job: UUID) throws {
        let original = originalReceipts[job]
        if let original, data.count == original.bytes, TranslationDigest.sha256(data) == original.digest { return }
        guard try layout.storageControl.read(receiptRecord(job)) == data else {
            throw StorageDocumentError.invalidFile
        }
    }

    func rememberReceipt(_ data: Data, job: UUID) throws {
        try check()
        try layout.storageControl.write(data, to: receiptRecord(job))
    }

    private func receiptRecord(_ job: UUID) -> URL {
        layout.controlDirectory.appendingPathComponent("public-archive-\(job.uuidString).json")
    }

    func temporaryPage() throws -> URL {
        try check()
        var staging = layout.applicationSupport.appendingPathComponent("ErosMediaWrites-v1")
        try StorageLayout.createPrivateDirectory(staging)
        try StorageLayout.requireDirectory(staging)
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try staging.setResourceValues(values)
        #endif
        return staging.appendingPathComponent(UUID().uuidString + ".partial")
    }

    /// Both worker publication and explicit repair preserve an occupied destination.
    func publishFile(_ temporary: URL, to destination: URL) throws {
        try check()
        let parent = destination.deletingLastPathComponent()
        guard parent.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path,
              UUID(uuidString: parent.lastPathComponent)?.uuidString == parent.lastPathComponent else {
            throw StorageDocumentError.invalidFile
        }
        let rootFD = try openPublicationRoot()
        defer { _ = close(rootFD) }
        let jobFD = try openJob(rootFD, name: parent.lastPathComponent)
        defer { _ = close(jobFD) }
        #if canImport(Darwin)
        let result = renameatx_np(AT_FDCWD, temporary.path, jobFD, destination.lastPathComponent, UInt32(RENAME_EXCL))
        #else
        // Link fails if the destination exists. The caller owns temporary cleanup.
        let result = linkat(AT_FDCWD, temporary.path, jobFD, destination.lastPathComponent, 0)
        #endif
        guard result == 0 else {
            if errno == EEXIST { throw StorageDocumentError.destinationOccupied }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard DownloadStorageFiles.DirectoryIdentity.inspect(descriptor: jobFD) == (try? DownloadStorageFiles.DirectoryIdentity.inspect(parent)) else {
            throw StorageDocumentError.invalidFile
        }
        try check()
    }

    func ensureJobDirectory(_ id: UUID) throws {
        let rootFD = try openPublicationRoot()
        defer { _ = close(rootFD) }
        let jobFD = try openJob(rootFD, name: id.uuidString)
        _ = close(jobFD)
        try check()
    }

    private func openJob(_ rootFD: Int32, name: String) throws -> Int32 {
        if mkdirat(rootFD, name, 0o700) != 0, errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let descriptor = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw StorageDocumentError.invalidFile }
        return descriptor
    }

    func publishArchive(_ staged: URL, job: UUID) throws {
        let rootFD = try openPublicationRoot()
        defer { _ = close(rootFD) }
        #if canImport(Darwin)
        guard renameatx_np(AT_FDCWD, staged.path, rootFD, job.uuidString, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw StorageDocumentError.destinationOccupied }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        #else
        let pinned = URL(fileURLWithPath: "/proc/self/fd/\(rootFD)/\(job.uuidString)")
        try FileManager.default.moveItem(at: staged, to: pinned)
        #endif
        try check()
    }

    /// Recheck the directory pinned by open after the path check. The caller closes the descriptor.
    func openPublicationRoot() throws -> Int32 {
        try check()
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            invalidate()
            throw StorageMaintenanceError.downloadRootUnavailable
        }
        guard DownloadStorageFiles.DirectoryIdentity.inspect(descriptor: descriptor) == identity else {
            _ = close(descriptor)
            invalidate()
            throw StorageMaintenanceError.downloadRootUnavailable
        }
        return descriptor
    }
}
