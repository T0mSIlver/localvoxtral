import SpeechEngineText
import XCTest

final class VoxtralDecodeTuningTests: XCTestCase {
    func testTheStockDelayDecodesWithNoExtraRule() {
        for delayMs in [160, 480, 2_400] {
            let tuning = VoxtralDecodeTuning(delayMs: delayMs)
            XCTAssertNil(tuning.wordNudge, "\(delayMs) ms")
            XCTAssertEqual(tuning.trailingSilenceSamples, 0, "\(delayMs) ms")
            XCTAssertFalse(tuning.takesPrefixTerms, "\(delayMs) ms")
        }
    }

    func testAnEightyMillisecondDelayGetsTheNudgeTheSilenceAndTheTerms() {
        let tuning = VoxtralDecodeTuning(delayMs: 80)
        XCTAssertEqual(tuning.wordNudge, .init(window: 8, threshold: 0.35))
        XCTAssertEqual(tuning.trailingSilenceSamples, 12_800)
        XCTAssertTrue(tuning.takesPrefixTerms)
    }

    func testALaunchFlagOverridesEitherRuleAtAnyDelay() {
        XCTAssertNil(VoxtralDecodeTuning(delayMs: 80, nudgeWindow: 0).wordNudge)
        XCTAssertEqual(
            VoxtralDecodeTuning(delayMs: 80, trailingSilenceMilliseconds: 0).trailingSilenceSamples, 0)
        XCTAssertEqual(
            VoxtralDecodeTuning(delayMs: 480, nudgeThreshold: 0.5).wordNudge,
            .init(window: 8, threshold: 0.5))
        XCTAssertEqual(
            VoxtralDecodeTuning(delayMs: 480, nudgeWindow: 12).wordNudge,
            .init(window: 12, threshold: 0.35))
    }
}
