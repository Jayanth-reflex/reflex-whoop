import CoreBluetooth
import Observation
import XCTest
@testable import ReflexWhoop

/// Left on the Band tab, the app spent 4% of a core in the background, all day, laying out
/// a screen nobody could see: every frame changed a number that screen was reading.
@MainActor
final class SpikeRecorderDisplayTests: XCTestCase {
    private var recorder: SpikeRecorder!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        recorder = SpikeRecorder(dbPool: try TestSupport.makeDatabase().dbPool)
    }

    private func receive(bpm: UInt8, after seconds: TimeInterval) {
        let inner = Data([0x28, 0x02, 0, 0, 0, 0, 0, 0, bpm]) + Data(count: 10)
        recorder.connection.onRawFrame?(
            Ble.notifyCharacteristicUUIDs[0],
            Gen5Envelope.encode(field: 1, inner: inner),
            start.addingTimeInterval(seconds)
        )
    }

    /// Whether `change` touches anything the Band screens read.
    private func redraws(_ change: () -> Void) -> Bool {
        final class Flag: @unchecked Sendable { var isSet = false }
        let flag = Flag()
        withObservationTracking {
            _ = recorder.lastHeartRateBpm
            _ = recorder.signal
        } onChange: {
            flag.isSet = true
        }
        change()
        return flag.isSet
    }

    func testNothingRedrawsWhileTheAppIsOffScreen() {
        recorder.isOnScreen = false
        XCTAssertFalse(redraws {
            for second in 0..<60 { receive(bpm: UInt8(60 + second % 20), after: Double(second)) }
        })
    }

    func testComingBackOnScreenShowsWhatArrivedMeanwhile() {
        recorder.isOnScreen = false
        for second in 0..<60 { receive(bpm: 70, after: Double(second)) }
        receive(bpm: 71, after: 60)

        recorder.isOnScreen = true

        XCTAssertEqual(recorder.lastHeartRateBpm, 71)
        XCTAssertEqual(recorder.signal.heartRateReadingCount, 61)
        XCTAssertEqual(recorder.signal.recentHeartRate.readings.count, 13)
    }

    func testOnScreenTheHeartRateIsImmediateAndTheCountsFollowEveryFewSeconds() {
        recorder.isOnScreen = true
        receive(bpm: 70, after: 0)
        XCTAssertEqual(recorder.signal.heartRateReadingCount, 1)

        receive(bpm: 72, after: 1)
        XCTAssertEqual(recorder.lastHeartRateBpm, 72)
        XCTAssertEqual(recorder.signal.heartRateReadingCount, 1)

        XCTAssertFalse(redraws { receive(bpm: 72, after: 2) })

        receive(bpm: 72, after: 5)
        XCTAssertEqual(recorder.signal.heartRateReadingCount, 4)
    }
}
