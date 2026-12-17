import XCTest
import Observation
import ErosCore
import ErosServices

@MainActor private final class ForegroundProvider:ClipboardLinkProvider {
    var reads=0
    let text:String?
    let changeCount: Int?

    init(_ text: String?, changeCount: Int? = nil) {
        self.text = text
        self.changeCount = changeCount
    }

    func snapshot() async -> ClipboardLinkSnapshot {
        reads += 1
        return ClipboardLinkSnapshot(text: text, changeCount: changeCount)
    }
}
@MainActor private final class DelayedForegroundProvider:ClipboardLinkProvider {
    var reads=0
    var continuation:CheckedContinuation<ClipboardLinkSnapshot,Never>?
    func snapshot() async -> ClipboardLinkSnapshot {
        reads+=1;return await withCheckedContinuation{continuation=$0}
    }
    func finish(_ text:String) {continuation?.resume(returning:ClipboardLinkSnapshot(text:text));continuation=nil}
}
private actor ForegroundClock:ErosCore.Clock {
    private var time=0.0
    private var waiters:[UUID:(Double,CheckedContinuation<Void,any Error>)]=[:]
    var pending:Int {waiters.count}
    func now() -> Date {Date(timeIntervalSince1970:time)}
    func sleep(seconds:TimeInterval) async throws {
        let id=UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation{waiters[id]=(time+seconds,$0)}
        } onCancel:{Task{await self.cancel(id)}}
    }
    private func cancel(_ id:UUID) {waiters.removeValue(forKey:id)?.1.resume(throwing:CancellationError())}
    func advance(_ seconds:Double) {
        time+=seconds
        for (id,item) in waiters where item.0<=time {
            waiters.removeValue(forKey:id);item.1.resume()
        }
    }
}
private actor LateForegroundClock:ErosCore.Clock {
    private var waiters:[CheckedContinuation<Void,Never>?]=[]
    var count:Int {waiters.count}
    func now() -> Date {Date(timeIntervalSince1970:0)}
    func sleep(seconds:TimeInterval) async {
        await withCheckedContinuation{waiters.append($0)}
    }
    func fire(_ index:Int) {let value=waiters[index];waiters[index]=nil;value?.resume()}
}
private struct FailingForegroundClock:ErosCore.Clock {
    func now() async -> Date {Date(timeIntervalSince1970:0)}
    func sleep(seconds:TimeInterval) async throws {throw AppError.transport(code:-1)}
}
@MainActor final class ForegroundClipboardPromptTests:XCTestCase {
    private let link="https://exhentai.org/g/42/012345abcd/"
    private func until(_ condition:@MainActor () async -> Bool) async {
        for _ in 0..<10000 {if await condition(){return};await Task.yield()}
        XCTFail("foreground action did not settle")
    }
    func testOneReadPerForegroundAndNoInactivePermissionLoop() async {
        let provider=ForegroundProvider(link),clock=ForegroundClock(),model=ForegroundClipboardPrompt(clock:clock)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        model.phase(.inactive,provider:provider,allowsPresentation:{true})
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{let n=await clock.pending;return !model.checking && n==1}
        XCTAssertEqual(provider.reads,1);XCTAssertEqual(model.candidates.count,1)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        XCTAssertEqual(provider.reads,1)
        model.phase(.background,provider:provider,allowsPresentation:{true})
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{!model.checking}
        XCTAssertEqual(provider.reads,2);model.suppress()
    }
    func testDisabledOnColdLaunchAndReenableWaitForTheNextRealForeground() async {
        let provider = ForegroundProvider(link), model = ForegroundClipboardPrompt()
        var enabled = false
        func phase(_ value: ClipboardAppPhase) {
            model.phase(value, provider: provider, isReadEnabled: { enabled }, allowsPresentation: { true })
        }
        phase(.active)
        XCTAssertFalse(model.checking)
        phase(.inactive)
        phase(.active)
        phase(.background)
        phase(.active)
        enabled = true
        phase(.inactive)
        phase(.active)
        XCTAssertEqual(provider.reads, 0)
        XCTAssertTrue(model.candidates.isEmpty)

        phase(.background)
        phase(.active)
        phase(.inactive)
        phase(.active)
        await until { !model.checking }
        XCTAssertEqual(provider.reads, 1)
        XCTAssertEqual(model.candidates.count, 1)
        model.suppress()
    }

    func testQueuedReadRechecksPreferenceEvenBeforeTheSettingsObserverRuns() async {
        let provider = ForegroundProvider(link), model = ForegroundClipboardPrompt()
        var enabled = true
        model.phase(.active, provider: provider, isReadEnabled: { enabled }, allowsPresentation: { true })
        XCTAssertTrue(model.checking)
        enabled = false
        await until { !model.checking }
        XCTAssertEqual(provider.reads, 0)
        XCTAssertTrue(model.candidates.isEmpty)
    }

