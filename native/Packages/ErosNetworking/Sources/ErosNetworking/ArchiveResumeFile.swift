import Foundation
import Synchronization
import ErosCore
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The operation survives pauses. The storage scope remains that of the original download.
public struct ArchiveResumeContext: Sendable {
    let job: DownloadJob
    let operationID: UUID
    let check: @Sendable () throws -> Void
    public init(job: DownloadJob, operationID: UUID, check: @escaping @Sendable () throws -> Void = {}) {
        self.job = job
        self.operationID = operationID
        self.check = check
    }
}

struct ArchiveChunkHash {
    #if canImport(CryptoKit)
    private var hash = CryptoKit.SHA256()
    mutating func update(_ data: Data) { hash.update(data: data) }
    func digest() -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
    #else
    private var hash = StreamingSHA256()
    mutating func update(_ data: Data) { hash.update(data) }
    func digest() -> String { hash.finalized() }
    #endif
}

/// Only synchronized ranges are durable. Never infer coverage from a sparse file's length.
final class ArchiveResumeFile: Sendable {
    struct Identity: Codable, Equatable {
        let scope: StorageScope
        let gallery: GalleryID
        let source: DownloadSourceKind
        let variant: DownloadVariant
        let job: UUID
        let operation: UUID
        let resource: String
    }

    struct Segment: Codable {
        let start: Int64
        let end: Int64   // exclusive
        let digest: String
    }

    struct Record: Codable {
        let version: Int
        let identity: Identity
        let generation: UInt64
        let total: Int64
        let etag: String
        var segments: [Segment]

        var received: Int64 { segments.reduce(0) { $0 + ($1.end - $1.start) } }
        var gaps: [Range<Int64>] {
            var cursor: Int64 = 0
            var result: [Range<Int64>] = []
            for segment in segments {
                if cursor < segment.start { result.append(cursor..<segment.start) }
                cursor = segment.end
            }
            if cursor < total { result.append(cursor..<total) }
            return result
        }
    }

    let url: URL
    private let metadata: URL
    private let context: ArchiveResumeContext
    private let identity: Identity
    private let handle: FileHandle
    private let state = Mutex<Record?>(nil)
    var record: Record? { state.withLock { $0 } }

    static func strongTag(_ value: String?) -> String? {
        guard let value, (2...1024).contains(value.utf8.count),
              value.first == "\"", value.last == "\"",
              value.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) }) else { return nil }
        return value
    }

    init(directory: URL, prepared: PreparedArchive, context: ArchiveResumeContext, maximum: UInt64) throws {
        let job = context.job
        guard job.sourceKind == .archive, job.reference.key.galleryID == prepared.address.gallery,
              directory.lastPathComponent == job.id.uuidString else { throw AppError.scopeMismatch }
        try context.check()
        var hash = StreamingSHA256()
        hash.update(Data(prepared.downloadURL.absoluteString.utf8))
        identity = Identity(scope: job.scope, gallery: prepared.address.gallery, source: job.sourceKind,
                            variant: job.variant, job: job.id, operation: context.operationID, resource: hash.finalized())
        self.context = context
        url = directory.appendingPathComponent("payload.partial")
        metadata = directory.appendingPathComponent("resume.json")
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw errno == ENOSPC ? AppError.storageFull : AppError.accessDenied }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AppError.accessDenied }
        let size = try checkedSize()
        if let stored = try restore(size: size, maximum: maximum) {
            state.withLock { $0 = stored }
        } else {
            try reset()
        }
    }

    @discardableResult
    private func checkedSize() throws -> Int64 {
        try context.check()
        var actual = stat(), path = stat()
        guard fstat(handle.fileDescriptor, &actual) == 0, lstat(url.path, &path) == 0,
              actual.st_nlink == 1, (actual.st_mode & S_IFMT) == S_IFREG,
              path.st_dev == actual.st_dev, path.st_ino == actual.st_ino,
              (path.st_mode & S_IFMT) == S_IFREG else { throw AppError.accessDenied }
        return Int64(actual.st_size)
    }

    private func restore(size: Int64, maximum: UInt64) throws -> Record? {
        let fd = open(metadata.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw AppError.accessDenied
        }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw AppError.accessDenied
        }
        guard info.st_size <= 2_097_152, let data = try input.read(upToCount: 2_097_153),
              let value = try? JSONDecoder().decode(Record.self, from: data),
              value.version == 1,
              value.total >= 22, UInt64(value.total) <= maximum, size <= value.total,
              Self.strongTag(value.etag) != nil, !value.segments.isEmpty, value.segments.count <= 16384 else { return nil }
        guard value.generation <= context.job.generation else { throw AppError.staleSession }
        guard value.identity.job == identity.job, value.identity.scope == identity.scope,
              value.identity.gallery == identity.gallery, value.identity.variant == identity.variant,
              value.identity.source == identity.source else { throw AppError.scopeMismatch }
        guard value.identity == identity else { return nil }
        var cursor: Int64 = 0
        for part in value.segments {
            guard part.start >= cursor, part.end > part.start, part.end <= size else { return nil }
            try handle.seek(toOffset: UInt64(part.start))
            var hash = ArchiveChunkHash()
            var left = part.end - part.start
            while left > 0 {
                try Task.checkCancellation()
                try context.check()
                guard let bytes = try handle.read(upToCount: Int(min(left, 262144))), !bytes.isEmpty else { return nil }
                hash.update(bytes)
                left -= Int64(bytes.count)
            }
            guard hash.digest() == part.digest else { return nil }
            cursor = part.end
        }
        return Record(version: 1, identity: identity, generation: context.job.generation,
                      total: value.total, etag: value.etag, segments: value.segments)
    }

    func reset() throws {
        try state.withLock { current in
            try checkedSize()
            if unlink(metadata.path) != 0 && errno != ENOENT { throw AppError.accessDenied }
            try handle.truncate(atOffset: 0)
            current = nil
        }
    }

    func write(_ data: Data, at offset: Int64) throws {
        try state.withLock { _ in
            try context.check()
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
        }
    }

    func commit(_ segment: Segment, total: Int64, etag: String) throws {
        try state.withLock { current in
            var value = current ?? Record(version: 1, identity: identity, generation: context.job.generation,
                                          total: total, etag: etag, segments: [])
            guard value.total == total, value.etag == etag, segment.start >= 0,
                  segment.start < segment.end, segment.end <= total, segment.end <= (try checkedSize()),
                  value.segments.count < 16384,
                  value.segments.allSatisfy({ $0.end <= segment.start || $0.start >= segment.end }) else {
                throw ArchiveFileTransportError.invalidResponse
            }
            value.segments.append(segment)
            value.segments.sort { $0.start < $1.start }
            try handle.synchronize()
            try checkedSize()
            try JSONEncoder().encode(value).write(to: metadata, options: .atomic)
            current = value
        }
    }

    func finish(size: Int64, destination: URL) throws {
        try state.withLock { value in
            guard try checkedSize() == size, value == nil || (value?.total == size && value?.gaps.isEmpty == true)
            else { throw ArchiveFileTransportError.invalidResponse }
            try handle.synchronize()
            try Task.checkCancellation()
            try checkedSize()
            try FileManager.default.moveItem(at: url, to: destination)
            // The ZIP is a complete checkpoint even if the process stops before sidecar removal.
            _ = unlink(metadata.path)
        }
    }
}

