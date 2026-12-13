import ErosCore
import ErosPersistence
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum DownloadGalleryInfoPublicationError: Error { case fileWrite }

struct DownloadGalleryInfoStore: Sendable {
    private static let partialName = ".eros-gallery-info.partial"
    let database: SQLiteDatabase
    let root: URL
    let publicRoot: PublicDownloadRoot?

    init(database: SQLiteDatabase, root: URL, publicRoot: PublicDownloadRoot?) {
        self.database = database
        self.root = (publicRoot?.directory ?? root).standardizedFileURL.resolvingSymlinksInPath()
        self.publicRoot = publicRoot
    }

    func read(jobID: UUID, account: AccountID, gid: GalleryID) async throws -> DownloadGalleryInfo? {
        guard let expected = try await database.downloadGalleryInfoDigest(jobID: jobID, account: account) else { return nil }
        try publicRoot?.check()
        let file = root.appendingPathComponent(jobID.uuidString).appendingPathComponent(DownloadGalleryInfo.fileName)
        guard let bytes = try? DownloadStorageFiles.read(file, limit: DownloadGalleryInfo.maximumBytes),
              DownloadStorageFiles.digest(bytes) == expected else { return nil }
        let info = try JSONDecoder().decode(DownloadGalleryInfo.self, from: bytes)
        try info.validate(gid: gid)
        try publicRoot?.check()
        return info
    }

    func publish(_ job: DownloadJob) async throws {
        try await database.publishDownloadGalleryInfo(expected: job) { bytes in
            do { try self.replace(bytes, jobID: job.id) }
            catch { throw DownloadGalleryInfoPublicationError.fileWrite }
            return DownloadStorageFiles.digest(bytes)
        }
    }

    func publishIfPossible(_ job: DownloadJob) async {
        do { try await publish(job) }
        catch {
            // Publication is independently retryable from SQLite. A valid
            // download must remain readable when its shareable metadata fails.
            AppLog.shared.scheduleOperation(area: "downloadGalleryInfo", phase: "publish", outcome: .ended(with: error), request: job.id)
        }
    }

    private func replace(_ data: Data, jobID: UUID) throws {
        try publicRoot?.check()
        let rootFD: Int32
        if let publicRoot { rootFD = try publicRoot.openPublicationRoot() }
        else { rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard rootFD >= 0 else { throw AppError.accessDenied }
        defer { _ = close(rootFD) }
        let directory = openat(rootFD, jobID.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AppError.notFound }
        defer { _ = close(directory) }
        // Only a previous interrupted write may use this private temporary name.
        _ = unlinkat(directory, Self.partialName, 0)
        let descriptor = openat(directory, Self.partialName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { _ = unlinkat(directory, Self.partialName, 0) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        try publicRoot?.check()
        guard renameat(directory, Self.partialName, directory, DownloadGalleryInfo.fileName) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func isMetadata(_ filename: String) -> Bool {
        filename == DownloadGalleryInfo.fileName || filename == partialName
    }
}

/// Summary-only callers share their in-flight read across filename or quality
/// choices. Failed lookups never prevent enqueuing the images.
actor DownloadGalleryInfoLoader {
    private struct Key: Hashable {
        let scope: SessionScope
        let reference: GalleryReference
    }
    private var inFlight: [Key: Task<DownloadGalleryInfo?, Never>] = [:]

    func load(_ request: GalleryRequest, repository: any GalleryRepository) async -> DownloadGalleryInfo? {
        let key = Key(scope: request.scope, reference: request.reference)
        if let existing = inFlight[key] { return await existing.value }
        let capturedAt = DownloadLibraryTimestamp(Int64(Date().timeIntervalSince1970 * 1000))
        let task = Task {
            guard let detail = try? await repository.detail(request: request),
                  detail.summary.reference == request.reference else { return nil as DownloadGalleryInfo? }
            return DownloadGalleryInfo(detail: detail, sourceSite: request.scope.storage.site, capturedAt: capturedAt)
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return await task.value
    }
}
