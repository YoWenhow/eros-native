import Testing
import ErosCore

struct PageEntranceTests {
    @Test func staggersOnlyVisibleNewItemsAndConsumesEachOnce() throws {
        let start = ContinuousClock.now
        let batch = PageEntranceBatch([1, 2, 3, 4, 5, 6], receivedAt: start)
        let visible: Set<Int> = [1, 3, 4, 5, 6]
        #expect(batch.cue(for: 2, visible: visible) == nil)
        #expect(batch.cue(for: 1, visible: visible)?.delay == 0)
        #expect(batch.cue(for: 3, visible: visible)?.delay == 0.03)
        #expect(batch.cue(for: 6, visible: visible)?.delay == 0.09)

        var player = PageEntrancePlayback()
        let first = try #require(batch.cue(for: 1, visible: visible))
        let last = try #require(batch.cue(for: 6, visible: visible))
        let firstClaim = player.claim(first, now: start)
        let replay = player.claim(first, now: start)
        let expired = player.claim(last, now: start.advanced(by: .milliseconds(421)))
        player.discard(through: batch.receivedAt)
        let afterDiscard = player.claim(last, now: start)
        #expect(firstClaim)
        #expect(!replay)
        #expect(!expired)
        #expect(!afterDiscard)
    }
}
