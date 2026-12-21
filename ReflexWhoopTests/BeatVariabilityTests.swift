import XCTest
@testable import ReflexWhoop

final class BeatVariabilityTests: XCTestCase {
    /// One beat a second, alternating between two intervals.
    private func beats(_ count: Int, from start: Int64 = 0, _ first: Int = 1000, _ second: Int = 1040) -> [BeatVariability.Beat] {
        (0..<count).map { .init(recordedAt: start + Int64($0), milliseconds: $0.isMultiple(of: 2) ? first : second) }
    }

    func testAlternatingIntervalsGiveTheirDifference() throws {
        let result = BeatVariability.summarize(beats(1200))
        XCTAssertEqual(try XCTUnwrap(result.rmssdMilliseconds), 40, accuracy: 0.001)
        XCTAssertEqual(result.rejectedFraction, 0)
    }

    func testTooFewBeatsGiveNoFigureRatherThanAShakyOne() {
        XCTAssertNil(BeatVariability.summarize(beats(60)).rmssdMilliseconds)
        XCTAssertNil(BeatVariability.summarize([]).rmssdMilliseconds)
        XCTAssertNil(BeatVariability.summarize([]).rejectedFraction)
    }

    /// A missed beat reads as one interval of double length. It must not count as variability.
    func testAMissedBeatIsRejected() throws {
        var series = beats(1200)
        series[600] = .init(recordedAt: 600, milliseconds: 1990)
        let result = BeatVariability.summarize(series)
        XCTAssertEqual(try XCTUnwrap(result.rmssdMilliseconds), 40, accuracy: 0.001)
        XCTAssertGreaterThan(try XCTUnwrap(result.rejectedFraction), 0)
    }

    /// Beats on either side of a gap aren't neighbours, however similar they look.
    func testBeatsAcrossAGapAreNotCompared() throws {
        let result = BeatVariability.summarize(
            beats(900, 1000, 1000) + beats(900, from: 10_200, 1100, 1100)
        )
        XCTAssertEqual(try XCTUnwrap(result.rmssdMilliseconds), 0, accuracy: 0.001)
    }
}
