import ErosCore
import Foundation

struct CachedGalleryDetail: Codable, Sendable {
    let information: DownloadGalleryInfo
    let coverURL: URL?
    let knownWebtoon: Bool?
    let thumbnailPageCount: NonnegativeCount?
    let availability: GalleryAvailability
    let interaction: GalleryInteractionSnapshot?
    let infoMetadata: GalleryInfoMetadata?

    init(_ read: GalleryDetailRead) {
        let detail = read.detail
        information = DownloadGalleryInfo(detail: detail, sourceSite: detail.summary.reference.key.site, capturedAt: read.capturedAt)
        coverURL = detail.summary.coverURL
        knownWebtoon = detail.summary.knownWebtoon
        thumbnailPageCount = detail.thumbnailPageCount
        availability = detail.availability
        interaction = detail.interaction
        infoMetadata = detail.infoMetadata
    }

    func read(_ reference: GalleryReference) throws -> GalleryDetailRead {
        try information.validate(gid: reference.key.galleryID)
        guard let capturedAt = information.capturedAt, information.sourceSite == reference.key.site,
              let tags = information.tags else { throw AppError.parseMismatch }
        let summary = try GallerySummary(reference: reference, title: information.title, coverURL: coverURL,
            category: information.category, uploader: information.uploader,
            pageCount: information.pageCount.map { try NonnegativeCount($0) }, rating: information.averageRating,
            postedAt: information.postedAt, sourceTitles: information.sourceTitles, webtoonTagged: knownWebtoon)
        return GalleryDetailRead(detail: GalleryDetail(summary: summary, originalTitle: information.originalTitle,
            translatedTitle: information.translatedTitle, tags: tags, thumbnailPageCount: thumbnailPageCount,
            availability: availability, sourceTitles: information.sourceTitles, interaction: interaction,
            infoMetadata: infoMetadata), capturedAt: capturedAt, fromCache: true)
    }
}

struct CachedThumbnailBatch: Codable, Sendable {
    private struct Item: Codable, Sendable {
        let index: PageIndex
        let pageURL: URL
        let dimensions: PixelSize?
        let thumbnailURL: URL?
        let thumbnailSize: PixelSize?
        let horizontalOffset: NonnegativeCount?

        init(_ item: GalleryThumbnail) {
            index = item.page.index
            pageURL = item.page.pageURL
            dimensions = item.page.dimensions
            thumbnailURL = item.thumbnailURL
            thumbnailSize = item.thumbnailSize
            horizontalOffset = item.horizontalOffset
        }

        func thumbnail(reference: GalleryReference) -> GalleryThumbnail {
            GalleryThumbnail(page: ReaderPage(reference: reference, index: index, pageURL: pageURL, dimensions: dimensions),
                             thumbnailURL: thumbnailURL, thumbnailSize: thumbnailSize, horizontalOffset: horizontalOffset)
        }
    }

    // A literal "?" in query content has a disallowed parameter name.
    // Reserve it for a link with no query while preserving an explicit empty query.
    private static let querylessCursor = "?"

    private let thumbnails: [Item]
    private let nextQuery: String?
    private let previousQuery: String?
    let pageCount: NonnegativeCount?

    init?(_ page: PagedResult<GalleryThumbnail>, pageCount: NonnegativeCount?, base: URL, policy: ParsingPolicy) {
        let next = page.next.flatMap { Self.query($0, base: base, policy: policy) }
        let previous = page.previous.flatMap { Self.query($0, base: base, policy: policy) }
        guard (page.next == nil || next != nil), (page.previous == nil || previous != nil) else { return nil }
        thumbnails = page.items.map(Item.init)
        nextQuery = next
        previousQuery = previous
        self.pageCount = pageCount
    }

    private static func query(_ cursor: PageCursor, base: URL, policy: ParsingPolicy) -> String? {
        guard let url = try? policy.navigationURL(cursor: cursor, context: cursor.context),
              url.host == base.host, url.scheme == base.scheme,
              url.path == base.path || url.path == base.path + "/",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard let query = parts.percentEncodedQuery else { return Self.querylessCursor }
        guard query.utf8.count <= 1024,
              parts.queryItems?.allSatisfy({ ["p", "inline_set", "hc"].contains($0.name) }) == true else { return nil }
        return query
    }

    func read(_ request: ReaderPagesRequest, base: URL, policy: ParsingPolicy) throws -> PagedResult<GalleryThumbnail> {
        func cursor(_ query: String?) throws -> PageCursor? {
            guard let query else { return nil }
            var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)
            parts?.percentEncodedQuery = query == Self.querylessCursor ? nil : query
            guard let url = parts?.url else { throw AppError.parseMismatch }
            return try policy.navigationCursor(href: url.absoluteString, base: base, context: request.context)
        }
        return try PagedResult(items: thumbnails.map { $0.thumbnail(reference: request.reference) },
                               context: request.context, next: cursor(nextQuery), previous: cursor(previousQuery))
    }
}

struct CachedImagePage: Codable, Sendable {
    let url: URL
    let resolvedAt: Date
}
