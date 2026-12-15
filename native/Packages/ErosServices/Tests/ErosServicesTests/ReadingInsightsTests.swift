import Foundation
import Testing
import ErosCore
@testable import ErosServices

struct ReadingInsightsTests {
    let owner = AccountID(UUID())
    var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        result.firstWeekday = 2
        return result
    }
    func date(_ day: Int, _ month: Int = 3, _ year: Int = 2026) -> Date {
        calendar.date(from: .init(year: year, month: month, day: day, hour: 12))!
    }
    func read(_ end: Date, _ pages: Int, _ seconds: Double, b: Bool = false, other: Bool = false) throws -> ReadingInterval {
        try .init(owner: other ? AccountID(UUID()) : owner, gallery: GalleryID(b ? 2 : 1), end: end, seconds: seconds,
                  pages: pages, total: b ? 5 : 10, artists: b ? ["乙"] : ["甲", "乙", " 甲 "])
    }
    @Test func monthlyCompletionAndStreak() throws {
        let values = try [read(date(28,2),6,600), read(date(1),4,900), read(date(2),6,900),
                          read(date(2),10,900), read(date(2),2,300,b:true), read(date(2),5,300,b:true,other:true)]
        let result = ReadingInsightsCalculator.calculate(values + values, owner: owner, now: date(3), calendar: calendar)
        #expect(result.all.pages == 28 && result.all.artists == 2 && result.all.hours == 1)
        #expect(result.month.pages == 22 && result.month.artists == 2 && result.month.hours == 0)
        #expect(result.months(year: nil).reduce(0,+) == 1 && result.months(year: 2026)[2] == 1)
        #expect(result.currentStreak == 3 && result.longerStreak == nil)
        #expect(result.days.suffix(4).map { $0.count } == [1,1,2,0])
        #expect((365...371).contains(result.days.count))
        let later = ReadingInsightsCalculator.calculate(values, owner: owner, now: date(4), calendar: calendar)
        #expect(later.currentStreak == 0 && later.longerStreak == 3)
    }
    @Test func calendarDaysAndPeriods() throws {
        for dates in [[date(7),date(8),date(9)], [date(28,2,2024),date(29,2,2024),date(1,3,2024)]] {
            let result = ReadingInsightsCalculator.calculate(try dates.map { try read($0,1,1250) },
                owner: owner, now: dates[2], calendar: calendar)
            #expect(result.currentStreak == 3 && result.all.hours == 1)
        }
        let values = try [read(date(1,3,2025),10,1900), read(date(3),10,1900)]
        let result = ReadingInsightsCalculator.calculate(values, owner: owner, now: date(3), calendar: calendar)
        #expect(result.currentStreak == 0 && result.longerStreak == nil)
        #expect(result.months(year: nil)[2] == 2 && result.months(year: 2025)[2] == 1)
        #expect(result.all.hours == 1 && result.year.hours == 0 && result.month.pages == 10)
        let empty = ReadingInsightsCalculator.calculate([], owner: owner, now: date(3), calendar: calendar)
        #expect(empty.days.allSatisfy { $0.opacity == 0 } && empty.months(year: nil).count == 12)
    }
}

private actor IntervalSink {
    var values: [ReadingInterval] = []
    func add(_ value: ReadingInterval) { values.append(value) }
}

extension ReadingInsightsTests {
    @Test @MainActor func visibilityClockAndFlush() async throws {
        let sink = IntervalSink()
        var clock = 0.0
        let end = date(2)
        let recorder = ReadingRecorder(owner: owner, gallery: try GalleryID(1), uptime: { clock },
            now: { end }, authors: { [" A ", "a"] }, save: { await sink.add($0) })
        recorder.visible([], total: 10)
        clock = 50
        recorder.visible([0,0,-1], total: 10)
        clock = 55
        recorder.visible([0,9], total: 10)
        clock = 60
        recorder.visible([], total: 10)
        clock = 90
        recorder.visible([9], total: 10)
        clock = 95
        recorder.finish()
        recorder.finish()
        clock = 200
        recorder.visible([9], total: 10)
        clock = 202
        recorder.finish()
        await ReadingRecorder.flush(owner: owner)
        let results = await sink.values
        #expect(results.map { $0.pages } == [2,1])
        #expect(results.map { $0.seconds } == [15,2])
        #expect(results.first?.artists == ["a"])
        #expect(results.first?.id != results.last?.id)
    }
}
