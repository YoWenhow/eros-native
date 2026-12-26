import Foundation
import ErosCore
import ErosPersistence
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct DownloadStorageFiles {
    /// Each file can create Foundation and ImageIO temporaries. Letting them
    /// outlive an entire migration can retain many gigabytes on large libraries.
    static func withAutoreleasePool<Result>(_ work: () throws -> Result) rethrows -> Result {
        #if canImport(ObjectiveC)
        try autoreleasepool(invoking: work)
        #else
        try work()
        #endif
    }

    static func digest(_ bytes: Data) -> String {
        #if canImport(CryptoKit)
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        TranslationDigest.sha256(bytes)
        #endif
    }

    struct Entry: Codable, Equatable, Sendable {
        let jobID: UUID
        let index: Int?
        let bytes: Int
        let digest: String
        let galleryInfo: Bool?
        let cbz: Bool?

        init(jobID: UUID, index: Int?, bytes: Int, digest: String, galleryInfo: Bool? = nil, cbz: Bool? = nil) {
            self.jobID = jobID
            self.index = index
            self.bytes = bytes
            self.digest = digest
            self.galleryInfo = galleryInfo
            self.cbz = cbz
        }

        var name: String {
            if cbz == true { return DownloadCBZ.filename }
            if galleryInfo == true { return DownloadGalleryInfo.fileName }
            return index.map { "\($0).img" } ?? "receipt.json"
        }
        var maximumBytes: Int {
            if cbz == true { return Int(100_000) * (ImagePipeline.maximumBytes + 4096) + ComicInfo.limit }
            if galleryInfo == true { return DownloadGalleryInfo.maximumBytes }
            return index == nil ? ArchiveFileInstaller.maximumReceiptBytes : ImagePipeline.maximumBytes
        }
    }

    struct Manifest: Codable, Equatable, Sendable {
        let entries: [Entry]
        let missingPages: Int

        var isValid: Bool {
            var paths = Set<String>()
            return missingPages >= 0 && entries.allSatisfy { entry in
                (entry.cbz != true || (entry.index == nil && entry.galleryInfo != true)) &&
                (entry.index ?? 0) >= 0 && entry.bytes > 0 && entry.bytes <= entry.maximumBytes &&
                entry.digest.utf8.count == 64 && entry.digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
                paths.insert("\(entry.jobID.uuidString)/\(entry.name)").inserted
            }
        }
    }

    struct DirectoryIdentity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64

        static func inspect(_ path: URL) throws -> Self? {
            var attributes = stat()
            guard lstat(path.path, &attributes) == 0 else {
                if errno == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard let identity = directoryIdentity(attributes) else {
                throw DownloadStorageMigrationError.invalidMedia
            }
            return identity
        }

        static func inspect(descriptor: Int32) -> Self? {
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0 else { return nil }
            return directoryIdentity(attributes)
        }

        private static func directoryIdentity(_ attributes: stat) -> Self? {
            guard attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
            return Self(device: UInt64(truncatingIfNeeded: attributes.st_dev),
                        inode: UInt64(truncatingIfNeeded: attributes.st_ino))
        }

        // Isolated fixtures can supply a volume UUID while still checking real directory descriptors.
        @TaskLocal static var volumeUUIDForDescriptor: @Sendable (Int32) -> UUID? = systemVolumeUUID

        static func inspectRegistration(_ path: URL) throws -> (identity: Self, volumeUUID: UUID?) {
            let descriptor = open(path.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw StorageMaintenanceError.downloadRootUnavailable }
            defer { _ = close(descriptor) }
            guard let identity = inspect(descriptor: descriptor) else {
                throw StorageMaintenanceError.downloadRootUnavailable
            }
            let volumeUUID = volumeUUIDForDescriptor(descriptor)
            guard try inspect(path) == identity else { throw StorageMaintenanceError.downloadRootUnavailable }
            return (identity, volumeUUID)
        }

        private static func systemVolumeUUID(_ descriptor: Int32) -> UUID? {
            #if canImport(Darwin)
            var requested = attrlist()
            requested.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            requested.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
            // Darwin packs a 32-bit byte count followed by the 16-byte volume UUID.
            var reply = (length: UInt32(0), uuid: uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            let length = MemoryLayout.size(ofValue: reply)
            guard fgetattrlist(descriptor, &requested, &reply, length, 0) == 0, reply.length == length,
                  withUnsafeBytes(of: reply.uuid, { $0.contains { $0 != 0 } }) else { return nil }
            return UUID(uuid: reply.uuid)
            #else
            return nil
            #endif
        }
    }

    let validate: ArchiveFileInstaller.ImageValidator

    func inventory(root: URL, snapshot: DownloadStorageSnapshot, publicRoot: PublicDownloadRoot? = nil) throws -> Manifest {
        let installer = ArchiveFileInstaller(stagingRoot: root, downloadsRoot: root, validate: validate, publicRoot: publicRoot)
        var manifest: [Entry] = []
        var missing = 0
        for job in snapshot.jobs {
            try Task.checkCancellation()
            guard !job.converting else { throw DownloadStorageMigrationError.mediaChanged }
            for (index, page) in job.publishedPages {
                guard page.relativePath?.value == "\(job.id.uuidString)/\(index).img",
                      let size = page.size?.value, size > 0, size <= ImagePipeline.maximumBytes else {
                    throw DownloadStorageMigrationError.invalidMedia
                }
            }
            let directory = root.appendingPathComponent(job.id.uuidString)
            guard try DirectoryIdentity.inspect(directory) != nil else {
                missing += job.publishedPages.count
                continue
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if let expected = job.galleryInfoDigest,
               let data = try? Self.read(directory.appendingPathComponent(DownloadGalleryInfo.fileName),
                                         limit: DownloadGalleryInfo.maximumBytes),
               Self.digest(data) == expected {
                manifest.append(Entry(jobID: job.id, index: nil, bytes: data.count, digest: expected, galleryInfo: true))
            }
            if let seal = job.archive {
                manifest += try packedEntries(job, seal: seal, directory: directory, publicRoot: publicRoot)
                continue
            }
            let indices = names.compactMap { name -> Int? in
                guard name.hasSuffix(".img"), let index = Int(name.dropLast(4)), index >= 0,
                      index < job.pageCount, name == "\(index).img" else { return nil }
                return index
            }.sorted()
            if job.sourceKind == .archive {
                // The installer can recover a directory published just before its DB commit.
                if indices.isEmpty && !names.contains("receipt.json") {
                    missing += job.publishedPages.count
                    continue
                }
                let pages: [DownloadPage]
                do {
                    guard let recovered = try installer.recover(jobID: job.id, expectedPages: job.pageCount) else {
                        throw DownloadStorageMigrationError.invalidMedia
                    }
                    pages = recovered
                } catch is CancellationError { throw CancellationError() }
                catch { throw DownloadStorageMigrationError.invalidMedia }
                for page in pages {
                    guard let size = page.size?.value, let digest = page.contentDigest else {
                        throw DownloadStorageMigrationError.invalidMedia
                    }
                    let entry = Entry(jobID: job.id, index: page.index.value, bytes: size, digest: digest)
                    try Self.checkMetadata(entry, against: job.publishedPages[page.index.value])
                    manifest.append(entry)
                }
                let receipt = try Self.read(directory.appendingPathComponent("receipt.json"), limit: ArchiveFileInstaller.maximumReceiptBytes)
                manifest.append(Entry(jobID: job.id, index: nil, bytes: receipt.count, digest: Self.digest(receipt)))
            } else {
                for index in indices {
                    try Task.checkCancellation()
                    let data = try Self.read(directory.appendingPathComponent("\(index).img"), limit: ImagePipeline.maximumBytes)
                    do { try validate(data) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw DownloadStorageMigrationError.invalidMedia }
                    let entry = Entry(jobID: job.id, index: index, bytes: data.count, digest: Self.digest(data))
                    try Self.checkMetadata(entry, against: job.publishedPages[index])
                    manifest.append(entry)
                }
                let available = Set(indices)
                missing += job.publishedPages.keys.filter { !available.contains($0) }.count
            }
        }
        return Manifest(entries: manifest, missingPages: missing)
    }

    func packedEntries(_ job: DownloadStorageSnapshot.Job, seal: DownloadArchiveSeal, directory: URL,
                       publicRoot: PublicDownloadRoot?) throws -> [Entry] {
        let url = directory.appendingPathComponent(DownloadCBZ.filename)
        var entries = [Entry(jobID: job.id, index: nil, bytes: seal.bytes, digest: seal.digest, cbz: true)]
        var sizes = [Int](), digests = [String]()
        defer { DownloadCBZ.evict(url) }
        for i in 0..<job.pageCount {
            try Self.withAutoreleasePool {
                let bytes = try DownloadCBZ.read(url, seal: seal, page: i)
                let digest = Self.digest(bytes)
                guard let page = job.publishedPages[i], page.size?.value == bytes.count,
                      digest == (page.contentDigest ?? publicRoot?.digest(for: page)) else {
                    throw DownloadStorageMigrationError.invalidMedia
                }
                try validate(bytes)
                sizes.append(bytes.count)
                digests.append(digest)
            }
        }
        if job.sourceKind == .archive {
            let data = try Self.read(directory.appendingPathComponent("receipt.json"), limit: ArchiveFileInstaller.maximumReceiptBytes)
            try publicRoot?.checkReceipt(data, job: job.id)
            let expected = ArchiveFileInstaller.Receipt(version: 1, jobID: job.id, sizes: sizes, digests: digests)
            guard try JSONDecoder().decode(ArchiveFileInstaller.Receipt.self, from: data) == expected else {
                throw DownloadStorageMigrationError.invalidMedia
            }
            entries.append(Entry(jobID: job.id, index: nil, bytes: data.count, digest: Self.digest(data)))
        }
        return entries
    }

    static func verifyFile(_ entry: Entry, in root: URL) throws {
        if entry.cbz == true {
            try verifyArchive(url(entry, in: root), size: entry.bytes, digest: entry.digest)
        } else { _ = try data(for: entry, in: root) }
    }

    static func verifyArchive(_ file: URL, size: Int, digest: String) throws {
        guard let identity = try? MediaFileIdentity(file), identity.size == size, try identity.digest(file) == digest else {
            throw DownloadStorageMigrationError.mediaChanged
        }
    }

    private static func checkMetadata(_ entry: Entry, against page: DownloadPage?) throws {
        if let page {
            guard page.size?.value == entry.bytes, page.contentDigest.map({ $0 == entry.digest }) != false else {
                throw DownloadStorageMigrationError.invalidMedia
            }
        }
    }

    static func url(_ entry: Entry, in root: URL) -> URL {
        root.appendingPathComponent(entry.jobID.uuidString).appendingPathComponent(entry.name)
    }

    static func data(for entry: Entry, in root: URL) throws -> Data {
        let data = try read(url(entry, in: root), limit: entry.bytes)
        guard data.count == entry.bytes, digest(data) == entry.digest else {
            throw DownloadStorageMigrationError.mediaChanged
        }
        return data
    }

    static func verify(_ manifest: Manifest, at root: URL, identity: DirectoryIdentity) throws {
        guard try DirectoryIdentity.inspect(root) == identity else { throw DownloadStorageMigrationError.mediaChanged }
        let grouped = Dictionary(grouping: manifest.entries, by: \.jobID)
        let files = FileManager.default
        let names = try files.contentsOfDirectory(atPath: root.path)
        guard Set(names) == Set(grouped.keys.map(\.uuidString)) else { throw DownloadStorageMigrationError.mediaChanged }
        for (id, entries) in grouped {
            let directory = root.appendingPathComponent(id.uuidString)
            guard try DirectoryIdentity.inspect(directory) != nil,
                  Set(try files.contentsOfDirectory(atPath: directory.path)) == Set(entries.map(\.name)) else {
                throw DownloadStorageMigrationError.mediaChanged
            }
            for entry in entries {
                try Task.checkCancellation()
                try withAutoreleasePool { try verifyFile(entry, in: root) }
            }
        }
    }

    static func itemExists(_ path: URL) throws -> Bool {
        var attributes = stat()
        if lstat(path.path, &attributes) == 0 { return true }
        if errno == ENOENT { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    static func publish(_ source: URL, to destination: URL, identity: DirectoryIdentity) throws {
        guard try DirectoryIdentity.inspect(source) == identity else {
            throw DownloadStorageMigrationError.mediaChanged
        }
        try moveWithoutReplacing(source, to: destination)
    }

    /// Preserve even an obstructing file or symlink without traversing it.
    static func moveWithoutReplacing(_ source: URL, to destination: URL) throws {
        guard let device = try DirectoryIdentity.inspect(source.deletingLastPathComponent())?.device,
              try DirectoryIdentity.inspect(destination.deletingLastPathComponent())?.device == device else {
            throw DownloadStorageMigrationError.differentVolume
        }
        #if canImport(Darwin)
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw DownloadStorageMigrationError.destinationExists }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        #else
        // The same-device precondition keeps Foundation on its rename path.
        try FileManager.default.moveItem(at: source, to: destination)
        #endif
    }

    static func read(_ file: URL, limit: Int) throws -> Data {
        let parent = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parent >= 0 else { throw DownloadStorageMigrationError.mediaChanged }
        defer { _ = close(parent) }
        let descriptor = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw DownloadStorageMigrationError.mediaChanged }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var statBuffer = stat()
        guard fstat(descriptor, &statBuffer) == 0, statBuffer.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              statBuffer.st_size > 0, statBuffer.st_size <= limit else {
            throw DownloadStorageMigrationError.invalidMedia
        }
        var result = Data()
        while result.count <= limit, let part = try handle.read(upToCount: limit + 1 - result.count), !part.isEmpty {
            result.append(part)
        }
        guard result.count == statBuffer.st_size else { throw DownloadStorageMigrationError.mediaChanged }
        return result
    }
}
