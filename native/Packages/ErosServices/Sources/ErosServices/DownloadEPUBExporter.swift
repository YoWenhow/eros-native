import ErosCore
import Foundation
import ZIPFoundation

public enum DownloadEPUBError: Error {
    case incomplete, missingPage(Int), unsupportedImage(Int), changed, noPages, invalidBook
}

public struct PreparedDownloadEPUB: Sendable {
    public let url: URL
    let snapshot: DownloadSnapshot

    public func validate(using coordinator: DownloadCoordinator, scope: SessionScope) async throws {
        let current = try await coordinator.localSnapshot(id: snapshot.job.id, scope: scope)
        guard current == snapshot else { throw DownloadEPUBError.changed }
    }

    public func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

public enum DownloadEPUBExporter {
    @concurrent public static func prepare(jobID: UUID, coordinator: DownloadCoordinator, scope: SessionScope,
                               readingMode: ReadingMode, temporary: URL = FileManager.default.temporaryDirectory) async throws -> PreparedDownloadEPUB {
        let snapshot = try await coordinator.localSnapshot(id: jobID, scope: scope)
        guard snapshot.job.state == .completed, snapshot.pages.count == snapshot.job.totalPages.value,
              snapshot.pages.allSatisfy({ $0.state == .completed || $0.state == .skipped }) else {
            throw DownloadEPUBError.incomplete
        }
        guard snapshot.job.completedPages.value > 0 else { throw DownloadEPUBError.noPages }

        let info = try await coordinator.localGalleryInfo(job: snapshot.job, scope: scope)
        let directory = temporary.appendingPathComponent("ErosEPUB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appendingPathComponent(filename(info.title))
        let result = PreparedDownloadEPUB(url: url, snapshot: snapshot)
        do {
            let archive = try Archive(url: url, accessMode: .create)
            try add(Data("application/epub+zip".utf8), as: "mimetype", to: archive)
            try add("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="EPUB/package.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """, as: "META-INF/container.xml", to: archive)

            var images: [(number: Int, imageName: String, mime: String)] = []
            var omitted: [Int] = []
            for page in snapshot.pages.sorted(by: { $0.index.value < $1.index.value }) {
                try Task.checkCancellation()
                let number = page.index.value + 1
                if page.state == .skipped {
                    omitted.append(number)
                    continue
                }
                let bytes: Data
                do { bytes = try await coordinator.localPage(id: jobID, index: page.index, scope: scope, reportReadFailure: false) }
                catch is CancellationError { throw CancellationError() }
                catch AppError.staleSession { throw AppError.staleSession }
                catch { throw DownloadEPUBError.missingPage(number) }
                let image = try EPUBImage(bytes, page: number)
                let imageName = "\(number).\(image.fileExtension)"
                try add(image.bytes, as: "EPUB/\(imageName)", to: archive)
                let viewport = #"<meta name="viewport" content="width=\#(image.width),height=\#(image.height)"/>"#
                let css = "<style>html,body{margin:0;width:100%;height:100%}img{display:block;width:100%;height:100%;object-fit:contain}</style>"
                try add(xhtml(title: "第 \(number) 页", head: viewport + css,
                              body: #"<img src="\#(imageName)" alt="第 \#(number) 页"/>"#),
                        as: "EPUB/\(number).xhtml", to: archive)
                images.append((number, imageName, image.mime))
            }
            guard let first = images.first else { throw DownloadEPUBError.noPages }
            let direction = readingMode == .rightToLeft ? "rtl" : "ltr"
            let nav = """
                <nav epub:type="toc" id="toc"><h1>目录</h1><ol>
                <li><a href="\(first.number).xhtml">开始阅读</a></li>
                <li><a href="info.xhtml">画廊资料</a></li>
                </ol></nav>
                """
            try add(xhtml(title: "目录", body: nav), as: "EPUB/nav.xhtml", to: archive)
            try add(xhtml(title: "画廊资料", body: information(info, images: images.count, omitted: omitted)),
                    as: "EPUB/info.xhtml", to: archive)
            let manifest = images.map { image in
                """
                <item id="p\(image.number)" href="\(image.number).xhtml" media-type="application/xhtml+xml"/>
                <item id="i\(image.number)" href="\(image.imageName)" media-type="\(image.mime)"\(image.number == first.number ? #" properties="cover-image""# : "")/>
                """
            }.joined(separator: "\n")
            let spine = images.map { #"<itemref idref="p\#($0.number)" properties="rendition:layout-pre-paginated"/>"# }.joined(separator: "\n")
            let subjects = (info.tags ?? []).flatMap { group in
                group.tags.map { tag in "<dc:subject>\(xml(group.namespace.map { "\($0):\(tag)" } ?? tag))</dc:subject>" }
            }.joined(separator: "\n")
            let modified = ISO8601DateFormatter().string(from: Date())
            try add("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:identifier id="book">urn:uuid:\(jobID.uuidString.lowercased())</dc:identifier>
                    <dc:title>\(xml(info.title))</dc:title><dc:language>\(languageCode(info.language))</dc:language>
                    <meta property="dcterms:modified">\(modified)</meta>
                    \(subjects)
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="info" href="info.xhtml" media-type="application/xhtml+xml"/>
                    \(manifest)
                  </manifest>
                  <spine page-progression-direction="\(direction)">
                    \(spine)
                    <itemref idref="info"/>
                  </spine>
                </package>
                """, as: "EPUB/package.opf", to: archive)
            try verifyArchive(url, imageCount: images.count)
            try await result.validate(using: coordinator, scope: scope)
            try Task.checkCancellation()
            return result
        } catch {
            result.remove()
            throw error
        }
    }

    private static func add(_ text: String, as name: String, to archive: Archive) throws {
        try add(Data(text.utf8), as: name, to: archive, compress: true)
    }

    private static func add(_ data: Data, as name: String, to archive: Archive, compress: Bool = false) throws {
        try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                             compressionMethod: compress ? .deflate : .none) { position, size in
            try Task.checkCancellation()
            let offset = Int(position)
            return data.subdata(in: offset..<(offset + size))
        }
    }

    private static func verifyArchive(_ url: URL, imageCount: Int) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 58) ?? Data()
        guard header.count == 58, header.starts(with: [80, 75, 3, 4]), header[8] == 0, header[9] == 0,
              header[26] == 8, header[27] == 0, header[28] == 0, header[29] == 0,
              header.suffix(28) == Data("mimetypeapplication/epub+zip".utf8) else { throw DownloadEPUBError.invalidBook }
        let archive = try Archive(url: url, accessMode: .read)
        guard archive.reduce(0, { count, _ in count + 1 }) == 5 + imageCount * 2,
              archive["META-INF/container.xml"] != nil, archive["EPUB/package.opf"] != nil,
              archive["EPUB/nav.xhtml"] != nil, archive["EPUB/info.xhtml"] != nil else {
            throw DownloadEPUBError.invalidBook
        }
    }

