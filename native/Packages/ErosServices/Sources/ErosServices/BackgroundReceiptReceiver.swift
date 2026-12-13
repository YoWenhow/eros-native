import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import ErosCore
import ErosPersistence

/// Accepts already received bytes only. It cannot parse pages, retry, start a
/// transport, change the active profile or access any account's credentials.
public actor BackgroundReceiptReceiver {
    private let database: SQLiteDatabase
    private let root: URL
    private let validate: @Sendable (Data) throws -> Void
    private let imageBlocks: ImageBlockService?
    private let storageLease: StorageLease?
    private let publicRoot: PublicDownloadRoot?
    private let galleryInfo: DownloadGalleryInfoStore
    public init(database: SQLiteDatabase,root: URL,validate: @escaping @Sendable (Data) throws -> Void,imageBlocks: ImageBlockService? = nil, storageLease: StorageLease? = nil, publicRoot: PublicDownloadRoot? = nil) {
        self.database=database;self.root=(publicRoot?.directory ?? root).standardizedFileURL.resolvingSymlinksInPath();self.validate=validate;self.imageBlocks=imageBlocks
        self.storageLease = storageLease
        self.publicRoot = publicRoot
        galleryInfo = DownloadGalleryInfoStore(database: database, root: root, publicRoot: publicRoot)
    }
    /// Register the live attempt before entering this method. A prior ACK is represented
    /// by SQLite and the published bytes; an ACK during submission revokes that live attempt.
    public func loadUnlessCommitted(ticket: BackgroundTransferTicket,
        transfer: @Sendable () async throws -> Data) async throws -> Data {
        if let bytes = try await committedBytes(ticket) { return bytes }
        do { return try await transfer() }
        catch is CancellationError {
            try Task.checkCancellation()
            if let bytes = try await committedBytes(ticket) { return bytes }
            throw CancellationError()
        }
    }

    private func committedBytes(_ ticket: BackgroundTransferTicket) async throws -> Data? {
        try Task.checkCancellation()
        try storageLease?.admit()
        defer { storageLease?.finish() }
        guard let page = try await database.committedDisplayPage(jobID: ticket.jobID, scope: ticket.storage,
            generation: ticket.generation, index: ticket.index) else { return nil }
        let relative = "\(ticket.jobID.uuidString)/\(ticket.index.value).img"
        guard page.relativePath?.value == relative else { return nil }
        try publicRoot?.check()
        let file = root.appendingPathComponent(relative)
        guard file.resolvingSymlinksInPath().path == file.path,
              let bytes = try? StorageDocuments.read(file, maximumBytes: ImagePipeline.maximumBytes),
              bytes.count == page.size?.value else { return nil }
        let matches = publicRoot?.matches(bytes, page: page)
            ?? (page.contentDigest.map { $0 == DownloadStorageFiles.digest(bytes) } ?? false)
        guard matches, (try? validate(bytes)) != nil else { return nil }
        try publicRoot?.check()
        try storageLease?.check()
        return bytes
    }

    @discardableResult public func accept(ticket: BackgroundTransferTicket,bytes: Data) async throws -> DownloadSnapshot {
        try storageLease?.admit()
        defer { storageLease?.finish() }
        guard !bytes.isEmpty,bytes.count<=ImagePipeline.maximumBytes else{throw AppError.unsupportedContent};try validate(bytes)
        guard let stored=try await database.backgroundReceiptSnapshot(jobID:ticket.jobID,scope:ticket.storage),ticket.isCurrent(in:stored) else{throw AppError.staleSession}
        // A killed foreground delete may have detached this still-live job before SQLite rolled back.
        try await DownloadFileDeletion(root: root, publicRoot: publicRoot).recover(owner: ticket.storage.accountID,
            jobID: ticket.jobID, database: database, lease: storageLease)
        let digest=try await imageBlocks?.digest(bytes)
        let blocked: Bool
        if let imageBlocks,let digest {blocked=try await imageBlocks.match(digest:digest,owner:ticket.storage.accountID) != nil}else{blocked=false}
        try storageLease?.check()
        let directory=root.appendingPathComponent(ticket.jobID.uuidString)
        guard directory.resolvingSymlinksInPath()==directory else{throw AppError.accessDenied}
        try publicRoot?.check()
        if publicRoot == nil { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let target=directory.appendingPathComponent("\(ticket.index.value).img")
        let temporary = try publicRoot?.temporaryPage() ?? root.appendingPathComponent("receipt-\(UUID().uuidString).partial")
        defer{try? FileManager.default.removeItem(at:temporary)}
        let capacity=try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let capacity,capacity<bytes.count+8*1024*1024{throw AppError.storageFull}
        try StorageDocuments.write(bytes, to: temporary, atomic: true)
        guard try Data(contentsOf:temporary)==bytes else{throw AppError.unsupportedContent}
        let page=try DownloadPage(jobID:ticket.jobID,index:ticket.index,state:blocked ? .skipped : .completed,
            relativePath:RelativePath("\(ticket.jobID.uuidString)/\(ticket.index.value).img"),size:NonnegativeCount(bytes.count),contentDigest:digest)
        let accepted = try await database.acceptBackgroundPage(jobID:ticket.jobID,scope:ticket.storage,generation:ticket.generation,page:page) {
            guard directory.resolvingSymlinksInPath()==directory,target.resolvingSymlinksInPath()==target else{throw AppError.accessDenied}
            if let publicRoot {
                try publicRoot.check()
                if (try? StorageDocuments.read(target, maximumBytes: ImagePipeline.maximumBytes)) != bytes {
                    try publicRoot.publishFile(temporary, to: target)
                }
                try publicRoot.check()
                return
            }
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            // POSIX rename replaces atomically on the same filesystem. Foundation
            // moveItem cannot replace, so use a same-directory backup-free rename.
            try FileManager.default.replaceOrMoveReceipt(at:temporary,to:target)
        }
        try publicRoot?.check()
        if accepted.job.state == .completed { await galleryInfo.publishIfPossible(accepted.job) }
        return accepted
    }
}

private extension FileManager {
    func replaceOrMoveReceipt(at source: URL,to target: URL) throws {
        let result=source.path.withCString { sourcePath in target.path.withCString { targetPath in rename(sourcePath,targetPath) } }
        guard result==0 else {throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))}
    }
}
