import Testing
import ErosCore

struct DisplayFrameRatePreferenceTests {
    @Test(arguments: zip([60, 90, 120, 144], [60, 90, 120, 120]))
    func targetRespectsTheDisplayLimit(_ screenMaximum: Int, expected: Int) {
        #expect(DisplayFrameRatePreference.target(
            prefers120Hz: true, sceneIsActive: true, screenMaximum: screenMaximum
        ) == expected)
    }

    @Test func togglingOrDeactivatingClearsTheRequest() {
        #expect(DisplayFrameRatePreference.target(prefers120Hz: false, sceneIsActive: true, screenMaximum: 120) == nil)
        #expect(DisplayFrameRatePreference.target(prefers120Hz: true, sceneIsActive: true, screenMaximum: 120) == 120)
        #expect(DisplayFrameRatePreference.target(prefers120Hz: false, sceneIsActive: true, screenMaximum: 120) == nil)
        #expect(DisplayFrameRatePreference.target(prefers120Hz: true, sceneIsActive: false, screenMaximum: 120) == nil)
        #expect(DisplayFrameRatePreference.target(prefers120Hz: true, sceneIsActive: true, screenMaximum: 120) == 120)
    }

    @Test func unknownDisplayLimitDoesNotMakeARequest() {
        #expect(DisplayFrameRatePreference.target(prefers120Hz: true, sceneIsActive: true, screenMaximum: 0) == nil)
    }
}
