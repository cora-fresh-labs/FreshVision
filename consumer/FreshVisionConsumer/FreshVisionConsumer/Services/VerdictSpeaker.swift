import AVFoundation
import Combine

/// Speaks verdicts with the on-device iOS voice (free, works offline and in Silent Mode).
/// The old path fetched "Emma" audio from the Supabase speak-verdict function, but Build 2/3
/// ship without a Supabase URL, so every request failed with "not connected".
@MainActor
final class VerdictSpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
  static let voiceDefaultsKey = "freshvision.voiceEnabled"

  @Published private(set) var isLoading = false
  @Published private(set) var isPlaying = false
  @Published private(set) var message: String?
  @Published var isVoiceEnabled: Bool {
    didSet {
      defaults.set(isVoiceEnabled, forKey: Self.voiceDefaultsKey)
      if !isVoiceEnabled { stop() }
    }
  }

  private let defaults: UserDefaults
  private let synthesizer = AVSpeechSynthesizer()
  private var currentUtterance: AVSpeechUtterance?

  // Live readout de-duplication.
  private(set) var lastLiveKey: String?
  private(set) var lastLiveSpokeAt: Date?
  private var pointAwaySince: Date?
  let liveMinGap: TimeInterval
  let liveRepeatAfter: TimeInterval
  let pointAwayReset: TimeInterval

  init(
    defaults: UserDefaults = .standard,
    liveMinGap: TimeInterval = 4,
    liveRepeatAfter: TimeInterval = 15,
    pointAwayReset: TimeInterval = 3
  ) {
    self.defaults = defaults
    self.liveMinGap = liveMinGap
    self.liveRepeatAfter = liveRepeatAfter
    self.pointAwayReset = pointAwayReset
    if defaults.object(forKey: Self.voiceDefaultsKey) == nil {
      isVoiceEnabled = true
    } else {
      isVoiceEnabled = defaults.bool(forKey: Self.voiceDefaultsKey)
    }
    super.init()
    synthesizer.delegate = self
    synthesizer.usesApplicationAudioSession = true
    Self.prepareAudioSession()
  }

  /// Playback category so speech is audible with the ring/silent switch on Silent.
  static func prepareAudioSession() {
    let audio = AVAudioSession.sharedInstance()
    try? audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
  }

  // MARK: Manual capture / result screen

  /// Speaks a saved scan's verdict. Kept signature-compatible with the old Emma call.
  func speak(scanID: UUID, api: FreshVisionAPI? = nil, text: String = "") {
    guard isVoiceEnabled else { return }
    speakText(text, interrupt: true)
  }

  func speakScan(_ scan: ScanRecord) {
    guard isVoiceEnabled, let text = Self.spokenText(for: scan) else { return }
    speakText(text, interrupt: true)
  }

  static func spokenText(for scan: ScanRecord) -> String? {
    guard let verdict = scan.verdict else { return nil }
    let fruit = scan.fruit?.displayName
    let reason = (scan.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    var parts = [verdict.rawValue.replacingOccurrences(of: " — ", with: ", ")]
    if let fruit, !reason.localizedCaseInsensitiveContains(fruit) { parts.append(fruit) }
    if !reason.isEmpty { parts.append(reason) }
    return parts.joined(separator: ". ")
  }

  // MARK: Live readout

  static func liveKey(for grade: LiveGradeResult) -> String {
    "\(grade.level)|\((grade.produceName ?? "").lowercased())"
  }

  static func liveSpokenText(for grade: LiveGradeResult) -> String {
    var parts = [grade.level.badgeTitle]
    if let name = grade.produceName, !name.isEmpty { parts.append(name) }
    let reason = grade.reason.trimmingCharacters(in: .whitespacesAndNewlines)
    if !reason.isEmpty, reason.caseInsensitiveCompare(grade.level.badgeTitle) != .orderedSame {
      parts.append(reason)
    }
    return parts.joined(separator: ". ")
  }

  /// Pure decision: never speaks "Point at fruit"; speaks a new fruit/verdict after a short gap;
  /// repeats the same verdict only after liveRepeatAfter; re-arms after the fruit leaves view.
  func shouldSpeakLive(_ grade: LiveGradeResult, now: Date = Date()) -> Bool {
    guard isVoiceEnabled else { return false }
    if grade.level == .pointAtFruit {
      if pointAwaySince == nil { pointAwaySince = now }
      if let since = pointAwaySince, now.timeIntervalSince(since) >= pointAwayReset {
        lastLiveKey = nil
      }
      return false
    }
    pointAwaySince = nil
    let key = Self.liveKey(for: grade)
    guard let lastAt = lastLiveSpokeAt else { return true }
    let elapsed = now.timeIntervalSince(lastAt)
    if key != lastLiveKey { return elapsed >= liveMinGap }
    return elapsed >= liveRepeatAfter
  }

  func considerLive(_ grade: LiveGradeResult, now: Date = Date()) {
    guard shouldSpeakLive(grade, now: now) else { return }
    lastLiveKey = Self.liveKey(for: grade)
    lastLiveSpokeAt = now
    speakText(Self.liveSpokenText(for: grade), interrupt: true)
  }

  func resetLiveMemory() {
    lastLiveKey = nil
    lastLiveSpokeAt = nil
    pointAwaySince = nil
  }

  // MARK: Playback

  func speakText(_ text: String, interrupt: Bool) {
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    if synthesizer.isSpeaking {
      guard interrupt else { return }
      synthesizer.stopSpeaking(at: .immediate)
    }
    Self.prepareAudioSession()
    try? AVAudioSession.sharedInstance().setActive(true)
    let utterance = AVSpeechUtterance(string: clean)
    utterance.voice = Self.preferredVoice()
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate
    utterance.pitchMultiplier = 1.0
    currentUtterance = utterance
    message = nil
    isPlaying = true
    synthesizer.speak(utterance)
  }

  /// Prefers an enhanced/premium English voice (Australian first), falls back to any English voice.
  static func preferredVoice() -> AVSpeechSynthesisVoice? {
    let voices = AVSpeechSynthesisVoice.speechVoices()
    let ranked = voices.filter { $0.language.hasPrefix("en") }.sorted { a, b in
      score(a) > score(b)
    }
    return ranked.first ?? AVSpeechSynthesisVoice(language: "en-US")
  }

  private static func score(_ v: AVSpeechSynthesisVoice) -> Int {
    var s = 0
    switch v.quality {
    case .premium: s += 30
    case .enhanced: s += 20
    default: break
    }
    if v.language == "en-AU" { s += 5 } else if v.language == "en-US" { s += 3 }
    return s
  }

  func stop() {
    if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
    currentUtterance = nil
    isLoading = false
    isPlaying = false
    message = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func invalidate(_ id: UUID) {}

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    let finished = ObjectIdentifier(utterance)
    Task { @MainActor [weak self] in
      guard let self, let current = self.currentUtterance, ObjectIdentifier(current) == finished else { return }
      self.currentUtterance = nil
      self.isPlaying = false
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    let cancelled = ObjectIdentifier(utterance)
    Task { @MainActor [weak self] in
      guard let self, let current = self.currentUtterance, ObjectIdentifier(current) == cancelled else { return }
      self.currentUtterance = nil
      self.isPlaying = false
    }
  }
}