    private static func xhtml(title: String, head: String = "", body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="zh">
          <head><title>\(xml(title))</title>\(head)</head><body>\(body)</body>
        </html>
        """
    }

    private static func information(_ info: DownloadGalleryInfo, images: Int, omitted: [Int]) -> String {
        var fields: [(String, String?)] = [
            ("原文标题", info.originalTitle), ("译名", info.translatedTitle),
            ("主标题", info.sourceTitles?.gn), ("日文标题", info.sourceTitles?.gj),
            ("上传者", info.uploader), ("分类", info.category), ("来源", info.sourceSite.rawValue.uppercased()),
            ("画廊编号", String(info.gid)), ("语言", info.language), ("文件大小", info.fileSize),
            ("原始页数", info.pageCount.map(String.init)), ("导出图页", String(images)),
            ("站点平均分", info.averageRating.map { String($0) }), ("评分人数", info.ratingCount.map(String.init)),
            ("发布时间", info.postedAt.map { ISO8601DateFormatter().string(from: $0) })
        ]
        if !omitted.isEmpty { fields.append(("已跳过的原页号", omitted.map(String.init).joined(separator: "、"))) }
        let details = fields.compactMap { key, value in
            value.map { "<dt>\(xml(key))</dt><dd>\(xml($0))</dd>" }
        }.joined()
        let tags = info.tags.map { groups in
            if groups.isEmpty { return "<p>暂无标签</p>" }
            return groups.map { group in
                "<dt>\(xml(group.namespace ?? "未分类"))</dt><dd>\(xml(group.tags.joined(separator: "、")))</dd>"
            }.joined()
        } ?? ""
        return "<h1>\(xml(info.title))</h1><dl>\(details)</dl>" +
            (tags.isEmpty ? "" : "<h2>标签</h2>" + (tags.hasPrefix("<dt>") ? "<dl>\(tags)</dl>" : tags))
    }

    private static func languageCode(_ value: String?) -> String {
        switch value?.lowercased() {
        case "chinese": "zh"
        case "japanese": "ja"
        case "english": "en"
        case "korean": "ko"
        case "french": "fr"
        case "spanish": "es"
        case "german": "de"
        case "russian": "ru"
        default: "und"
        }
    }

    private static func xml(_ text: String) -> String {
        let allowed = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 9, 10, 13, 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff: true
            default: false
            }
        }
        return String(String.UnicodeScalarView(allowed))
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func filename(_ title: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let basename = title.components(separatedBy: invalid).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var prefix = ""
        for character in basename {
            if prefix.utf8.count + String(character).utf8.count > 160 { break }
            prefix.append(character)
        }
        return (prefix.isEmpty ? "画廊" : prefix) + ".epub"
    }
}
