import XCTest
@testable import ReflexWhoop

final class SyncPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 60 * 60

    func testARecentSyncPullsTheRescoringWindow() {
        let start = SyncPolicy.incrementalStart(lastSyncedAt: now, now: now)
        XCTAssertEqual(start, now.addingTimeInterval(-7 * day))
    }

    /// The app lapsed for 85 days and the next sync pulled only the last seven, leaving
    /// 78 days that no later sync would ever have asked for.
    func testAfterALongBreakTheWindowReachesBackPastTheLastSync() {
        let lastSync = now.addingTimeInterval(-85 * day)
        let start = SyncPolicy.incrementalStart(lastSyncedAt: lastSync, now: now)
        XCTAssertEqual(start, lastSync.addingTimeInterval(-7 * day))
    }

    /// A clock set back must not shrink the window.
    func testALastSyncInTheFutureIsIgnored() {
        let start = SyncPolicy.incrementalStart(lastSyncedAt: now.addingTimeInterval(day), now: now)
        XCTAssertEqual(start, now.addingTimeInterval(-7 * day))
    }
}
