import ErosCore
import ErosPersistence
import Foundation

/// Sources remain available throughout a shared-root migration or repair.
/// Journal entries use relative locations so they survive a container move.
enum SharedDownloadSource: Codable, Equatable, Hashable {
    case original
    case recovery(UUID)
    case displaced(UUID)

    func directory(in layout: StorageLayout) -> URL {
        switch self {
        case .original: layout.downloadRoot(.original)
        case .recovery(let id): layout.downloadRoot(.recovery(id))
        case .displaced(let id): layout.recoveryWorkspace(id).appendingPathComponent("PreviousSharedDownloads")
        }
    }
}

struct SharedDownloadSources {
    let layout: StorageLayout
    let workspace: URL
    let validate: ArchiveFileInstaller.ImageValidator

    var receipts: URL { workspace.appendingPathComponent("RecoveredReceipts") }

    func preserveDestination() throws {
        let files = FileManager.default
        if try !DownloadStorageFiles.itemExists(layout.documents) {
            try files.createDirectory(at: layout.documents, withIntermediateDirectories: false)
        }
        try StorageLayout.requireDirectory(layout.documents)
        let parent = layout.publicLibrary
        if try DownloadStorageFiles.itemExists(parent), try !isDirectory(parent) {
            try DownloadStorageFiles.moveWithoutReplacing(parent, to: workspace.appendingPathComponent("PreviousSharedLibrary"))
        }
        if try !DownloadStorageFiles.itemExists(parent) {
            try files.createDirectory(at: parent, withIntermediateDirectories: false)
        }
        try StorageLayout.requireDirectory(parent)
        if try DownloadStorageFiles.itemExists(layout.documentsDownloads) {
            try DownloadStorageFiles.moveWithoutReplacing(layout.documentsDownloads,
                to: workspace.appendingPathComponent("PreviousSharedDownloads"))
        }
    }

    func discover(primary: SharedDownloadSource?, id: UUID) throws -> [SharedDownloadSource] {
        let directories = try FileManager.default.contentsOfDirectory(at: layout.recoveryDirectory, includingPropertiesForKeys: nil)
        let older = directories.compactMap { UUID(uuidString: $0.lastPathComponent) }.sorted { $0.uuidString < $1.uuidString }
        var ordered = [SharedDownloadSource.displaced(id), .original]
        if let primary { ordered.insert(primary, at: 0) }
        for previous in older where previous != id {
            ordered.append(.recovery(previous))
            ordered.append(.displaced(previous))
        }
        var seen: Set<SharedDownloadSource> = []
        return try ordered.filter { source in
            guard seen.insert(source).inserted else { return false }
            return try directory(source) != nil
        }
    }

    func directory(_ source: SharedDownloadSource) throws -> URL? {
        let url = source.directory(in: layout)
        guard try isDirectory(url.deletingLastPathComponent()), try isDirectory(url) else { return nil }
        return url
    }

