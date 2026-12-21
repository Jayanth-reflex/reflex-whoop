import Foundation

/// One second of the band's own record: when it was taken, the heart rate, and the time
/// between the beats that landed in it.
struct SensorRecord: Equatable {
    /// Unix seconds by the band's clock. Records reach the phone minutes late and in
    /// bursts, so this, not the arrival time, says when the beats happened.
    let recordedAt: Int64
    let heartRateBpm: UInt8
    /// Milliseconds. Often empty: the band leaves intervals out when it can't time beats.
    let beatIntervals: [Int]
}
