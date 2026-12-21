import XCTest
import GRDB
@testable import ReflexWhoop

final class BleNormalizerTests: XCTestCase {
    private var database: ReflexWhoop.Database!

    override func setUpWithError() throws {
        database = try TestSupport.makeDatabase()
    }

    /// Builds a real, CRC-valid `0x28` realtime-HR frame the same way the band
    /// does — through `Gen5Envelope.encode`, so these tests exercise the actual
    /// framing rather than a hand-rolled approximation of it.
    private func hrFrame(bpm: UInt8) -> Data {
        var inner = Data([0x28, 0x02, 0x00, 0xe2, 0x9e, 0x6a, 0xb8, 0x7e])
        inner.append(bpm)
        inner.append(Data(repeating: 0, count: 11))
        return Gen5Envelope.encode(field: 1, inner: inner)
    }

    private func insertSession(id: String, start: Int64, end: Int64?) throws {
        try database.dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO ble_sessions (id, started_at, ended_at, mode, sample_count, dropped_count, byte_count)
                VALUES (?, ?, ?, 'test', 0, 0, 0)
                """,
                arguments: [id, start, end]
            )
        }
    }

    private func appendFrame(_ payload: Data, at receivedAt: Int64, kind: String = "fd4b0005") throws {
        _ = try database.dbPool.write { db in
            try IngestInbox.append(
                db, source: .ble, kind: kind, payload: payload,
                receivedAt: Date(timeIntervalSince1970: TimeInterval(receivedAt))
            )
        }
    }

    /// The inbox holds hundreds of thousands of BLE rows and only a handful are ever
    /// undecoded. With no statistics, SQLite answers `source = ?` from
    /// `idx_inbox_source_kind`, which matches nearly every row, and `processPending`
    /// runs the window check once per session inside its write transaction. On the
    /// phone — 873k rows, 61 sessions — that pegged a core for ~50 s and iOS killed
    /// the app for CPU use. Both undecoded queries must seek the undecoded index.
    func testInboxQueriesSeekTheirIndexes() throws {
        let queries: [(sql: String, arguments: StatementArguments, index: String)] = [
            (BleNormalizer.undecodedInWindowSQL, ["ble", 0, Int64.max], "idx_inbox_pending"),
            (BleNormalizer.undecodedSQL, ["ble"], "idx_inbox_pending"),
            (BleNormalizer.pendingRangeSQL, ["ble"], "idx_inbox_pending"),
            (BleNormalizer.markWindowDecodedSQL, [0, 1, "ble", 0, Int64.max], "idx_inbox_pending"),
            (IngestInbox.undecodedSQL, ["api", 500], "idx_inbox_pending"),
            // A session's frames, read on every launch and session end: without an
            // index on time this is a scan of the whole inbox, growing every day.
            (BleNormalizer.windowFramesSQL, ["ble", 0, Int64.max], "idx_inbox_received"),
        ]
        try database.dbPool.read { db in
            for query in queries {
                let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: query.arguments)
                    .map { $0["detail"] as String }
                    .joined(separator: " / ")
                XCTAssertTrue(plan.contains(query.index), "expected \(query.index): \(plan)")
            }
        }
    }

    func testDecodesHeartRateFramesIntoSamplesAndMetrics() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        for (offset, bpm) in [(0, UInt8(60)), (1, 70), (2, 80)] {
            try appendFrame(hrFrame(bpm: bpm), at: 1000 + Int64(offset))
        }

        let stats = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(stats.sessionsProcessed, 1)
        XCTAssertEqual(stats.framesDecoded, 3)
        XCTAssertEqual(stats.samplesWritten, 3)

        try database.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT * FROM session_metrics WHERE session_id = 's1'")
            XCTAssertEqual(row?["hr_sample_count"] as Int?, 3)
            XCTAssertEqual(row?["hr_min"] as Int?, 60)
            XCTAssertEqual(row?["hr_max"] as Int?, 80)
            XCTAssertEqual(row?["hr_mean"] as Double?, 70.0)
            XCTAssertEqual(row?["signal_quality"] as Double?, 1.0)
        }
    }

    /// The HRV columns must stay NULL rather than being filled with a plausible
    /// substitute — there is no RR channel, so any number there would be
    /// fabricated (docs/ARCHITECTURE.md: "never fabricate a value").
    func testHrvColumnsStayNullWithoutAnRrChannel() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 65), at: 1000)

        try BleNormalizer.processPending(database.dbPool)

        try database.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT * FROM session_metrics WHERE session_id = 's1'")
            XCTAssertNil(row?["rmssd_milli"] as Double?)
            XCTAssertNil(row?["sdnn_milli"] as Double?)
            XCTAssertNil(row?["pnn50_pct"] as Double?)
            XCTAssertNil(row?["dfa_alpha1"] as Double?)
            XCTAssertNil(row?["respiratory_rate"] as Double?)
        }
    }

    func testWritesQueryableMinuteRollup() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 60), at: 1000)
        try appendFrame(hrFrame(bpm: 80), at: 1001)

        try BleNormalizer.processPending(database.dbPool)

        try database.dbPool.read { db in
            let row = try Row.fetchOne(
                db, sql: "SELECT * FROM ts_rollup_minute WHERE session_id = 's1' AND channel = 'hr'"
            )
            XCTAssertEqual(row?["sample_count"] as Int?, 2)
            XCTAssertEqual(row?["mean_val"] as Double?, 70.0)
        }
    }

    /// Frames whose packet type has no confirmed decoder are counted, not
    /// guessed at — that count is the firmware-drift canary.
    func testUnmappedFramesAreCountedNotDecoded() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 70), at: 1000)
        try appendFrame(Gen5Envelope.encode(field: 1, inner: Data([0x2F, 0x01, 0x00, 0x00])), at: 1001)

        let stats = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(stats.framesDecoded, 1)
        XCTAssertEqual(stats.framesUnmapped, 1)
        try database.dbPool.read { db in
            let quality = try Double.fetchOne(
                db, sql: "SELECT signal_quality FROM session_metrics WHERE session_id = 's1'"
            )
            XCTAssertEqual(quality, 0.5)
        }
    }

    func testProcessingIsIdempotent() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 70), at: 1000)

        try BleNormalizer.processPending(database.dbPool)
        let second = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(second.sessionsProcessed, 0, "nothing left undecoded, so nothing to redo")
        try database.dbPool.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT hr_sample_count FROM session_metrics WHERE session_id = 's1'")
            XCTAssertEqual(count, 1, "a second pass must not double-count")
        }
    }

    func testReplayRederivesFromInboxBytes() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 70), at: 1000)
        try BleNormalizer.processPending(database.dbPool)

        let stats = try BleNormalizer.replay(database.dbPool)

        XCTAssertEqual(stats.sessionsProcessed, 1)
        XCTAssertEqual(stats.samplesWritten, 1)
        try database.dbPool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT hr_sample_count FROM session_metrics WHERE session_id = 's1'"), 1)
        }
    }

    /// A session killed mid-recording never got an `ended_at`. Its frames still
    /// belong to it, bounded by whenever the next session started.
    func testUnclosedSessionOwnsFramesUpToTheNextSession() throws {
        try insertSession(id: "open", start: 1000, end: nil)
        try insertSession(id: "next", start: 2000, end: 2100)
        try appendFrame(hrFrame(bpm: 70), at: 1500)
        try appendFrame(hrFrame(bpm: 90), at: 2050)

        try BleNormalizer.processPending(database.dbPool)

        try database.dbPool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT hr_max FROM session_metrics WHERE session_id = 'open'"), 70)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT hr_max FROM session_metrics WHERE session_id = 'next'"), 90)
        }
    }

    /// CBOR device metadata is not envelope-framed; feeding it to the
    /// reassembler would corrupt the frame buffer around it.
    func testDeviceMetadataFramesDoNotCorruptReassembly() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(Data([0x62, 0x68, 0x69]), at: 1000, kind: Ble.unknown0007CharacteristicUUID.uuidString)
        try appendFrame(hrFrame(bpm: 70), at: 1001)

        let stats = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(stats.framesDecoded, 1)
        XCTAssertEqual(stats.framesCorrupt, 0)
    }

    func testFramesOutsideAnySessionAreMarkedDecodedNotLost() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 70), at: 5000)

        let stats = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(stats.orphanRows, 1)
        try database.dbPool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ingest_inbox WHERE decoded_at IS NULL"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ingest_inbox"), 1, "the bytes are kept")
        }
    }

    /// A recording can hold well over 100,000 frames. Reading them in index order lets
    /// SQLite hand them over one at a time; any other order makes it sort the whole
    /// session, payloads included, in memory first.
    func testSessionFramesStreamWithoutASort() throws {
        let plan = try database.dbPool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + BleNormalizer.windowFramesSQL, arguments: ["ble", 0, Int64.max])
                .map { $0["detail"] as String }.joined(separator: " / ")
        }
        XCTAssertFalse(plan.contains("TEMP B-TREE"), plan)
    }

    /// Each inbox row is marked once. Rewriting the marks of a whole session because one
    /// more frame arrived is what made every launch cost thousands of page writes.
    func testALaterPassDoesNotRewriteRowsAlreadyRead() throws {
        try insertSession(id: "s1", start: 1000, end: 1100)
        try appendFrame(hrFrame(bpm: 60), at: 1000)
        try BleNormalizer.processPending(database.dbPool)
        try database.dbPool.write { try $0.execute(sql: "UPDATE ingest_inbox SET decoded_at = 1") }
        try appendFrame(hrFrame(bpm: 80), at: 1001)

        try BleNormalizer.processPending(database.dbPool)

        try database.dbPool.read { db in
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT decoded_at FROM ingest_inbox ORDER BY seq LIMIT 1"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ingest_inbox WHERE decoded_at IS NULL"), 0)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT hr_mean FROM session_metrics"), 70, "still the whole session")
        }
    }

    private func appendBeats(_ count: Int, receivedAt: Int64, recordedFrom: Int64) throws {
        try database.dbPool.write { db in
            for i in 0..<count {
                let inner = TestSupport.sensorRecord(at: UInt32(recordedFrom) + UInt32(i), bpm: 60, intervals: [i.isMultiple(of: 2) ? 1000 : 1040])
                try IngestInbox.append(
                    db, source: .ble, kind: "fd4b0005", payload: Gen5Envelope.encode(field: 1, inner: inner),
                    receivedAt: Date(timeIntervalSince1970: TimeInterval(receivedAt))
                )
            }
        }
    }

    /// Sensor records arrive minutes late and in bursts, and the band can send one twice,
    /// so beats are placed by the time inside the record and each record counts once.
    func testBeatIntervalsGiveHrvFromTheRecordsOwnTimes() throws {
        try insertSession(id: "s1", start: 5000, end: 9000)
        try appendBeats(1200, receivedAt: 6000, recordedFrom: 4000)
        try appendBeats(1200, receivedAt: 6001, recordedFrom: 4000)

        let stats = try BleNormalizer.processPending(database.dbPool)

        XCTAssertEqual(stats.framesUnmapped, 0)
        try database.dbPool.read { db in
            XCTAssertEqual(try XCTUnwrap(Double.fetchOne(db, sql: "SELECT rmssd_milli FROM session_metrics")), 40, accuracy: 0.001)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT SUM(sample_count) FROM ts_chunk WHERE channel = 'rr'"), 1200)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ts_chunk WHERE channel = 'hr'"), 0, "live heart rate comes from its own packet")
        }
    }

    func testOnlySessionsReadByAnOlderDecoderAreUpgraded() throws {
        try insertSession(id: "old", start: 1000, end: 1100)
        try insertSession(id: "new", start: 2000, end: 2100)
        try appendFrame(hrFrame(bpm: 70), at: 1000)
        try appendFrame(hrFrame(bpm: 70), at: 2000)
        try BleNormalizer.processPending(database.dbPool)
        try database.dbPool.write { try $0.execute(sql: "UPDATE session_metrics SET algo_version = 1, hr_mean = NULL WHERE session_id = 'old'") }

        XCTAssertEqual(try BleNormalizer.upgradeOutdated(database.dbPool).sessionsProcessed, 1)
        XCTAssertEqual(try BleNormalizer.upgradeOutdated(database.dbPool).sessionsProcessed, 0)
        try database.dbPool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT hr_mean FROM session_metrics WHERE session_id = 'old'"), 70)
        }
    }
}
