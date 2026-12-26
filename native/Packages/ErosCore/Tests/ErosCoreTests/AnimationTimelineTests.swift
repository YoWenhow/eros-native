import Foundation
import Testing
import ErosCore

struct AnimationTimelineTests {
    @Test func timingAndBounds() {
        #expect(ReaderAnimation.delay(0) == .milliseconds(100))
        #expect(ReaderAnimation.delay(0.001) == .milliseconds(20))
        #expect(ReaderAnimation.delay(0.25) == .milliseconds(250))
        #expect(ReaderAnimation.gif.repetitions(0) == nil)
        #expect(ReaderAnimation.webP.repetitions(2) == 2)
        #expect(ReaderAnimation.gif.repetitions(2) == 3)
        for bytes in [Data("GIF89a".utf8), Data("RIFF1234WEBP".utf8)] {
            #expect(ReaderAnimation(data: bytes, count: 3, width: 32, height: 32) != nil)
            #expect(ReaderAnimation(data: bytes, count: 1, width: 32, height: 32) == nil)
            #expect(ReaderAnimation(data: bytes, count: 3, width: 9000, height: 1) == nil)
        }
        #expect(ReaderAnimation(data: Data(), count: 2, width: 32, height: 32) == nil)
    }
}
