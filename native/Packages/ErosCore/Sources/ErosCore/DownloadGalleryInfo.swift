import Foundation

/// The shareable, offline subset of a gallery detail. A nil tag list means
/// the source supplied only a summary; an empty array means no tags.
public struct DownloadGalleryInfo: Codable, Equatable, Sendable {
    public static let fileName = "gallery-info.json"
    public static let maximumBytes = 1024 * 1024

    public let schemaVersion: Int
    public let gid: Int64
    public let sourceSite: Site
    public let capturedAt: DownloadLibraryTimestamp?
    public let title: String
    public let originalTitle: String?
    public let translatedTitle: String?
    public let sourceTitles: GallerySourceTitles?
    public let uploader: String?
    public let category: String?
    public let postedAt: Date?
    public let language: String?
    public let pageCount: Int?
    public let fileSize: String?
    public let averageRating: Double?
    public let ratingCount: Int?
    public let tags: [TagGroup]?

    public init(summary: GallerySummary) {
        self.init(summary: summary, detail: nil, sourceSite: summary.reference.key.site, capturedAt: nil)
    }

    public init(detail: GalleryDetail, sourceSite: Site, capturedAt: DownloadLibraryTimestamp) {
        self.init(summary: detail.summary, detail: detail, sourceSite: sourceSite, capturedAt: capturedAt)
    }

    private init(summary: GallerySummary, detail: GalleryDetail?, sourceSite: Site, capturedAt: DownloadLibraryTimestamp?) {
        schemaVersion = 1
        gid = summary.reference.key.galleryID.value
        self.sourceSite = sourceSite
        self.capturedAt = capturedAt
        title = summary.title
        originalTitle = detail?.originalTitle
        translatedTitle = detail?.translatedTitle
        sourceTitles = detail?.sourceTitles ?? summary.sourceTitles
        uploader = summary.uploader
        category = summary.category
        postedAt = summary.postedAt
        language = detail?.infoMetadata?.language
        pageCount = summary.pageCount?.value
        fileSize = detail?.infoMetadata?.fileSize
        averageRating = summary.rating
        ratingCount = detail?.infoMetadata?.ratingCount?.value
        tags = detail?.tags ?? summary.completeRuleTags
    }

    public func validate(gid: GalleryID) throws {
        let text = [title, originalTitle, translatedTitle, sourceTitles?.gn, sourceTitles?.gj, uploader,
                    category, language, fileSize]
        guard schemaVersion == 1, self.gid == gid.value, !title.isEmpty,
              text.allSatisfy({ $0.map { $0.utf8.count <= 16_384 } ?? true }),
              (0...100_000).contains(pageCount ?? 0), (ratingCount ?? 0) >= 0,
              averageRating.map({ (0...5).contains($0) }) ?? true,
              tags.map({ groups in
                  groups.count <= 512 && groups.allSatisfy { group in
                      (group.namespace?.utf8.count ?? 0) <= 256 && group.tags.count <= 4096 &&
                      group.tags.allSatisfy { $0.utf8.count <= 2048 }
                  }
              }) ?? true else { throw AppError.unsupportedContent }
    }
}
