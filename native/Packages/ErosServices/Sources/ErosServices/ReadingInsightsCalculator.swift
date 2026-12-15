import Foundation
import ErosCore

public enum ReadingInsightsCalculator {
    private struct Count {
        var pages = 0
        var artists = Set<String>()
        var seconds: TimeInterval = 0
        mutating func add(_ value: ReadingInterval) {
            pages += value.pages
            artists.formUnion(value.artists)
            seconds += value.seconds
        }
        var totals: ReadingInsights.Totals {
            .init(pages: pages, artists: artists.count, hours: Int(seconds / 3600))
        }
    }

    private struct Book: Hashable {
        let year, month: Int
        let gallery: GalleryID
    }

    public static func calculate(_ intervals: [ReadingInterval], owner: AccountID, now: Date,
                                 calendar: Calendar) -> ReadingInsights {
        let today = calendar.startOfDay(for: now)
        let year = calendar.component(.year, from: today)
        let month = calendar.component(.month, from: today)
        var daily: [Date: Set<GalleryID>] = [:]
        var books: [Book: (pages: Int, total: Int?)] = [:]
        var years: [Int: [Int]] = [:]
        var all = Count(), thisMonth = Count(), thisYear = Count()
        var seen = Set<UUID>()
        for value in intervals.sorted(by: { $0.end < $1.end }) where value.owner == owner && value.end <= now {
            guard seen.insert(value.id).inserted else { continue }
            let day = calendar.startOfDay(for: value.end)
            daily[day, default: []].insert(value.gallery)
            let key = Book(year: calendar.component(.year, from: day),
                           month: calendar.component(.month, from: day), gallery: value.gallery)
            let previous = books[key]
            books[key] = ((previous?.pages ?? 0) + value.pages, value.total ?? previous?.total)
            if years[key.year] == nil { years[key.year] = Array(repeating: 0, count: 12) }
            all.add(value)
            if key.year == year {
                thisYear.add(value)
                if key.month == month { thisMonth.add(value) }
            }
        }
        for (key, count) in books {
            if let total = count.total, count.pages >= total, (1...12).contains(key.month) {
                years[key.year]?[key.month - 1] += 1
            }
        }

        func gap(_ a: Date, _ b: Date) -> Int? { calendar.dateComponents([.day], from: a, to: b).day }
        var last: Date?, streak = 0, longest = 0
        for day in daily.keys.sorted() {
            streak = last.flatMap { gap($0, day) } == 1 ? streak + 1 : 1
            longest = max(longest, streak)
            last = day
        }
        if streak < 2 || (last.flatMap { gap($0, today) } ?? 2) > 1 { streak = 0 }
        var start = calendar.date(byAdding: .day, value: -364, to: today) ?? today
        start = calendar.dateInterval(of: .weekOfYear, for: start)?.start ?? start
        let dates = (0...370).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }.filter { $0 <= today }
        let nonzero = dates.compactMap { daily[$0]?.count }.sorted()
        func percentile(_ p: Double) -> Int {
            nonzero.isEmpty ? 0 : nonzero[Int(Double(nonzero.count - 1) * p)]
        }
        let ceiling = percentile(0.95)
        let thresholds = [0.30, 0.40, 0.60, 0.80, 1.0].map { min(ceiling, percentile($0)) }
        let levels = [0.30, 0.40, 0.55, 0.75, 1.0]
        let days = dates.map { day in
            let count = daily[day]?.count ?? 0
            let index = thresholds.firstIndex { $0 >= min(count, ceiling) } ?? 4
            return ReadingInsights.Day(date: day, count: count, opacity: count == 0 ? 0 : levels[index])
        }
        return ReadingInsights(all: all.totals, month: thisMonth.totals, year: thisYear.totals,
            currentStreak: streak, longerStreak: longest >= 2 && longest > streak ? longest : nil, days: days, years: years)
    }
}
