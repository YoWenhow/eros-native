import Foundation
import Testing
import ErosCore
@testable import ErosServices

struct ComicInfoTests {
    @Test func whitelistAndEscape() throws {
        let reference = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(7)), token: SensitiveText("never-export"))
        let summary = try GallerySummary(reference: reference, title: "原題 & <book>\u{1}", uploader: "private-sentinel",
            pageCount: NonnegativeCount(33), postedAt: Date(timeIntervalSince1970: 86400),
            completeRuleTags: [.init(namespace: "artist", tags: ["A & B"]), .init(namespace: "language", tags: ["japanese"])])
        let data = try ComicInfo.encode(DownloadGalleryInfo(summary: summary), count: 2)
        let xml = String(decoding: data, as: UTF8.self)
        #expect(xml.contains("<Title>原題 &amp; &lt;book&gt;</Title>"))
        #expect(xml.contains("<Day>2</Day>"))
        #expect(xml.contains("<PageCount>2</PageCount>"))
        #expect(xml.contains("<LanguageISO>ja</LanguageISO>"))
        #expect(xml.contains("<Penciller>A &amp; B</Penciller>"))
        #expect(xml.contains("artist:A &amp; B"))
        #expect(!xml.contains("never-export") && !xml.contains("private-sentinel"))
        #expect(throws: AppError.self) { try ComicInfo.validate(data, count: 33) }
        #expect(throws: AppError.self) { try ComicInfo.validate(Data("<!DOCTYPE x><ComicInfo/>".utf8), count: 1) }
    }
}
