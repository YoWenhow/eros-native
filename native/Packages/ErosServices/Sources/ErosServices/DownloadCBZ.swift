import Foundation
import ErosCore
import ErosPersistence
import ZIPFoundation
import Synchronization
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct MediaFileIdentity: Codable, Equatable, Sendable {
    let device: UInt64, inode: UInt64
    let size: Int
    let modified: Int64, nanoseconds: Int64
    let changed: Int64, changeNanos: Int64
    init(_ url: URL) throws {
        guard url.standardizedFileURL.resolvingSymlinksInPath().path == url.standardizedFileURL.path else { throw AppError.accessDenied }
        var item = stat()
        guard lstat(url.path, &item) == 0, item.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              item.st_nlink == 1, item.st_size > 0 else { throw AppError.notFound }
        device = UInt64(truncatingIfNeeded: item.st_dev)
        inode = UInt64(truncatingIfNeeded: item.st_ino)
        size = Int(item.st_size)
        #if canImport(Darwin)
        let m = item.st_mtimespec, c = item.st_ctimespec
        #else
        let m = item.st_mtim, c = item.st_ctim
        #endif
        modified = Int64(m.tv_sec); nanoseconds = Int64(m.tv_nsec)
        changed = Int64(c.tv_sec); changeNanos = Int64(c.tv_nsec)
    }
    func sameFile(_ value: Self) -> Bool {
        device == value.device && inode == value.inode && modified == value.modified &&
            nanoseconds == value.nanoseconds && size == value.size
    }

    func digest(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw AppError.notFound }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var file = stat()
        guard fstat(fd, &file) == 0, UInt64(truncatingIfNeeded: file.st_dev) == device,
              UInt64(truncatingIfNeeded: file.st_ino) == inode, file.st_size == size else { throw AppError.staleSession }
        #if canImport(CryptoKit)
        var hash = SHA256()
        #else
        var hash = StreamingSHA256()
        #endif
        var total = 0
        // Drain FileHandle's temporary buffers while streaming even a multi-GB archive.
        while let chunk = try DownloadStorageFiles.withAutoreleasePool({ try handle.read(upToCount: 512 * 1024) }),
              !chunk.isEmpty {
            try Task.checkCancellation()
            total += chunk.count
            guard total <= size else { throw AppError.staleSession }
            #if canImport(CryptoKit)
            hash.update(data: chunk)
            #else
            hash.update(chunk)
            #endif
        }
        guard total == size, try Self(url) == self else { throw AppError.staleSession }
        #if canImport(CryptoKit)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        return hash.finalized()
        #endif
    }
}

enum DownloadCBZ {
    static let filename = "pages.cbz"

    static func suffix(_ bytes: Data) throws -> String {
        if bytes.starts(with: [0xff,0xd8,0xff]) { return "jpg" }
        if bytes.starts(with: [137,80,78,71,13,10,26,10]) { return "png" }
        if bytes.starts(with: "GIF89a".utf8) || bytes.starts(with: "GIF87a".utf8) { return "gif" }
        if bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WEBP".utf8) { return "webp" }
        if bytes.dropFirst(4).starts(with: "ftypavif".utf8) || bytes.dropFirst(4).starts(with: "ftypavis".utf8) { return "avif" }
        throw AppError.unsupportedContent
    }

