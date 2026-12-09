import Foundation

/// Position within a search result set. This is separate from saved query filters.
public struct GallerySearchPosition: Codable, Equatable, Sendable {
    public enum Direction: String, Codable, CaseIterable, Sendable {
        case newer = "prev", older = "next"
    }

    public enum Unit: String, Codable, CaseIterable, Sendable {
        case days = "", weeks = "w", months = "m", years = "y"
    }

    public enum Target: Codable, Equatable, Sendable {
        case date(year: Int, month: Int, day: Int)
        case offset(Int, Unit)
    }

    // Leave room for a server-side conversion of the largest unit to seconds.
    public static let maximumOffset = Int.max / (366 * 24 * 60 * 60)

    public let target: Target
    public let direction: Direction
    public let anchor: PageCursor?

    public init(target: Target, direction: Direction, anchor: PageCursor? = nil) {
        self.target = target
        self.direction = direction
        self.anchor = anchor
    }

    public func parameter() throws -> (name: String, value: String) {
        switch target {
        case .date(let year, let month, let day):
            guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else {
                throw AppError.invalidInput
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let components = DateComponents(year: year, month: month, day: day)
            guard components.isValidDate(in: calendar) else { throw AppError.invalidInput }
            let value = String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), year, month, day)
            return ("seek", value)
        case .offset(let count, let unit):
            guard (1...Self.maximumOffset).contains(count), anchor != nil else {
                throw AppError.invalidInput
            }
            return ("jump", String(count) + unit.rawValue)
        }
    }
}
