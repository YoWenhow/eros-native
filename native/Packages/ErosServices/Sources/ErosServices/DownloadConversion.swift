import Foundation
import ErosCore
import ErosPersistence
import Synchronization
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum DownloadFormatPreference {
    public static let key = "downloads.newJobs.storeCBZ"
    static var packing: Bool { UserDefaults.standard.bool(forKey: key) }
}

public struct DownloadConversionPreview: Sendable {
    public let packed: Bool
    public let pending: Bool?
    public let requiredSpace: Int64
    public let busy: Bool
}

public enum DownloadConversionIssue: Error, Equatable, Sendable {
    case unfinished, sameFormat, busy, space, damaged, otherDirection, changed
}

/// The private row is the commit point. Paths are derived only from validated identifiers.
struct DownloadConversion: Sendable {
    typealias Files = DownloadStorageFiles
    typealias Issue = DownloadConversionIssue
    enum Checkpoint: CaseIterable, Sendable { case writing, verified, publishing, published, switched, readBack, cleaning, cleaned }
    private enum Phase: Codable { case building, ready, switched, cleaning }
    private struct Operation: Codable {
        let id: UUID
        let generation: UInt64
        let directory: Files.DirectoryIdentity
        let stage: Files.DirectoryIdentity
        let packing: Bool
        let original: DownloadArchiveSeal?
        let sources: [MediaFileIdentity]
        let digests: [String]
        var target: DownloadArchiveSeal?
        var outputs: [MediaFileIdentity] = []
        var phase: Phase = .building
    }

    private static let active = Mutex<Set<UUID>>([])
    let database: SQLiteDatabase
    let root: URL
    let publicRoot: PublicDownloadRoot?
    let validate: DownloadCoordinator.Validator
    let check: @Sendable () async throws -> Void
    var scratchRoot = FileManager.default.temporaryDirectory
    var available: @Sendable (URL) throws -> Int64 = { url in
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }
    var fault: @Sendable (Checkpoint) throws -> Void = { _ in }

    static func requiredBytes(_ snapshot: DownloadSnapshot) -> Int64 {
        requiredBytes(count: snapshot.pages.count,
                      bytes: snapshot.pages.reduce(0) { $0 + Int64(min(ImagePipeline.maximumBytes, $1.size?.value ?? 0)) })
    }

    static func requiredBytes(count: Int, bytes: Int64) -> Int64 {
        Int64(16 * 1024 * 1024 + ComicInfo.limit) + Int64(count) * 4096 + bytes
    }

    static func pendingDirection(_ state: DownloadMediaState) throws -> Bool? {
        try state.journal.map { try JSONDecoder().decode(Operation.self, from: $0).packing }
    }