    func testDisablingInvalidatesAnAlreadyStartedReadEvenIfReenabledBeforeItReturns() async {
        let provider = DelayedForegroundProvider(), clock = ForegroundClock()
        let model = ForegroundClipboardPrompt(clock: clock)
        var enabled = true
        func phase(_ value: ClipboardAppPhase) {
            model.phase(value, provider: provider, isReadEnabled: { enabled }, allowsPresentation: { true })
        }
        phase(.active)
        await until { provider.continuation != nil }
        enabled = false
        model.suppress()
        enabled = true
        provider.finish(link)
        phase(.inactive)
        phase(.active)
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(provider.reads, 1)
        XCTAssertFalse(model.checking)
        XCTAssertTrue(model.candidates.isEmpty)
        let expiryCount = await clock.pending
        XCTAssertEqual(expiryCount, 0)
    }

    func testTenSecondExpiryDoesNotRestartOrReread() async {
        let provider=ForegroundProvider(link),clock=ForegroundClock(),model=ForegroundClipboardPrompt(clock:clock)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{let n=await clock.pending;return n==1 && !model.checking}
        await clock.advance(9);await Task.yield();XCTAssertEqual(model.candidates.count,1)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await clock.advance(1);await until{model.candidates.isEmpty}
        XCTAssertEqual(provider.reads,1)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        XCTAssertEqual(provider.reads,1)
    }
    func testReaderSuppressionStillReadsOnlyOnceAndDoesNotReappearOnExit() async {
        let provider=ForegroundProvider(link),model=ForegroundClipboardPrompt()
        var reading=true
        model.phase(.active,provider:provider,allowsPresentation:{!reading})
        await until{!model.checking}
        XCTAssertEqual(provider.reads,1);XCTAssertTrue(model.candidates.isEmpty)
        reading=false
        model.phase(.active,provider:provider,allowsPresentation:{!reading})
        XCTAssertEqual(provider.reads,1);XCTAssertTrue(model.candidates.isEmpty)
    }
    func testBackgroundLateReadCannotReplaceNewForegroundSnapshot() async {
        let old=DelayedForegroundProvider(),fresh=ForegroundProvider(link),model=ForegroundClipboardPrompt()
        model.phase(.active,provider:old,allowsPresentation:{true})
        await until{old.continuation != nil}
        model.phase(.background,provider:old,allowsPresentation:{true})
        model.phase(.active,provider:fresh,allowsPresentation:{true})
        old.finish("https://e-hentai.org/g/43/abcdef0123/")
        await until{!model.checking}
        XCTAssertEqual(old.reads,1);XCTAssertEqual(fresh.reads,1)
        XCTAssertEqual(model.candidates.first?.url.absoluteString,link);model.suppress()
    }
    func testDismissOwnerInvalidationAndTakeDoNotCreateExtraRead() async throws {
        let provider = ForegroundProvider(link, changeCount: 42), model = ForegroundClipboardPrompt()
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{!model.checking}
        let candidate=try XCTUnwrap(model.candidates.first)
        let selection = try XCTUnwrap(model.take(candidate))
        XCTAssertEqual(selection.target, candidate.target)
        XCTAssertEqual(selection.changeCount, 42)
        XCTAssertNil(model.take(candidate));XCTAssertTrue(model.candidates.isEmpty)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        XCTAssertEqual(provider.reads,1)
        model.phase(.background,provider:provider,allowsPresentation:{true})
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{!model.checking}
        model.suppress()
        model.phase(.active,provider:provider,allowsPresentation:{true})
        XCTAssertEqual(provider.reads,2);XCTAssertTrue(model.candidates.isEmpty)
    }
    func testInvalidOrUnavailableContentsAreSilentAndNotRetried() async {
        for value in [String?.none,"https://example.net/not-eh","bad"] {
            let provider=ForegroundProvider(value),model=ForegroundClipboardPrompt()
            model.phase(.active,provider:provider,allowsPresentation:{true})
            await until{!model.checking}
            XCTAssertTrue(model.candidates.isEmpty)
            model.phase(.inactive,provider:provider,allowsPresentation:{true})
            model.phase(.active,provider:provider,allowsPresentation:{true})
            XCTAssertEqual(provider.reads,1)
        }
    }
    func testOldUncooperativeExpiryCannotDismissNewForegroundHint() async {
        let provider=ForegroundProvider(link),clock=LateForegroundClock(),model=ForegroundClipboardPrompt(clock:clock)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{await clock.count==1}
        model.phase(.background,provider:provider,allowsPresentation:{true})
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{await clock.count==2}
        await clock.fire(0)
        for _ in 0..<20 {await Task.yield()}
        XCTAssertEqual(model.candidates.count,1);XCTAssertEqual(provider.reads,2)
        model.suppress();await clock.fire(1)
    }
    func testExpiryFailureHidesHintAndDoesNotReread() async {
        let provider=ForegroundProvider(link),model=ForegroundClipboardPrompt(clock:FailingForegroundClock())
        model.phase(.active,provider:provider,allowsPresentation:{true})
        await until{!model.checking && model.candidates.isEmpty}
        XCTAssertEqual(provider.reads,1)
        model.phase(.active,provider:provider,allowsPresentation:{true})
        XCTAssertEqual(provider.reads,1)
    }
    func testReaderBlocksPendingSnapshotWhenTabChangesAndOldPageDisappears() async {
        let provider = DelayedForegroundProvider(), prompt = ForegroundClipboardPrompt()
        let generation = UUID(), old = UUID(), current = UUID()
        var pages = TabPageVisibility(generation: generation)
        pages.appear(id: old, tab: 0, selectedTab: 0, generation: generation, isRoot: true)
        let reader = ReaderPresentationTracker()
        prompt.phase(.active, provider: provider) { !reader.isReading(tab: 2, generation: generation) }
        await until { provider.continuation != nil }
        pages.appear(id: current, tab: 2, selectedTab: 2, generation: generation, isRoot: false)
        reader.set(id: current, tab: 2, generation: generation, visible: true)
        pages.disappear(id: old, tab: 0, generation: generation)
        XCTAssertEqual(pages.pages[2]?.id, current)
        provider.finish(link)
        await until { !prompt.checking }
        XCTAssertTrue(prompt.candidates.isEmpty)
        reader.reset()
        prompt.phase(.active, provider: provider) { true }
        XCTAssertEqual(provider.reads, 1)
        XCTAssertTrue(prompt.candidates.isEmpty)
    }

