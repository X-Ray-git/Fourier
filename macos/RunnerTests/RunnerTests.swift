import XCTest

class RunnerTests: XCTestCase {
  func testHostKeepsUpdatesManualAndUsesTheReleaseFeed() throws {
    let info = try XCTUnwrap(Bundle.main.infoDictionary)
    XCTAssertEqual(info["SUEnableAutomaticChecks"] as? Bool, false)
    XCTAssertEqual(info["SUAllowsAutomaticUpdates"] as? Bool, false)
    XCTAssertEqual(info["SUFeedURL"] as? String,
                   "https://github.com/X-Ray-git/Fourier/releases/latest/download/appcast.xml")
  }
}
