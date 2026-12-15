import Foundation

public struct ReadingInterval: Equatable, Sendable {
    public let owner: AccountID
    public let id: UUID
    public let gallery: GalleryID
    public let end: Date
    public let seconds: TimeInterval
    public let pages: Int
    public let total: Int?
    public let artists: Set<String>

    public init(owner: AccountID, id: UUID = UUID(), gallery: GalleryID, end: Date,
                seconds: TimeInterval, pages: Int, total: Int?, artists: [String]) throws {
        guard seconds.isFinite, seconds > 0, end.timeIntervalSince1970.isFinite,
              pages > 0, total.map({ $0 > 0 && pages <= $0 }) ?? true else { throw AppError.invalidInput }
        self.owner = owner
        self.id = id
        self.gallery = gallery
        self.end = end
        self.seconds = seconds
        self.pages = pages
        self.total = total
        self.artists = Set(artists.compactMap(DownloadLibraryText.normalizedTag))
    }
}

public struct ReadingInsights: Sendable {
    public struct Totals: Sendable {
        public let pages, artists, hours: Int
        public init(pages: Int, artists: Int, hours: Int) {
            self.pages = pages
            self.artists = artists
            self.hours = hours
        }
    }
    public struct Day: Sendable {
        public let date: Date
        public let count: Int
        public let opacity: Double
        public init(date: Date, count: Int, opacity: Double) {
            self.date = date
            self.count = count
            self.opacity = opacity
        }
    }
    public let all, month, year: Totals
    public let currentStreak: Int
    public let longerStreak: Int?
    public let days: [Day]
    public let years: [Int: [Int]]
    public init(all: Totals, month: Totals, year: Totals, currentStreak: Int, longerStreak: Int?,
                days: [Day], years: [Int: [Int]]) {
        self.all = all
        self.month = month
        self.year = year
        self.currentStreak = currentStreak
        self.longerStreak = longerStreak
        self.days = days
        self.years = years
    }

    public func months(year: Int?) -> [Int] {
        if let year, let values = years[year] { return values }
        return years.values.reduce(into: Array(repeating: 0, count: 12)) { result, values in
            for i in result.indices { result[i] += values[i] }
        }
    }
}
