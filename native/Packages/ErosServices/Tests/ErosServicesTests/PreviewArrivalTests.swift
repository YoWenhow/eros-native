import Testing
import ErosServices

@MainActor struct PreviewArrivalTests {
    @Test func onlyAVisiblePlaceholderForTheSameKeyArmsAFade() {
        var arrival = PreviewArrivalState<String>()
        arrival.observe(key: "a", visible: true, ready: true)
        #expect(!arrival.waitsForImage("a"))
        arrival.observe(key: "a", visible: false, ready: false)
        #expect(!arrival.waitsForImage("a"))
        arrival.observe(key: "a", visible: true, ready: false)
        #expect(arrival.waitsForImage("a"))
        #expect(!arrival.waitsForImage("b"))
        arrival.observe(key: "a", visible: true, ready: true)
        #expect(!arrival.waitsForImage("a"))
    }

    @Test func presentationHistoryCanSurviveAnEvictedBitmapWithoutRetainingIt() {
        let memory = PreviewRenderMemory<String, Int>(maximumCost: 1, maximumCount: 1)
        let first = memory.entry(for: "a")
        memory.insert(1, for: "a", cost: 1)
        memory.recordPresentation("a")
        memory.insert(2, for: "b", cost: 1)
        #expect(first.value == nil)
        #expect(memory.count == 1)
        #expect(memory.hasPresented("a"))
        #expect(!memory.hasPresented("b"))
    }
}
