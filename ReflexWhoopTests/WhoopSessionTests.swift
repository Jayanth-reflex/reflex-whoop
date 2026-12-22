import XCTest
@testable import ReflexWhoop

final class WhoopSessionTests: XCTestCase {
    /// The inbox already keeps every response. A cache would be a second copy of the same
    /// health data on disk, and could answer a sync with yesterday's page.
    func testResponsesAreNeverCached() {
        XCTAssertNil(URLSession.whoop.configuration.urlCache)
    }
}
