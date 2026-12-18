import XCTest
@testable import FreshVisionConsumer

private final class StandaloneProtocol: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var handler: ((URLRequest, Data) throws -> (Int, Data))?
  nonisolated(unsafe) static var failure: URLError?
  static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read <= 0 { break }
      data.append(buffer, count: read)
    }
    return data
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    if let failure = Self.failure { client?.urlProtocol(self, didFailWithError: failure); return }
    do {
      let (status, data) = try Self.handler!(request, Self.body(of: request))
      let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                     headerFields: ["Content-Type": "application/json"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch { client?.urlProtocol(self, didFailWithError: error) }
  }
  override func stopLoading() {}
}

final class StandaloneAnalyzeTests: XCTestCase {
  private let standalone = URL(string: "https://freshvision-standalone.vercel.app/api/analyze")!
  private let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])

  override func setUp() {
    StandaloneProtocol.handler = nil
    StandaloneProtocol.failure = nil
  }

  private func api(analyze: URL?, supabase: Bool = false) -> FreshVisionAPI {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StandaloneProtocol.self]
    return FreshVisionAPI(
      configuration: .init(
        supabaseURL: supabase ? URL(string: "https://fixture.invalid") : nil,
        supabaseAnonKey: supabase ? "public-fixture" : "", analyzeURL: analyze),
      session: URLSession(configuration: config), tokenProvider: { "fixture-user-jwt" })
  }

  private func reply(_ json: String, status: Int = 200) -> (Int, Data) { (status, Data(json.utf8)) }

  private func analyze(_ json: String, status: Int = 200) async throws -> FruitAnalysisResponse {
    StandaloneProtocol.handler = { _, _ in self.reply(json, status: status) }
    return try await api(analyze: standalone).analyze(scanID: UUID(), imageData: photo, source: .iPhone)
  }

  func testStandaloneRequestPostsImageAndMimeTypeWithoutKeys() async throws {
    StandaloneProtocol.handler = { request, body in
      XCTAssertEqual(request.url, self.standalone)
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
      XCTAssertNil(request.value(forHTTPHeaderField: "apikey"))
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
      XCTAssertEqual(Set(json.keys), ["image", "mimeType"])
      XCTAssertEqual(json["image"], self.photo.base64EncodedString())
      XCTAssertEqual(json["mimeType"], "image/jpeg")
      return self.reply(#"{"produce":"Hass Avocado","score":"good","confidence":0.9,"verdict":"Good pick.","details":"Firm.","tip":"Ripen on counter.","shelfLife":"3-5 days"}"#)
    }
    _ = try await api(analyze: standalone).analyze(scanID: UUID(), imageData: photo, source: .metaGlasses)
  }

  func testStandaloneWorksEvenWhenSupabaseIsAlsoConfigured() async throws {
    StandaloneProtocol.handler = { request, _ in
      XCTAssertEqual(request.url?.path, "/api/analyze")
      return self.reply(#"{"produce":"Banana","score":"excellent","confidence":0.8,"verdict":"Peak.","details":"","tip":"","shelfLife":"--"}"#)
    }
    let result = try await api(analyze: standalone, supabase: true)
      .analyze(scanID: UUID(), imageData: photo, source: .iPhone)
    XCTAssertEqual(result.verdict, .readyNow)
  }

  func testSupabaseModeIsUnchangedWhenStandaloneURLIsMissing() async throws {
    StandaloneProtocol.handler = { request, _ in
      XCTAssertEqual(request.url?.path, "/functions/v1/analyze-fruit")
      XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "public-fixture")
      return self.reply(#"{"supported":true,"fruit":"apple","verdict":"Buy — ready now","reason":"Crisp.","issue":null,"confidence":0.7}"#)
    }
    let result = try await api(analyze: nil, supabase: true)
      .analyze(scanID: UUID(), imageData: photo, source: .iPhone)
    XCTAssertEqual(result.fruit, .apple)
  }

  func testScoresMapToConsumerVerdicts() async throws {
    let cases: [(String, FruitVerdict)] = [
      ("excellent", .readyNow), ("good", .readyNow), ("fair", .ripeSoon), ("poor", .damaged),
      ("GOOD", .readyNow), ("weird", .ripeSoon),
    ]
    for (score, expected) in cases {
      let result = try await analyze(#"{"produce":"Navel Orange","score":"\#(score)","confidence":0.7,"verdict":"Looks ok.","details":"Even color.","tip":"Keep cool.","shelfLife":"7+ days"}"#)
      XCTAssertEqual(result.verdict, expected, score)
      XCTAssertEqual(result.reason, "Navel Orange Looks ok. Even color. Keep cool. Shelf life: 7+ days.", score)
      XCTAssertNil(result.issue)
    }
  }

  func testProduceNamesMapToTheFiveConsumerFruits() {
    XCTAssertEqual(StandaloneAnalyzeResponse.fruitKind(for: "hass avocado"), .avocado)
    XCTAssertEqual(StandaloneAnalyzeResponse.fruitKind(for: "cavendish banana"), .banana)
    XCTAssertEqual(StandaloneAnalyzeResponse.fruitKind(for: "red grapes"), .grapes)
    XCTAssertEqual(StandaloneAnalyzeResponse.fruitKind(for: "strawberries"), .strawberries)
    XCTAssertEqual(StandaloneAnalyzeResponse.fruitKind(for: "granny smith apple"), .apple)
    XCTAssertNil(StandaloneAnalyzeResponse.fruitKind(for: "pineapple"))
    XCTAssertNil(StandaloneAnalyzeResponse.fruitKind(for: "navel orange"))
  }

  func testOtherProduceStillGetsAVerdictAndKeepsItsName() async throws {
    let result = try await analyze(#"{"produce":"Navel Orange","score":"good","confidence":0.9,"verdict":"Good pick.","details":"","tip":"","shelfLife":"--"}"#)
    XCTAssertNil(result.fruit)
    XCTAssertFalse(result.supported)
    XCTAssertEqual(result.verdict, .readyNow)
    XCTAssertEqual(result.reason, "Navel Orange Good pick.")
  }

  func testUnknownProduceBecomesNoFruit() async throws {
    let result = try await analyze(#"{"produce":"Unknown","score":"fair","confidence":0,"verdict":"Point camera at fresh produce","details":"No produce detected in frame.","tip":"Center item with good lighting.","shelfLife":"--"}"#)
    XCTAssertNil(result.verdict)
    XCTAssertEqual(result.issue, .noFruit)
    XCTAssertEqual(result.shopperMessage, "I can’t see one piece of fruit. Try moving closer.")
  }

  func testMissingFieldsAndOutOfRangeConfidenceAreTolerated() async throws {
    let result = try await analyze(#"{"produce":"Avocado","score":"poor","confidence":4.2}"#)
    XCTAssertEqual(result.fruit, .avocado)
    XCTAssertEqual(result.verdict, .damaged)
    XCTAssertEqual(result.confidence, 1)
    XCTAssertEqual(result.reason, "")
  }

  func testServerErrorMessageIsSurfaced() async {
    do {
      _ = try await analyze(#"{"error":"Image too large"}"#, status: 413)
      XCTFail("Expected server error")
    } catch { XCTAssertEqual(error.localizedDescription, "Image too large") }
  }

  func testServerErrorWithoutBodyGetsGenericMessage() async {
    do {
      _ = try await analyze("oops", status: 502)
      XCTFail("Expected server error")
    } catch { XCTAssertEqual(error.localizedDescription, "FreshVision couldn’t finish that scan.") }
  }

  func testMalformedSuccessBodyIsRejected() async {
    do {
      _ = try await analyze("[1,2,3]")
      XCTFail("Expected invalid response")
    } catch { XCTAssertEqual(error.localizedDescription, "I couldn’t read that result. Please try again.") }
  }

  func testOfflineAndTimeoutAreActionable() async {
    StandaloneProtocol.failure = URLError(.notConnectedToInternet)
    do {
      _ = try await api(analyze: standalone).analyze(scanID: UUID(), imageData: photo, source: .iPhone)
      XCTFail("Expected offline error")
    } catch { XCTAssertTrue(error.localizedDescription.contains("offline")) }
    StandaloneProtocol.failure = URLError(.timedOut)
    do {
      _ = try await api(analyze: standalone).analyze(scanID: UUID(), imageData: photo, source: .iPhone)
      XCTFail("Expected timeout")
    } catch { XCTAssertEqual(error.localizedDescription, "That took too long. Please try again.") }
  }

  func testStandaloneURLMustBeHTTPS() {
    XCTAssertTrue(AppConfiguration(supabaseURL: nil, supabaseAnonKey: "", analyzeURL: standalone).usesStandaloneAnalysis)
    XCTAssertFalse(AppConfiguration(supabaseURL: nil, supabaseAnonKey: "", analyzeURL: URL(string: "http://example.com/api/analyze")).usesStandaloneAnalysis)
    XCTAssertFalse(AppConfiguration(supabaseURL: nil, supabaseAnonKey: "").usesStandaloneAnalysis)
  }
}
