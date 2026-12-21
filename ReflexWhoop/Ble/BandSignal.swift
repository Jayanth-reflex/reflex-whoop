import Foundation

/// What the band has sent this session. `SpikeRecorder` keeps one up to date for every
/// frame and copies it to the screen far less often.
struct BandSignal {
    var frameCount = 0
    var byteCount = 0
    var reassembledFrameCount = 0
    var validCrcFrameCount = 0
    /// Heart-rate records decoded.
    var heartRateReadingCount = 0
    /// Sensor records decoded — see `SensorRecordDecoder`.
    var sensorRecordCount = 0
    /// The last 20 minutes of decoded heart rate, for the live chart.
    var recentHeartRate = HeartRateWindow(span: 20 * 60)
    /// Frame count per inner packet_type, across every CRC-valid frame — the "is this
    /// channel producing anything at all" diagnostic for the types with no decoder yet.
    var packetTypeCounts = PacketTypeCounts()
}
