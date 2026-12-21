import Foundation

/// Decodes the confirmed fields of the `0x2F` version 18 sensor record. The evidence for
/// each offset is in docs/PROTOCOL-GEN5.md; the rest of the 112 bytes stays unread until
/// captured frames confirm it.
///
/// The app never asks for these records and never acknowledges them. They arrive because
/// the band sends them to every subscriber while it syncs with the official app.
enum SensorRecordDecoder {
    private static let layoutVersion: UInt8 = 18
    private static let intervalsOffset = 16
    private static let maximumIntervalCount = 4

    /// Returns `nil` for any other packet or layout version, so a firmware change reads
    /// as unmapped frames instead of plausible numbers from the wrong bytes.
    static func decode(inner: Data) -> SensorRecord? {
        let start = inner.startIndex
        guard inner.count >= intervalsOffset, inner[start] == 0x2F, inner[start + 1] == layoutVersion else { return nil }

        let count = Int(inner[start + 15])
        guard count <= maximumIntervalCount, inner.count >= intervalsOffset + count * 2 else { return nil }

        return SensorRecord(
            recordedAt: (0..<4).reduce(Int64(0)) { $0 | Int64(inner[start + 7 + $1]) << (8 * $1) },
            heartRateBpm: inner[start + 14],
            beatIntervals: (0..<count).map { index in
                let offset = start + intervalsOffset + index * 2
                return Int(inner[offset]) | Int(inner[offset + 1]) << 8
            }
        )
    }
}
