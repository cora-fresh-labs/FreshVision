import Foundation

enum LiveVerdictLevel: Equatable, Sendable {
  case worthBuying
  case checkCloser
  case skip
  case pointAtFruit

  var badgeTitle: String {
    switch self {
    case .worthBuying: "Worth buying"
    case .checkCloser: "Check closer"
    case .skip: "Skip"
    case .pointAtFruit: "Point at fruit"
    }
  }
}

struct LiveGradeResult: Equatable, Sendable {
  let level: LiveVerdictLevel
  let produceName: String?
  let reason: String
  let shelfLife: String?
  let confidence: Double
  let updatedAt: Date

  init(
    level: LiveVerdictLevel,
    produceName: String?,
    reason: String,
    shelfLife: String? = nil,
    confidence: Double,
    updatedAt: Date = Date()
  ) {
    self.level = level
    self.produceName = produceName
    self.reason = reason
    self.shelfLife = shelfLife
    self.confidence = confidence
    self.updatedAt = updatedAt
  }

  init(standalone: StandaloneAnalyzeResponse, updatedAt: Date = Date()) {
    let name = standalone.produce.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = name.lowercased()
    self.updatedAt = updatedAt
    self.confidence = standalone.confidence

    if lower.isEmpty || lower == "unknown" || standalone.confidence <= 0 {
      self.level = .pointAtFruit
      self.produceName = nil
      let text = standalone.verdict.trimmingCharacters(in: .whitespacesAndNewlines)
      self.reason = text.isEmpty ? "Point camera at fresh fruit" : text
      self.shelfLife = nil
      return
    }

    switch standalone.score.lowercased() {
    case "excellent", "good":
      self.level = .worthBuying
    case "poor":
      self.level = .skip
    default:
      self.level = .checkCloser
    }

    self.produceName = name
    let verdictText = standalone.verdict.trimmingCharacters(in: .whitespacesAndNewlines)
    let detailsText = standalone.details.trimmingCharacters(in: .whitespacesAndNewlines)
    self.reason = verdictText.isEmpty ? detailsText : verdictText
    let life = standalone.shelfLife.trimmingCharacters(in: .whitespacesAndNewlines)
    self.shelfLife = (life.isEmpty || life == "--") ? nil : life
  }

  init(analysis: FruitAnalysisResponse, updatedAt: Date = Date()) {
    self.updatedAt = updatedAt
    self.confidence = analysis.confidence
    guard let verdict = analysis.verdict, analysis.issue == nil else {
      self.level = .pointAtFruit
      self.produceName = nil
      self.reason = analysis.shopperMessage ?? "Point camera at fresh fruit"
      self.shelfLife = nil
      return
    }
    switch verdict {
    case .readyNow: self.level = .worthBuying
    case .ripeSoon: self.level = .checkCloser
    case .overripe, .underripe, .damaged: self.level = .skip
    }
    self.produceName = analysis.fruit?.displayName
    self.reason = analysis.reason
    self.shelfLife = nil
  }
}
