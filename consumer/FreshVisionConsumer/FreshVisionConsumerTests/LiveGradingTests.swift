import XCTest
@testable import FreshVisionConsumer

final class LiveGradingTests: XCTestCase {
  func testConfiguredSessionNeverMarksCameraUnavailable() {
    XCTAssertTrue(IPhoneCameraSource.shouldMarkUnavailable(alreadyConfigured: false, existingInputCount: 0))
    XCTAssertFalse(IPhoneCameraSource.shouldMarkUnavailable(alreadyConfigured: true, existingInputCount: 0))
    XCTAssertFalse(IPhoneCameraSource.shouldMarkUnavailable(alreadyConfigured: false, existingInputCount: 1))
    XCTAssertFalse(IPhoneCameraSource.shouldMarkUnavailable(alreadyConfigured: true, existingInputCount: 1))
  }

  func testStandaloneLiveRequestEncodesLiveMode() throws {
    let payload = StandaloneAnalyzeRequest(imageData: Data([0xFF, 0xD8, 0xFF, 0xE0]), mode: "live")
    let data = try JSONEncoder().encode(payload)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(json["mode"] as? String, "live")
    XCTAssertEqual(json["mimeType"] as? String, "image/jpeg")
    XCTAssertNotNil(json["image"] as? String)
  }

  func testLiveGradeMapsStandaloneScoresCorrectly() throws {
    func decode(_ json: String) throws -> StandaloneAnalyzeResponse {
      try JSONDecoder().decode(StandaloneAnalyzeResponse.self, from: Data(json.utf8))
    }

    let buy = LiveGradeResult(standalone: try decode(#"{"produce":"Hass Avocado","score":"excellent","confidence":0.94,"verdict":"Firm skin, ready today","details":"","tip":"","shelfLife":"1-2 days"}"#))
    XCTAssertEqual(buy.level, .worthBuying)
    XCTAssertEqual(buy.produceName, "Hass Avocado")
    XCTAssertEqual(buy.reason, "Firm skin, ready today")
    XCTAssertEqual(buy.shelfLife, "1-2 days")

    let check = LiveGradeResult(standalone: try decode(#"{"produce":"Strawberries","score":"fair","confidence":0.8,"verdict":"Slight bruising on side","details":"","tip":"","shelfLife":"--"}"#))
    XCTAssertEqual(check.level, .checkCloser)
    XCTAssertNil(check.shelfLife)

    let skip = LiveGradeResult(standalone: try decode(#"{"produce":"Cavendish Banana","score":"poor","confidence":0.91,"verdict":"Heavy brown spotting","details":"","tip":"","shelfLife":"--"}"#))
    XCTAssertEqual(skip.level, .skip)

    let none = LiveGradeResult(standalone: try decode(#"{"produce":"Unknown","score":"fair","confidence":0,"verdict":"Point at fruit","details":"","tip":"","shelfLife":"--"}"#))
    XCTAssertEqual(none.level, .pointAtFruit)
    XCTAssertNil(none.produceName)
  }
}