    func testProfileResetInvalidatesPendingSnapshotUntilAnotherForeground() async {
        let old = DelayedForegroundProvider(), fresh = ForegroundProvider(link)
        let prompt = ForegroundClipboardPrompt()
        prompt.phase(.active, provider: old) { true }
        await until { old.continuation != nil }
        prompt.suppress()
        prompt.phase(.active, provider: fresh) { true }
        XCTAssertEqual(fresh.reads, 0)
        prompt.phase(.background, provider: fresh) { true }
        prompt.phase(.active, provider: fresh) { true }
        await until { !prompt.checking }
        old.finish("https://e-hentai.org/g/43/abcdef0123/")
        await Task.yield()
        XCTAssertEqual(prompt.candidates.first?.url.absoluteString, link)
        XCTAssertEqual(fresh.reads, 1)
        prompt.suppress()
    }

    func testReaderRegistryIsPerTabGenerationAndPresentationIdentity() {
        let registry=ReaderPresentationTracker(),generation=UUID(),newGeneration=UUID(),a=UUID(),b=UUID(),other=UUID()
        registry.set(id:a,tab:0,generation:generation,visible:true)
        registry.set(id:b,tab:0,generation:generation,visible:true)
        registry.set(id:other,tab:2,generation:generation,visible:true)
        registry.set(id:a,tab:0,generation:generation,visible:false)
        XCTAssertTrue(registry.isReading(tab:0,generation:generation))
        XCTAssertFalse(registry.isReading(tab:1,generation:generation))
        XCTAssertFalse(registry.isReading(tab:0,generation:newGeneration))
        registry.set(id:b,tab:0,generation:generation,visible:false)
        XCTAssertFalse(registry.isReading(tab:0,generation:generation))
        XCTAssertTrue(registry.isReading(tab:2,generation:generation))
        registry.reset();XCTAssertFalse(registry.isReading(tab:2,generation:generation))
    }
}

/// Historical presentation registry used only by the sequence test.
@MainActor @Observable private final class ReaderPresentationTracker {
    private struct Presentation {let tab:Int;let generation:UUID}
    private var entries:[UUID:Presentation]=[:]
    init() {}
    func set(id:UUID,tab:Int,generation:UUID,visible:Bool) {
        if visible {entries[id]=Presentation(tab:tab,generation:generation)}
        else {entries.removeValue(forKey:id)}
    }
    func isReading(tab:Int,generation:UUID) -> Bool {
        entries.values.contains{$0.tab==tab && $0.generation==generation}
    }
    func reset() {entries=[:]}
}