    static func write(to url: URL, count: Int, info: DownloadGalleryInfo,
                      read: (Int) throws -> Data) throws -> DownloadArchiveSeal {
        guard (1...100_000).contains(count), try !DownloadStorageFiles.itemExists(url) else { throw AppError.invalidInput }
        let xml = try ComicInfo.encode(info, count: count)
        do {
            let archive = try Archive(url: url, accessMode: .create)
            func add(_ data: Data, name: String) throws {
                try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                                     compressionMethod: .none) { offset, length in
                    try Task.checkCancellation()
                    return data.subdata(in: Int(offset)..<(Int(offset) + length))
                }
            }
            for index in 0..<count {
                try Task.checkCancellation()
                try DownloadStorageFiles.withAutoreleasePool {
                    let data = try read(index)
                    guard !data.isEmpty, data.count <= ImagePipeline.maximumBytes else { throw AppError.unsupportedContent }
                    try add(data, name: String(format: "%08d.", index + 1) + suffix(data))
                }
            }
            try add(xml, name: ComicInfo.name)
        }
        let identity = try MediaFileIdentity(url)
        let seal = try DownloadArchiveSeal(count: count, bytes: identity.size, digest: identity.digest(url))
        let index = try Index(url, seal: seal)
        guard try index.bytes(index.xml) == xml else { throw AppError.parseMismatch }
        return seal
    }

    // ZIPFoundation shares a seekable stream. Never let an entry or its archive escape the lock.
    private final class Index {
        let archive: Archive
        let identity: MediaFileIdentity
        let seal: DownloadArchiveSeal
        let pages: [Entry]
        let xml: Entry
        init(_ url: URL, seal: DownloadArchiveSeal) throws {
            let identity = try MediaFileIdentity(url)
            guard (1...100_000).contains(seal.count), identity.size == seal.bytes,
                  try identity.digest(url) == seal.digest else { throw AppError.parseMismatch }
            let archive = try Archive(url: url, accessMode: .read)
            var entries: [Entry] = []
            var metadata: Entry?
            for entry in archive {
                try Task.checkCancellation()
                guard entry.type == .file, !entry.isCompressed, entry.uncompressedSize > 0,
                      entry.uncompressedSize == entry.compressedSize, metadata == nil else { throw AppError.parseMismatch }
                if entry.path == ComicInfo.name {
                    guard entries.count == seal.count, entry.uncompressedSize <= ComicInfo.limit else { throw AppError.parseMismatch }
                    metadata = entry
                } else {
                    let ext = (entry.path as NSString).pathExtension
                    guard entries.count < seal.count, entry.uncompressedSize <= ImagePipeline.maximumBytes,
                          ["jpg","png","gif","webp","avif"].contains(ext),
                          entry.path == String(format: "%08d.", entries.count + 1) + ext else { throw AppError.parseMismatch }
                    entries.append(entry)
                }
            }
            guard let metadata, try identity == MediaFileIdentity(url) else { throw AppError.parseMismatch }
            self.archive = archive; self.seal = seal; self.identity = identity
            pages = entries; xml = metadata
            try ComicInfo.validate(bytes(metadata), count: seal.count)
        }
        func bytes(_ entry: Entry) throws -> Data {
            var data = Data()
            let crc = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard data.count + chunk.count <= entry.uncompressedSize else { throw AppError.parseMismatch }
                data.append(chunk)
            }
            guard crc == entry.checksum, data.count == entry.uncompressedSize else { throw AppError.parseMismatch }
            return data
        }
    }

    // Keep a slow cold open or a verification pass from blocking unrelated books.
    private final class Slot: Sendable {
        let current = Mutex<Index?>(nil)
    }
    private struct Cache {
        var books: [URL: Slot] = [:]
        var builds = 0
    }
    private static let cache = Mutex(Cache())
    static func evict(_ url: URL) { cache.withLock { $0.books[url] = nil } }
    static var indexBuilds: Int { cache.withLock { $0.builds } }
    static func read(_ url: URL, seal: DownloadArchiveSeal, page: Int) throws -> Data {
        try Task.checkCancellation()
        guard page >= 0, page < seal.count else { throw AppError.invalidInput }
        let slot = cache.withLock { state -> Slot in
            if let old = state.books[url] { return old }
            if state.books.count >= 3, let first = state.books.keys.first { state.books[first] = nil }
            let slot = Slot()
            state.books[url] = slot
            return slot
        }
        return try slot.current.withLock { current in
            try Task.checkCancellation()
            let index: Index
            if let old = current, old.seal == seal, try old.identity == MediaFileIdentity(url) {
                index = old
            } else {
                current = nil
                index = try Index(url, seal: seal)
                current = index
                cache.withLock { $0.builds += 1 }
            }
            let entry = index.pages[page]
            let data = try index.bytes(entry)
            guard try entry.path.hasSuffix("." + suffix(data)), try MediaFileIdentity(url) == index.identity else {
                current = nil
                throw AppError.parseMismatch
            }
            return data
        }
    }
}
