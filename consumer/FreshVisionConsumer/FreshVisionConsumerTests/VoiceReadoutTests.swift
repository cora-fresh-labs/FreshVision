import AVFoundation
import XCTest
@testable import FreshVisionConsumer

@MainActor
final class VoiceReadoutTests: XCTestCase {
  private func defaults() -> UserDefaults {
    let name = "voice-tests-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
  }

  private func grade(_ level: LiveVerdictLevel, _ name: String?) -> LiveGradeResult {
    LiveGradeResult(level: level, produceName: name, reason: "Firm skin, good colour", confidence: 0.9)
  }

  func testVoiceIsOnByDefaultAndPersistsOff() {
    let d = defaults()
    let speaker = VerdictSpeaker(defaults: d)
    XCTAssertTrue(speaker.isVoiceEnabled)
    speaker.isVoiceEnabled = false
    XCTAssertFalse(VerdictSpeaker(defaults: d).isVoiceEnabled)
  }

  func testVoiceOffNeverSpeaksLive() {
    let speaker = VerdictSpeaker(defaults: defaults())
    speaker.isVoiceEnabled = false
    XCTAssertFalse(speaker.shouldSpeakLive(grade(.worthBuying, "Banana")))
  }

  func testPointAtFruitIsNeverSpoken() {
    let speaker = VerdictSpeaker(defaults: defaults())
    XCTAssertFalse(speaker.shouldSpeakLive(grade(.pointAtFruit, nil)))
  }

  func testFirstRealVerdictSpeaksAndSameVerdictDoesNotChatter() {
    let speaker = VerdictSpeaker(defaults: defaults())
    let t0 = Date()
    let banana = grade(.worthBuying, "Banana")
    XCTAssertTrue(speaker.shouldSpeakLive(banana, now: t0))
    speaker.considerLive(banana, now: t0)
    XCTAssertFalse(speaker.shouldSpeakLive(banana, now: t0.addingTimeInterval(1.8)))
    XCTAssertFalse(speaker.shouldSpeakLive(banana, now: t0.addingTimeInterval(9)))
    XCTAssertTrue(speaker.shouldSpeakLive(banana, now: t0.addingTimeInterval(16)))
  }

  func testChangedVerdictSpeaksAfterMinimumGap() {
    let speaker = VerdictSpeaker(defaults: defaults())
    let t0 = Date()
    speaker.considerLive(grade(.worthBuying, "Banana"), now: t0)
    let skip = grade(.skip, "Banana")
    XCTAssertFalse(speaker.shouldSpeakLive(skip, now: t0.addingTimeInterval(2)))
    XCTAssertTrue(speaker.shouldSpeakLive(skip, now: t0.addingTimeInterval(4.5)))
    XCTAssertTrue(speaker.shouldSpeakLive(grade(.worthBuying, "Avocado"), now: t0.addingTimeInterval(4.5)))
  }

  func testFruitLeavingViewRearmsSameVerdict() {
    let speaker = VerdictSpeaker(defaults: defaults())
    let t0 = Date()
    let banana = grade(.worthBuying, "Banana")
    speaker.considerLive(banana, now: t0)
    _ = speaker.shouldSpeakLive(grade(.pointAtFruit, nil), now: t0.addingTimeInterval(5))
    _ = speaker.shouldSpeakLive(grade(.pointAtFruit, nil), now: t0.addingTimeInterval(8.5))
    XCTAssertNil(speaker.lastLiveKey)
    XCTAssertTrue(speaker.shouldSpeakLive(banana, now: t0.addingTimeInterval(9)))
  }

  func testLiveSpokenTextLeadsWithVerdict() {
    XCTAssertEqual(
      VerdictSpeaker.liveSpokenText(for: grade(.worthBuying, "Hass Avocado")),
      "Worth buying. Hass Avocado. Firm skin, good colour")
  }

  func testPreferredVoiceIsEnglishWhenAvailable() {
    if let voice = VerdictSpeaker.preferredVoice() {
      XCTAssertTrue(voice.language.hasPrefix("en"))
    }
  }

  func testAudioSessionUsesPlaybackSoSilentModeStillPlays() {
    VerdictSpeaker.prepareAudioSession()
    XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
  }
}
