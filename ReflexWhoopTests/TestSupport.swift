import Foundation
import GRDB
@testable import ReflexWhoop

enum TestSupport {
    /// A fresh on-disk database at a unique temp path, migrated and ready to use.
    /// On-disk (not `:memory:`) because `DatabasePool` — which the real app and
    /// `Database` use — requires a file for its multi-connection WAL setup.
    static func makeDatabase() throws -> ReflexWhoop.Database {
        let path = NSTemporaryDirectory() + "reflexwhoop-test-\(UUID().uuidString).sqlite"
        return try ReflexWhoop.Database(path: path)
    }

    static func loadFixture(_ name: String) throws -> Data {
        guard let url = Bundle(for: FixtureBundleAnchor.self).url(forResource: name, withExtension: "json") else {
            throw FixtureError.notFound(name)
        }
        return try Data(contentsOf: url)
    }

    /// A synthetic `0x2F` version 18 sensor record, laid out as docs/PROTOCOL-GEN5.md describes.
    static func sensorRecord(at time: UInt32, bpm: UInt8, intervals: [UInt16]) -> Data {
        var inner = Data(count: 112)
        inner[0] = 0x2F
        inner[1] = 18
        inner[2] = 0x80
        withUnsafeBytes(of: time.littleEndian) { inner.replaceSubrange(7..<11, with: $0) }
        inner[14] = bpm
        inner[15] = UInt8(intervals.count)
        for (index, interval) in intervals.enumerated() {
            withUnsafeBytes(of: interval.littleEndian) { inner.replaceSubrange((16 + index * 2)..<(18 + index * 2), with: $0) }
        }
        return inner
    }

    enum FixtureError: Error {
        case notFound(String)
    }
}

/// Anchor class purely so `Bundle(for:)` resolves to the test target's bundle
/// (where the Fixtures/*.json resources are copied).
private final class FixtureBundleAnchor {}
