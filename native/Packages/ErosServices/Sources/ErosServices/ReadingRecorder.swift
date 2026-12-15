import Foundation
import ErosCore
import ErosPersistence

/// Enqueue on the main actor before dismissing. A query waits for the same owner's submitted writes.
@MainActor public final class ReadingRecorder {
    private static var pending: [AccountID: (UUID, Task<Void, Never>)] = [:]
    private let owner: AccountID
    private let gallery: GalleryID
    private let uptime: () -> TimeInterval
    private let now: () -> Date
    private let authors: @Sendable () async -> [String]
    private let save: @Sendable (ReadingInterval) async throws -> Void
    private var pages: Set<Int> = []
    private var count: Int?
    private var elapsed: TimeInterval = 0
    private var started: TimeInterval?

    public convenience init(document: ReaderDocument, database: SQLiteDatabase) {
        self.init(owner: document.scope.storage.accountID, gallery: document.reference.key.galleryID,
            uptime: { ProcessInfo.processInfo.systemUptime }, now: { Date() },
            authors: { await document.readingArtists() }, save: { try await database.appendReadingInterval($0) })
    }

    init(owner: AccountID, gallery: GalleryID, uptime: @escaping () -> TimeInterval, now: @escaping () -> Date,
         authors: @escaping @Sendable () async -> [String], save: @escaping @Sendable (ReadingInterval) async throws -> Void) {
        self.owner = owner
        self.gallery = gallery
        self.uptime = uptime
        self.now = now
        self.authors = authors
        self.save = save
    }

    public func visible(_ readable: [Int], total: Int) {
        let valid = readable.filter { $0 >= 0 && $0 < total }
        guard !valid.isEmpty else { pause(); return }
        count = total
        pages.formUnion(valid)
        if started == nil { started = uptime() }
    }

    public func pause() {
        if let started { elapsed += max(0, uptime() - started) }
        started = nil
    }

    public func finish() {
        pause()
        let seconds = elapsed, end = now(), read = pages.count, total = count
        elapsed = 0
        pages.removeAll()
        count = nil
        guard read > 0, seconds > 0 else { return }
        let id = UUID()
        let previous = Self.pending[owner]?.1
        let task = Task { [authors, save, owner, gallery] in
            await previous?.value
            defer { if Self.pending[owner]?.0 == id { Self.pending[owner] = nil } }
            guard let interval = try? await ReadingInterval(owner: owner, id: id, gallery: gallery,
                end: end, seconds: seconds, pages: read, total: total, artists: authors()) else { return }
            try? await save(interval)
        }
        Self.pending[owner] = (id, task)
    }

    public static func flush(owner: AccountID) async {
        while let current = pending[owner] { await current.1.value }
    }
}

public extension ReadingInsightsCalculator {
    @concurrent static func load(owner: AccountID, database: SQLiteDatabase, calendar: Calendar, now: Date) async throws -> ReadingInsights {
        await ReadingRecorder.flush(owner: owner)
        let values = try await database.readingIntervals(owner: owner)
        try Task.checkCancellation()
        return calculate(values, owner: owner, now: now, calendar: calendar)
    }
}
