import XCTest
@testable import ReflexWhoop

final class SensorRecordDecoderTests: XCTestCase {
    func testReadsItsOwnTimeHeartRateAndIntervals() {
        let record = SensorRecordDecoder.decode(inner: TestSupport.sensorRecord(at: 1_700_000_000, bpm: 61, intervals: [940, 1026]))

        XCTAssertEqual(record?.recordedAt, 1_700_000_000)
        XCTAssertEqual(record?.heartRateBpm, 61)
        XCTAssertEqual(record?.beatIntervals, [940, 1026])
    }

    func testARecordWithoutIntervalsIsStillARecord() {
        let record = SensorRecordDecoder.decode(inner: TestSupport.sensorRecord(at: 1_700_000_000, bpm: 97, intervals: []))
        XCTAssertEqual(record?.beatIntervals, [])
    }

    /// The layout is confirmed for version 18 only. A firmware update that changes it must
    /// read as "unmapped", not as plausible numbers from the wrong bytes.
    func testAnotherRecordVersionIsNotGuessedAt() {
        var inner = TestSupport.sensorRecord(at: 1_700_000_000, bpm: 61, intervals: [940])
        inner[1] = 19
        XCTAssertNil(SensorRecordDecoder.decode(inner: inner))
    }

    func testRejectsOtherPacketsShortRecordsAndImpossibleCounts() {
        var other = TestSupport.sensorRecord(at: 1, bpm: 61, intervals: [])
        other[0] = 0x28
        XCTAssertNil(SensorRecordDecoder.decode(inner: other))

        XCTAssertNil(SensorRecordDecoder.decode(inner: Data([0x2F, 18, 0x80, 0])))

        var tooMany = TestSupport.sensorRecord(at: 1, bpm: 61, intervals: [])
        tooMany[15] = 9
        XCTAssertNil(SensorRecordDecoder.decode(inner: tooMany))
    }

    /// `FrameReassembler` hands over slices, whose indices don't start at zero.
    func testReadsASliceFromItsOwnStart() {
        let padded = Data([0xFF, 0xFF]) + TestSupport.sensorRecord(at: 1_700_000_000, bpm: 61, intervals: [940])
        XCTAssertEqual(SensorRecordDecoder.decode(inner: padded.dropFirst(2))?.beatIntervals, [940])
    }
}