    @concurrent
    func convert(_ book: DownloadSnapshot, info: DownloadGalleryInfo, packing: Bool) async throws {
        let job = book.job, owner = job.scope.accountID, id = job.id
        guard job.state == .completed, (1...100_000).contains(book.pages.count) else { throw Issue.unfinished }
        guard Self.active.withLock({ $0.insert(id).inserted }) else { throw Issue.busy }
        defer { _ = Self.active.withLock { $0.remove(id) } }
        let dir = root.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(id.uuidString)
        try await check()
        try publicRoot?.check()
        guard let directory = try Files.DirectoryIdentity.inspect(dir) else { throw Issue.damaged }
        let digests = try book.pages.enumerated().map { index, page -> String in
            guard index == page.index.value, page.state == .completed || page.state == .skipped,
                  page.relativePath?.value == "\(id.uuidString)/\(index).img",
                  let size = page.size?.value, (1...ImagePipeline.maximumBytes).contains(size),
                  let digest = page.contentDigest ?? publicRoot?.digest(for: page) else { throw Issue.damaged }
            return digest
        }
        func inspect() throws {
            try Task.checkCancellation()
            try publicRoot?.check()
            guard try Files.DirectoryIdentity.inspect(dir) == directory else { throw Issue.changed }
        }
        func receipt() throws {
            guard job.sourceKind == .archive else { return }
            let data = try Files.read(dir.appendingPathComponent("receipt.json"), limit: ArchiveFileInstaller.maximumReceiptBytes)
            try publicRoot?.checkReceipt(data, job: id)
            let value = try JSONDecoder().decode(ArchiveFileInstaller.Receipt.self, from: data)
            guard value.version == 1, value.jobID == id, value.digests == digests,
                  value.sizes == book.pages.compactMap({ $0.size?.value }) else { throw Issue.damaged }
        }
        func verify(_ data: Data, _ index: Int) throws {
            guard data.count == book.pages[index].size?.value, Files.digest(data) == digests[index] else { throw Issue.damaged }
            try validate(data)
        }
        let loose = book.pages.indices.map { "\($0).img" }
        let sourceNames = packing ? loose : [DownloadCBZ.filename]
        let outputNames = packing ? [DownloadCBZ.filename] : loose
        func identities(_ names: [String], in folder: URL) throws -> [MediaFileIdentity] {
            try names.map { try MediaFileIdentity(folder.appendingPathComponent($0)) }
        }
        // Publishing a staged directory can change a child's ctime without writing its
        // contents. Never accept a different inode. Reauthenticate metadata-only changes
        // against the journal's content digest before touching either copy.
        func matches(_ file: URL, _ pin: MediaFileIdentity, _ digest: String?) throws -> Bool {
            let current = try MediaFileIdentity(file)
            if current == pin { return true }
            guard current.sameFile(pin), let digest else { return false }
            return try current.digest(file) == digest
        }
        func sameSources(_ pins: [MediaFileIdentity], _ archive: DownloadArchiveSeal?) throws -> Bool {
            guard sourceNames.count == pins.count else { return false }
            for (i, name) in sourceNames.enumerated() {
                let expected = packing ? digests[i] : archive?.digest
                guard try matches(dir.appendingPathComponent(name), pins[i], expected) else { return false }
            }
            return true
        }
        func read(_ folder: URL, _ seal: DownloadArchiveSeal?, _ i: Int) throws -> Data {
            try inspect()
            let data: Data
            if let seal {
                data = try DownloadCBZ.read(folder.appendingPathComponent(DownloadCBZ.filename), seal: seal, page: i)
            } else {
                data = try Files.read(folder.appendingPathComponent(loose[i]), limit: book.pages[i].size?.value ?? 0)
            }
            try verify(data, i)
            return data
        }
        func verifyAll(_ folder: URL, _ seal: DownloadArchiveSeal?) async throws {
            for i in book.pages.indices {
                if i.isMultiple(of: 8) { try await check() }
                // ImageIO and Foundation temporaries must not span an entire validation pass.
                try Files.withAutoreleasePool {
                    _ = try read(folder, seal, i)
                }
            }
        }
        func checkpoint(_ state: DownloadMediaState) async throws {
            try await check()
            guard try await database.download(jobID: id, scope: job.scope) == book,
                  try await database.mediaState(id, owner: owner) == state else { throw Issue.changed }
            try await check()
            try inspect()
            try receipt()
        }
        func save(_ operation: Operation?, archive: DownloadArchiveSeal?, expected: DownloadMediaState) async throws -> DownloadMediaState {
            let next = try DownloadMediaState(revision: UUID(), archive: archive,
                journal: operation.map { try JSONEncoder().encode($0) })
            try await check()
            try inspect()
            try await database.switchMedia(book, expected: expected, to: next)
            return next
        }
        func temporary(_ token: UUID) -> URL { dir.appendingPathComponent(".conversion-\(token.uuidString)") }
        // An incomplete write lives in private scratch. Its journal can outlive the process.
        func scratch(_ token: UUID) -> URL {
            scratchRoot.standardizedFileURL.resolvingSymlinksInPath()
                .appendingPathComponent("Ehako-conversion-" + token.uuidString)
        }
        // Only the private building stage is disposable. Never walk a directory or follow
        // a replacement link, and never touch a published file or a verified recovery copy.
        func discardUnpublished(_ stage: URL, pin: Files.DirectoryIdentity) {
            let fd = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { return }
            defer { _ = close(fd) }
            guard Files.DirectoryIdentity.inspect(descriptor: fd) == pin else { return }
            for name in outputNames {
                var item = stat()
                guard fstatat(fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0,
                      item.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), item.st_nlink == 1 else { continue }
                _ = unlinkat(fd, name, 0)
            }
            if (try? Files.DirectoryIdentity.inspect(stage)) == pin { _ = rmdir(stage.path) }
        }
        var state = try await database.mediaState(id, owner: owner)
        try await checkpoint(state)
        var op: Operation
        let previous = try state.journal.map { try JSONDecoder().decode(Operation.self, from: $0) }
        if let previous {
            guard previous.packing == packing else { throw Issue.otherDirection }
            guard previous.generation == job.generation, previous.digests == digests, previous.directory == directory,
                  previous.sources.count == sourceNames.count, previous.phase == .building || previous.outputs.count == outputNames.count,
                  state.archive == (previous.phase == .switched || previous.phase == .cleaning ? previous.target : previous.original)
            else { throw Issue.changed }
        } else if packing == (state.archive != nil) { throw Issue.sameFormat }

        // A removed, damaged target may be rebuilt only if there is no published output
        // left and all original files can still be authenticated.
        let republish = try previous.map { saved in
            guard saved.phase == .ready else { return false }
            return try outputNames.allSatisfy { name in
                try !Files.itemExists(dir.appendingPathComponent(name)) &&
                    !Files.itemExists(temporary(saved.id).appendingPathComponent(name)) &&
                    !Files.itemExists(scratch(saved.id).appendingPathComponent(name))
            }
        } ?? false
        if let previous, previous.phase != .building, !republish {
            op = previous
        } else {
            let sources = try identities(sourceNames, in: dir)
            if let previous {
                guard try sameSources(previous.sources, previous.original) else { throw Issue.changed }
            }
            for name in outputNames where try Files.itemExists(dir.appendingPathComponent(name)) { throw Issue.changed }
            try await verifyAll(dir, state.archive)
            if let previous, previous.phase == .building {
                try await checkpoint(state)
                discardUnpublished(scratch(previous.id), pin: previous.stage)
            }
            guard try available(dir) >= Self.requiredBytes(book) else { throw Issue.space }
            try await checkpoint(state)
            let token = UUID(), stage = scratch(token)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            guard let pin = try Files.DirectoryIdentity.inspect(stage) else { throw Issue.changed }
            var building = true
            defer {
                DownloadCBZ.evict(stage.appendingPathComponent(DownloadCBZ.filename))
                if building { discardUnpublished(stage, pin: pin) }
            }
            op = Operation(id: token, generation: job.generation, directory: directory, stage: pin, packing: packing,
                           original: state.archive, sources: sources, digests: digests)
            state = try await save(op, archive: op.original, expected: state)
            func flush(_ file: URL) throws {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.synchronize()
            }
            if packing {
                let target = stage.appendingPathComponent(DownloadCBZ.filename)
                op.target = try DownloadCBZ.write(to: target, count: book.pages.count, info: info) { i in
                    try fault(.writing)
                    return try read(dir, nil, i)
                }
                try flush(target)
            } else {
                for i in book.pages.indices {
                    try await check()
                    try Files.withAutoreleasePool {
                        try fault(.writing)
                        guard try Files.DirectoryIdentity.inspect(stage) == pin else { throw Issue.changed }
                        let data = try read(dir, op.original, i)
                        let target = stage.appendingPathComponent(loose[i])
                        try data.write(to: target, options: .withoutOverwriting)
                        try flush(target)
                    }
                }
            }
            try await verifyAll(stage, op.target)
            op.outputs = try identities(outputNames, in: stage)
            op.phase = .ready
            state = try await save(op, archive: op.original, expected: state)
            building = false
            try fault(.verified)
        }

        let stage = temporary(op.id)
        func confirmStage() throws {
            try inspect()
            guard try Files.DirectoryIdentity.inspect(stage) == op.stage else { throw Issue.changed }
        }
        func sameOutput(_ i: Int, in folder: URL) throws -> Bool {
            let expected = packing ? op.target?.digest : digests[i]
            return try matches(folder.appendingPathComponent(outputNames[i]), op.outputs[i], expected)
        }
        func confirmOutputs() throws {
            for i in outputNames.indices {
                guard try sameOutput(i, in: dir) else { throw Issue.changed }
            }
        }
        func untouched() async throws {
            guard try sameSources(op.sources, op.original) else { throw Issue.changed }
            try await verifyAll(dir, op.original)
            try await checkpoint(state)
            guard try sameSources(op.sources, op.original) else { throw Issue.changed }
        }
        if op.phase == .ready {
            try await untouched()
            if try !Files.itemExists(stage) {
                let partial = scratch(op.id)
                guard try Files.DirectoryIdentity.inspect(partial) == op.stage else { throw Issue.changed }
                try Files.publish(partial, to: stage, identity: op.stage)
            }
            for (i, name) in outputNames.enumerated() {
                try await check()
                try confirmStage()
                let from = stage.appendingPathComponent(name), to = dir.appendingPathComponent(name)
                if try Files.itemExists(from) {
                    guard try sameOutput(i, in: stage) else { throw Issue.changed }
                    try Files.moveWithoutReplacing(from, to: to)
                }
                guard try op.outputs[i].sameFile(MediaFileIdentity(to)) else { throw Issue.changed }
                try fault(.publishing)
            }
            try fault(.published)
            try await verifyAll(dir, op.target)
            try await untouched()
            op.outputs = try identities(outputNames, in: dir)
            op.phase = .switched
            state = try await save(op, archive: op.target, expected: state)
            try fault(.switched)
        }
        do {
            try await checkpoint(state)
            for (i, page) in book.pages.enumerated() {
                try await check()
                guard let data = try await DownloadMediaReader.bytes(page, root: root, publicRoot: publicRoot,
                        database: database, owner: owner) else { throw Issue.damaged }
                try Files.withAutoreleasePool { try verify(data, i) }
            }
            try confirmOutputs()
        } catch {
            if op.phase == .switched {
                try await untouched()
                op.phase = .ready
                _ = try await save(op, archive: op.original, expected: state)
            }
            throw error
        }
        try fault(.readBack)
        guard DownloadMediaReader.idle(id) else { throw Issue.busy }
        if op.phase == .switched {
            try await untouched()
            op.phase = .cleaning
            state = try await save(op, archive: op.target, expected: state)
        }
        try await checkpoint(state)
        if !packing { DownloadCBZ.evict(dir.appendingPathComponent(DownloadCBZ.filename)) }
        for (i, name) in sourceNames.enumerated() {
            try await check()
            try confirmStage()
            let targetIndex = packing ? 0 : i
            guard try sameOutput(targetIndex, in: dir),
                  try await database.mediaState(id, owner: owner, includingJournal: false).revision == state.revision else {
                throw Issue.changed
            }
            let source = dir.appendingPathComponent(name), retired = stage.appendingPathComponent("old-\(name)")
            let expected = packing ? digests[i] : op.original?.digest
            if try Files.itemExists(source) {
                let current = try MediaFileIdentity(source)
                guard current.sameFile(op.sources[i]), try current.digest(source) == expected else { throw Issue.changed }
                try confirmStage()
                try Files.moveWithoutReplacing(source, to: retired)
            }
            if try Files.itemExists(retired) {
                let pin = try MediaFileIdentity(retired)
                guard pin.sameFile(op.sources[i]), try pin.digest(retired) == expected else { throw Issue.changed }
                try confirmStage()
                try await check()
                guard try await database.storedDownloadJob(jobID: id, account: owner) == job,
                      try await database.mediaState(id, owner: owner, includingJournal: false).revision == state.revision
                else { throw Issue.changed }
                try confirmStage()
                if packing {
                    guard try sameOutput(0, in: dir) else { throw Issue.changed }
                } else {
                    try confirmOutputs()
                }
                guard try pin == MediaFileIdentity(retired), unlink(retired.path) == 0 else { throw Issue.changed }
            }
            try fault(.cleaning)
        }
        try fault(.cleaned)
        try await checkpoint(state)
        _ = try await save(nil, archive: op.target, expected: state)
        if (try? Files.DirectoryIdentity.inspect(stage)) == op.stage { _ = rmdir(stage.path) }
    }
}
