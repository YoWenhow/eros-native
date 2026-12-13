import Foundation

public enum AppTheme: String, Codable, CaseIterable, Sendable { case system, light, dark }
public enum GalleryListLayout: String, Codable, CaseIterable, Sendable {
    case list, grid, waterfall
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public static let cacheCapacityOptions = [0, 64, 128, 256, 512]
    public static let readerPrefetchPageRange = 0...5
    public static let downloadGalleryRange = 1...3
    public static let downloadPageRange = 1...5
    public static let archiveDownloadThreadRange = 1...10

    public var theme: AppTheme = .system
    public var appAccent: AppAccentColor = .preset(.systemBlue)
    public var galleryTitleStyle: GalleryTitleStyle = .japanese
    public var galleryListLayout: GalleryListLayout = .list
    public var showsGalleryTags = true
    public var detectsWebtoon = false
    public var prefer120Hz = false
    public var automaticallyLoadsNextPage = true
    public var keepsScreenAwake = false
    public var showsGallerySubtitle = true
    public var rightToLeft = false
    public var vertical = false
    public var cacheMiB = 256
    public var pageCacheMiB = 256
    public var downloadConcurrency = 1
    public var downloadPagesPerGallery = 1
    public var archiveDownloadConcurrency = 1
    public var archiveDownloadThreads = 1
    public var directlyDisplaysR18TagImages = false
    public var directlyDisplaysR18GTagImages = false
    public var tagTranslationDisplay: TagTranslationDisplayMode = .original
    public var updatesTagTranslationOnLaunch = false
    public var readsClipboard = true
    public var clearsClipboardAfterOpening = false
    public var quickWebsiteFavorite = false
    public var readerLayout = ReaderLayoutPreferences()
    public private(set) var readerPrefetchPages = 2
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case theme, appAccent, rightToLeft, vertical, cacheMiB, pageCacheMiB, downloadConcurrency, readerLayout, tagTranslationDisplay
        case readerPrefetchPages, galleryTitleStyle, showsGallerySubtitle, updatesTagTranslationOnLaunch
        case downloadPagesPerGallery, archiveDownloadConcurrency, archiveDownloadThreads, automaticallyLoadsNextPage
        case clearsClipboardAfterOpening, directlyDisplaysR18TagImages, directlyDisplaysR18GTagImages
        case readsClipboard, quickWebsiteFavorite, prefer120Hz, galleryListLayout, showsGalleryTags, keepsScreenAwake, detectsWebtoon
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        theme = try c.decode(AppTheme.self, forKey: .theme)
        appAccent = (try? c.decode(AppAccentColor.self, forKey: .appAccent)) ?? .preset(.systemBlue)
        galleryTitleStyle = try c.decodeIfPresent(GalleryTitleStyle.self, forKey: .galleryTitleStyle) ?? .japanese
        galleryListLayout = try c.decodeIfPresent(GalleryListLayout.self, forKey: .galleryListLayout) ?? .list
        prefer120Hz = try c.decodeIfPresent(Bool.self, forKey: .prefer120Hz) ?? false
        automaticallyLoadsNextPage = try c.decodeIfPresent(Bool.self, forKey: .automaticallyLoadsNextPage) ?? true
        keepsScreenAwake = try c.decodeIfPresent(Bool.self, forKey: .keepsScreenAwake) ?? false
        showsGalleryTags = try c.decodeIfPresent(Bool.self, forKey: .showsGalleryTags) ?? true
        detectsWebtoon = try c.decodeIfPresent(Bool.self, forKey: .detectsWebtoon) ?? false
        showsGallerySubtitle = try c.decodeIfPresent(Bool.self, forKey: .showsGallerySubtitle) ?? true
        rightToLeft = try c.decode(Bool.self, forKey: .rightToLeft)
        vertical = try c.decode(Bool.self, forKey: .vertical)
        cacheMiB = try c.decode(Int.self, forKey: .cacheMiB)
        pageCacheMiB = try c.decodeIfPresent(Int.self, forKey: .pageCacheMiB) ?? 256
        downloadConcurrency = try c.decode(Int.self, forKey: .downloadConcurrency)
        downloadPagesPerGallery = try c.decodeIfPresent(Int.self, forKey: .downloadPagesPerGallery) ?? 1
        archiveDownloadConcurrency = try c.decodeIfPresent(Int.self, forKey: .archiveDownloadConcurrency) ?? 1
        archiveDownloadThreads = try c.decodeIfPresent(Int.self, forKey: .archiveDownloadThreads) ?? 1
        directlyDisplaysR18TagImages = try c.decodeIfPresent(Bool.self, forKey: .directlyDisplaysR18TagImages) ?? false
        directlyDisplaysR18GTagImages = try c.decodeIfPresent(Bool.self, forKey: .directlyDisplaysR18GTagImages) ?? false
        tagTranslationDisplay = try c.decodeIfPresent(TagTranslationDisplayMode.self, forKey: .tagTranslationDisplay) ?? .original
        updatesTagTranslationOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .updatesTagTranslationOnLaunch) ?? false
        readsClipboard = try c.decodeIfPresent(Bool.self, forKey: .readsClipboard) ?? true
        clearsClipboardAfterOpening = try c.decodeIfPresent(Bool.self, forKey: .clearsClipboardAfterOpening) ?? false
        quickWebsiteFavorite = try c.decodeIfPresent(Bool.self, forKey: .quickWebsiteFavorite) ?? false
        readerLayout = try c.decodeIfPresent(ReaderLayoutPreferences.self, forKey: .readerLayout) ?? ReaderLayoutPreferences()
        if c.contains(.readerPrefetchPages) {
            try setReaderPrefetchPages(c.decode(Int.self, forKey: .readerPrefetchPages))
        }
    }
    public mutating func setReaderPrefetchPages(_ pages: Int) throws {
        guard Self.readerPrefetchPageRange.contains(pages) else { throw AppError.invalidInput }
        readerPrefetchPages = pages
    }
    public var readingMode: ReadingMode { vertical ? .vertical : (rightToLeft ? .rightToLeft : .leftToRight) }
    public func validated() throws -> Self {
        guard Self.cacheCapacityOptions.contains(cacheMiB), Self.cacheCapacityOptions.contains(pageCacheMiB),
              Self.downloadGalleryRange.contains(downloadConcurrency),
              Self.downloadPageRange.contains(downloadPagesPerGallery),
              Self.downloadGalleryRange.contains(archiveDownloadConcurrency),
              Self.archiveDownloadThreadRange.contains(archiveDownloadThreads) else { throw AppError.invalidInput }
        return self
    }
}
