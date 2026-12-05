import Foundation

public struct PageEntranceCue: Equatable, Sendable {
    fileprivate let batchID: UUID
    fileprivate let index: Int
    fileprivate let receivedAt: ContinuousClock.Instant
    public let delay: Double
}

public struct PageEntranceBatch<ID: Hashable & Sendable>: Equatable, Sendable {
    public let id = UUID()
    public let items: [ID]
    public let receivedAt: ContinuousClock.Instant
    private let staggerLimit: Int

    public init(_ items: [ID], receivedAt: ContinuousClock.Instant = .now, staggerLimit: Int = 3) {
        self.items = items
        self.receivedAt = receivedAt
        self.staggerLimit = max(0, staggerLimit)
    }

    public func cue(for item: ID, visible: Set<ID>? = nil) -> PageEntranceCue? {
        guard visible?.contains(item) != false, let index = items.firstIndex(of: item) else { return nil }
        let order = visible.map { keys in items.prefix(index).lazy.filter { keys.contains($0) }.prefix(staggerLimit).count } ?? index
        return PageEntranceCue(batchID: id, index: index, receivedAt: receivedAt, delay: Double(min(order, staggerLimit)) * 0.03)
    }
}

/// A brief eligibility window prevents offscreen cells and reused rows from replaying an old append.
public struct PageEntrancePlayback: Sendable {
    private var latest: ContinuousClock.Instant?
    private var latestID: UUID?
    private var consumed: Set<Int> = []
    private var discardedThrough: ContinuousClock.Instant?

    public init() {}

    public mutating func discard(through receipt: ContinuousClock.Instant) {
        discardedThrough = max(discardedThrough ?? receipt, receipt)
    }

    public mutating func claim(_ cue: PageEntranceCue, now: ContinuousClock.Instant = .now) -> Bool {
        guard cue.receivedAt.duration(to: now) <= .milliseconds(420),
              discardedThrough.map({ cue.receivedAt > $0 }) ?? true,
              latest.map({ cue.receivedAt >= $0 }) ?? true else { return false }
        if latestID != cue.batchID {
            latestID = cue.batchID
            latest = cue.receivedAt
            consumed.removeAll(keepingCapacity: true)
        }
        return consumed.insert(cue.index).inserted
    }
}
