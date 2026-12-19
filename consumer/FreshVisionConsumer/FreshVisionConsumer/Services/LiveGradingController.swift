import Foundation

@MainActor
final class LiveGradingController: ObservableObject {
  @Published var isEnabled = true
  @Published private(set) var isScanning = false
  @Published private(set) var latestGrade: LiveGradeResult?
  @Published private(set) var statusNote: String?
  /// Called with every successful live grade so the voice readout can decide whether to speak.
  var onGrade: (@MainActor (LiveGradeResult) -> Void)?

  private let api: FreshVisionAPI
  private let cadence: Duration
  private let retryBackoff: Duration
  private var loopTask: Task<Void, Never>?
  private var inFlight = false

  init(
    api: FreshVisionAPI = FreshVisionAPI(),
    cadence: Duration = .milliseconds(1800),
    retryBackoff: Duration = .milliseconds(3500)
  ) {
    self.api = api
    self.cadence = cadence
    self.retryBackoff = retryBackoff
  }

  func start(frameProvider: @escaping @MainActor () async -> Data?) {
    guard isEnabled else {
      stop()
      return
    }
    guard loopTask == nil else { return }
    statusNote = nil
    loopTask = Task { [weak self] in
      guard let self else { return }
      // Brief settle delay so autofocus/exposure locks before the first live frame.
      try? await Task.sleep(for: .milliseconds(450))
      while !Task.isCancelled {
        let cycleStart = ContinuousClock.now
        var hadError = false

        if !self.inFlight, let jpegData = await frameProvider(), !jpegData.isEmpty {
          self.inFlight = true
          self.isScanning = true
          do {
            let grade = try await self.api.analyzeLive(imageData: jpegData)
            if !Task.isCancelled {
              self.latestGrade = grade
              self.statusNote = nil
              self.onGrade?(grade)
            }
          } catch is CancellationError {
            self.inFlight = false
            self.isScanning = false
            break
          } catch {
            hadError = true
            if !Task.isCancelled {
              self.statusNote = "Reconnecting…"
            }
          }
          self.inFlight = false
          self.isScanning = false
        }

        let targetWait = hadError ? self.retryBackoff : self.cadence
        let elapsed = cycleStart.duration(to: .now)
        let remaining = targetWait - elapsed
        if remaining > .zero {
          try? await Task.sleep(for: remaining)
        } else {
          try? await Task.sleep(for: .milliseconds(250))
        }
      }
      self.isScanning = false
      self.loopTask = nil
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
    isScanning = false
    inFlight = false
  }

  func toggle(frameProvider: @escaping @MainActor () async -> Data?) {
    isEnabled.toggle()
    if isEnabled {
      statusNote = nil
      start(frameProvider: frameProvider)
    } else {
      stop()
      statusNote = "Live paused"
    }
  }
}
