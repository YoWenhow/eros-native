import ErosCore
import ErosPersistence
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import Testing
import ZIPFoundation
@testable import ErosServices

@Suite struct DownloadEPUBExporterTests {
    @Test(arguments: [DownloadSourceKind.pages, .archive], [DownloadVariant.display, .original])
    func buildsAnOfflineBookInNumericOrderAndCleansUpFailure(_ source: DownloadSourceKind, _ variant: DownloadVariant) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try await SQLiteDatabase.openDownloadLibrary(url: root.appendingPathComponent("library.sqlite"),
            downloadRoot: root, maximumImageBytes: ImagePipeline.maximumBytes, validateImage: MigrationFixture.validator)
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let reference = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(42)), token: SensitiveText("fixture-private-path"))
        let summary = try GallerySummary(reference: reference, title: "[日本語] A / B & <sample>", uploader: "作者 & 友",
                                        pageCount: NonnegativeCount(12))
        let detail = GalleryDetail(summary: summary, tags: [.init(namespace: "artist", tags: ["名 & 字"])],
                                   infoMetadata: GalleryInfoMetadata(language: "Japanese"))
        let info = DownloadGalleryInfo(detail: detail, sourceSite: .eh, capturedAt: DownloadLibraryTimestamp(300))
        let id = UUID()
        let job = try DownloadJob(id: id, scope: scope.storage, reference: reference, state: .queued,
                                  totalPages: NonnegativeCount(12), completedPages: NonnegativeCount(0), generation: 1,
                                  sourceKind: source, variant: variant)
        let pages = try (0..<12).map { try DownloadPage(jobID: id, index: PageIndex($0), state: .pending) }
        // The archive variants also cover the old-summary and absent-file fallback.
        _ = try await database.insertDownloadWithLibrary(summary: summary, snapshot: DownloadSnapshot(job: job, pages: pages),
                                                         galleryInfo: source == .pages ? info : nil)
        let repo = EPUBUnusedRepository()
        let coordinator = DownloadCoordinator(database: database, repository: repo, sessions: sessions, root: root,
                                              validate: MigrationFixture.validator, load: { _, _ in throw AppError.notFound })
        await #expect(throws: DownloadEPUBError.self) {
            _ = try await DownloadEPUBExporter.prepare(jobID: id, coordinator: coordinator, scope: scope, readingMode: .rightToLeft, temporary: root)
        }
        let directory = root.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let digest = DownloadStorageFiles.digest(MigrationFixture.image)
        let finishedPages = try pages.map { page in
            let index = page.index.value
            let relative = "\(id.uuidString)/\(index).img"
            try MigrationFixture.image.write(to: root.appendingPathComponent(relative))
            return try DownloadPage(jobID: id, index: page.index, state: index == 1 ? .skipped : .completed,
                relativePath: RelativePath(relative), size: NonnegativeCount(MigrationFixture.image.count), contentDigest: digest)
        }
        let finished = try DownloadStateMachine.replacing(DownloadSnapshot(job: job, pages: pages), state: .completed, pages: finishedPages)
        try await database.updateDownload(finished, expectedGeneration: 1)
        if source == .pages { try await DownloadGalleryInfoStore(database: database, root: root, publicRoot: nil).publish(finished.job) }
        let book = try await DownloadEPUBExporter.prepare(jobID: id, coordinator: coordinator, scope: scope, readingMode: .rightToLeft, temporary: root)
        defer { book.remove() }
        #expect(book.url.lastPathComponent.hasSuffix(".epub") && !book.url.lastPathComponent.contains("/"))
        let archive = try Archive(url: book.url, accessMode: .read)
        #expect(archive["EPUB/2.xhtml"] == nil && archive["EPUB/12.png"] != nil)
        #expect(Array(archive).first?.path == "mimetype")
        func read(_ path: String) throws -> String {
            let entry = try #require(archive[path])
            var data = Data()
            _ = try archive.extract(entry) { data.append($0) }
            #expect(XMLParser(data: data).parse())
            return String(decoding: data, as: UTF8.self)
        }
        let package = try read("EPUB/package.opf")
        let order = try ["p1", "p3", "p9", "p10", "p12", "info"].map { name in
            try #require(package.range(of: #"idref="\#(name)""#)?.lowerBound)
        }
        #expect(order == order.sorted())
        #expect(package.contains(#"page-progression-direction="rtl""#))
        #expect(package.contains("image/png") && package.contains("&amp; &lt;sample&gt;"))
        #expect(!package.contains("fixture-private-path"))
        let notes = try read("EPUB/info.xhtml")
        #expect(notes.contains("已跳过的原页号</dt><dd>2"))
        #expect(notes.contains("作者 &amp; 友"))
        #expect(notes.contains("名 &amp; 字") == (source == .pages))
        #expect(try read("EPUB/nav.xhtml").contains("info.xhtml"))
        #expect(try read("EPUB/12.xhtml").contains("12.png"))
        #expect(try read("META-INF/container.xml").contains("EPUB/package.opf"))

        book.remove()
        let sidecar = directory.appendingPathComponent(source == .pages ? DownloadGalleryInfo.fileName : "receipt.json")
        if source == .archive {
            let receipt = ArchiveFileInstaller.Receipt(version: 1, jobID: id,
                sizes: finishedPages.compactMap { $0.size?.value }, digests: finishedPages.compactMap(\.contentDigest))
            try JSONEncoder().encode(receipt).write(to: sidecar)
        }
        let kept = try Data(contentsOf: sidecar)
        let before = try await database.downloadLibraryItem(jobID: id, account: scope.storage.accountID)
        try await coordinator.convert(id: id, scope: scope, toCBZ: true)
        let packed = try await DownloadEPUBExporter.prepare(jobID: id, coordinator: coordinator, scope: scope,
                                                             readingMode: .rightToLeft, temporary: root)
        let epub = try Archive(url: packed.url, accessMode: .read)
        #expect(epub["EPUB/2.xhtml"] == nil)
        let last = try #require(epub["EPUB/12.png"])
        var picture = Data()
        _ = try epub.extract(last) { picture.append($0) }
        #expect(picture == MigrationFixture.image)
        packed.remove()
        let verifier = DownloadFileHealthVerifier(database: database, root: root, validate: MigrationFixture.validator)
        let task = GalleryDownloadTask(id: id, contentKey: job.contentKey, site: .eh, state: .completed, generation: 1, hasSkippedPages: true)
        #expect(try await verifier.health(of: task) == .readable)
        if source == .pages {
            #expect(try await coordinator.preferredOfflinePrimary(galleryID: reference.key.galleryID, scope: scope) == id)
        }
        try await coordinator.convert(id: id, scope: scope, toCBZ: false)
        #expect(try Data(contentsOf: sidecar) == kept)
        #expect(try await database.downloadLibraryItem(jobID: id, account: scope.storage.accountID) == before)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("11.img"))
        await #expect(throws: DownloadEPUBError.self) {
            _ = try await DownloadEPUBExporter.prepare(jobID: id, coordinator: coordinator, scope: scope, readingMode: .leftToRight, temporary: root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix("ErosEPUB-") })
        #expect(try await database.download(jobID: id, account: scope.storage.accountID) == finished)
        await database.close()
    }
}

struct EPUBUnusedRepository: GalleryRepository {
    func detail(request: GalleryRequest) throws -> GalleryDetail { throw AppError.notFound }
    func list(request: GalleryListRequest) throws -> PagedResult<GallerySummary> { throw AppError.notFound }
    func readerPages(request: ReaderPagesRequest) throws -> PagedResult<ReaderPage> { throw AppError.notFound }
    func thumbnails(request: ReaderPagesRequest) throws -> PagedResult<GalleryThumbnail> { throw AppError.notFound }
}