    /// An occupied path stays in the preserved source. Only a page tied to a
    /// current job and verified by its digest (or its active legacy source)
    /// can enter the new shared library.
    func inventory(sources: [SharedDownloadSource], primary: SharedDownloadSource?,
                   snapshot: DownloadStorageSnapshot, prior: DownloadStorageFiles.Manifest?) throws -> DownloadStorageFiles.Manifest {
        let roots = try sources.compactMap { source in try directory(source).map { (url: $0, trusted: source == primary) } }
        let oldEntries = Dictionary(grouping: prior?.entries ?? [], by: \.jobID)
        var entries: [DownloadStorageFiles.Entry] = []
        var missing = 0
        for job in snapshot.jobs {
            try Task.checkCancellation()
            let directories = try roots.compactMap { root -> JobSource? in
                let url = root.url.appendingPathComponent(job.id.uuidString)
                return try isDirectory(url) ? JobSource(url: url, trusted: root.trusted) : nil
            }
            guard !job.converting else { throw DownloadStorageMigrationError.mediaChanged }
            if let seal = job.archive {
                var found = false
                for source in directories {
                    guard let packed = try? DownloadStorageFiles(validate: validate).packedEntries(
                        job, seal: seal, directory: source.url, publicRoot: nil) else { continue }
                    entries += packed
                    if let digest = job.galleryInfoDigest,
                       let data = try? DownloadStorageFiles.read(source.url.appendingPathComponent(DownloadGalleryInfo.fileName),
                                                                 limit: DownloadGalleryInfo.maximumBytes),
                       DownloadStorageFiles.digest(data) == digest {
                        entries.append(.init(jobID: job.id, index: nil, bytes: data.count, digest: digest, galleryInfo: true))
                    }
                    found = true
                    break
                }
                try Task.checkCancellation()
                guard found else { throw DownloadStorageMigrationError.invalidMedia }
                continue
            }
            let old = oldEntries[job.id] ?? []
            let oldPages = Dictionary(uniqueKeysWithValues: old.compactMap { entry in entry.index.map { ($0, entry) } })
            let receipt = job.sourceKind == .archive
                ? try archiveReceipt(job: job, directories: directories, prior: old.first { $0.index == nil && $0.cbz != true && $0.galleryInfo != true })
                : nil
            var indices = Set(job.publishedPages.keys)
            if receipt != nil {
                indices.formUnion(0..<job.pageCount)
            } else if job.sourceKind == .pages, let active = directories.first(where: \.trusted) {
                for name in try FileManager.default.contentsOfDirectory(atPath: active.url.path) where name.hasSuffix(".img") {
                    guard let index = Int(name.dropLast(4)), (0..<job.pageCount).contains(index), name == "\(index).img" else { continue }
                    indices.insert(index)
                }
            }
            var pages: [DownloadStorageFiles.Entry] = []
            for index in indices.sorted() {
                try DownloadStorageFiles.withAutoreleasePool {
                    try Task.checkCancellation()
                    let page = job.publishedPages[index]
                    if let page {
                        guard page.relativePath?.value == "\(job.id.uuidString)/\(index).img",
                              let size = page.size?.value, size > 0, size <= ImagePipeline.maximumBytes else {
                            throw DownloadStorageMigrationError.invalidMedia
                        }
                    }
                    let size = page?.size?.value ?? receipt?.value.sizes[index]
                    let previous = oldPages[index]
                    let digest = page?.contentDigest ?? (previous?.bytes == size ? previous?.digest : nil) ?? receipt?.value.digests[index]
                    var found: DownloadStorageFiles.Entry?
                    var invalidActiveFile = false
                    for source in directories where source.trusted || digest != nil {
                        let file = source.url.appendingPathComponent("\(index).img")
                        guard try DownloadStorageFiles.itemExists(file) else { continue }
                        if let bytes = try readable(file, limit: size ?? ImagePipeline.maximumBytes),
                           size == nil || bytes.count == size {
                            let hash = DownloadStorageFiles.digest(bytes)
                            if digest == nil || digest == hash {
                                do {
                                    try validate(bytes)
                                    found = .init(jobID: job.id, index: index, bytes: bytes.count, digest: hash)
                                    break
                                } catch is CancellationError { throw CancellationError() }
                                catch { /* Preserve invalid data in its source. */ }
                            }
                        }
                        invalidActiveFile = invalidActiveFile || source.trusted
                    }
                    if let found {
                        pages.append(found)
                    } else {
                        if invalidActiveFile { throw DownloadStorageMigrationError.invalidMedia }
                        if page != nil { missing += 1 }
                    }
                }
            }
            entries += pages
            if job.sourceKind == .archive, pages.count == job.pageCount, !pages.isEmpty {
                let expected = ArchiveFileInstaller.Receipt(version: 1, jobID: job.id,
                    sizes: pages.map(\.bytes), digests: pages.map(\.digest))
                let bytes = try receipt.flatMap { $0.value == expected ? $0.bytes : nil }
                    ?? StorageDocuments.encode(expected)
                let directory = receipts.appendingPathComponent(job.id.uuidString)
                try StorageLayout.createPrivateDirectory(directory)
                try StorageDocuments.write(bytes, to: directory.appendingPathComponent("receipt.json"), atomic: true)
                entries.append(.init(jobID: job.id, index: nil, bytes: bytes.count, digest: DownloadStorageFiles.digest(bytes)))
            }
        }
        return .init(entries: entries, missingPages: missing)
    }

    private struct JobSource {
        let url: URL
        let trusted: Bool
    }

    private func archiveReceipt(job: DownloadStorageSnapshot.Job, directories: [JobSource],
                                prior: DownloadStorageFiles.Entry?) throws
        -> (value: ArchiveFileInstaller.Receipt, bytes: Data)? {
        let privateRecord = layout.controlDirectory.appendingPathComponent("public-archive-\(job.id.uuidString).json")
        let saved = try layout.storageControl.read(privateRecord)
        // The private receipt precedes publication and survives an interrupted SQLite commit.
        let candidates = try directories.compactMap { source -> (Data, Bool)? in
            let url = source.url.appendingPathComponent("receipt.json")
            return try readable(url, limit: ArchiveFileInstaller.maximumReceiptBytes).map { ($0, source.trusted) }
        } + (saved.map { [($0, true)] } ?? [])
        for (bytes, trusted) in candidates {
            guard let value = try? JSONDecoder().decode(ArchiveFileInstaller.Receipt.self, from: bytes),
                  value.version == 1, value.jobID == job.id, value.sizes.count == job.pageCount,
                  value.digests.count == job.pageCount, value.sizes.allSatisfy({ $0 > 0 && $0 <= ImagePipeline.maximumBytes }),
                  trusted || bytes == saved || (prior?.bytes == bytes.count && prior?.digest == DownloadStorageFiles.digest(bytes)),
                  job.publishedPages.allSatisfy({ index, page in
                      page.size?.value == value.sizes[index] && (page.contentDigest.map { $0 == value.digests[index] } ?? true)
                  }) else { continue }
            return (value, bytes)
        }
        return nil
    }

    private func readable(_ url: URL, limit: Int) throws -> Data? {
        guard try DownloadStorageFiles.itemExists(url) else { return nil }
        do {
            return try DownloadStorageFiles.read(url, limit: limit)
        } catch DownloadStorageMigrationError.invalidMedia, DownloadStorageMigrationError.mediaChanged {
            return nil
        }
    }

    private func isDirectory(_ url: URL) throws -> Bool {
        do {
            return try DownloadStorageFiles.DirectoryIdentity.inspect(url) != nil
        } catch DownloadStorageMigrationError.invalidMedia {
            return false
        }
    }
}
