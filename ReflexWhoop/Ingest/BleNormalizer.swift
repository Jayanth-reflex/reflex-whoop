import Foundation
import GRDB

/// Drains `ingest_inbox` rows written by `SpikeRecorder` and turns them into
/// queryable time-series rows — the second half of the BLE pipeline, which
/// `docs/ADR-001-data-sovereignty.md` (S2) found had never been built: raw
/// frames landed in the inbox and nothing downstream ever read them, so not one
/// BLE datum was queryable by the app, the Trends screen, or the MCP server.
///
/// Mirrors `ApiNormalizer`'s contract: a separate pass after ingestion, so a
/// decoder bug is never data loss. The inbox keeps the bytes; `replay` re-derives
/// everything from them whenever a decoder improves.
///
/// **Only confirmed decodes emit rows.** Today that is realtime heart rate
/// (`0x28`, `RealtimeHRDecoder`) and beat intervals (`0x2F`, `SensorRecordDecoder`). Frames whose packet type has no confirmed
/// decoder are counted as `unmapped` and otherwise ignored — never guessed at,
/// per docs/PROTOCOL-GEN5.md's "only decode a field once captured frames confirm it."
/// Those counts are the point of `session_metrics.unmapped_frame_count`: they
/// are how firmware drift announces itself (S6).
enum BleNormalizer {
    /// Bump both when a decoder changes what bytes mean. `upgradeOutdated` then re-reads
    /// the sessions an older version produced, while the phone charges.
    static let decoderVersion = 2
    static let algoVersion = 2

    /// Channel names are the neutral contract: a source-agnostic label, not a
    /// WHOOP packet type. A future sensor emitting heart rate writes `"hr"` too.
    enum Channel {
        static let heartRate = "hr"
        /// Milliseconds between successive beats.
        static let beatInterval = "rr"
    }

    struct Stats: Equatable {
        var sessionsProcessed = 0
        var framesDecoded = 0
        var framesUnmapped = 0
        var framesCorrupt = 0
        var samplesWritten = 0
        var orphanRows = 0

        mutating func add(_ other: Stats) {
            sessionsProcessed += other.sessionsProcessed
            framesDecoded += other.framesDecoded
            framesUnmapped += other.framesUnmapped
            framesCorrupt += other.framesCorrupt
            samplesWritten += other.samplesWritten
            orphanRows += other.orphanRows
        }
    }

    /// Normalizes every session that has at least one undecoded inbox row.
    ///
    /// Works a whole session at a time rather than a fixed row batch, and
    /// re-reads that session's already-decoded rows too. That costs a little
    /// redundant work and buys exact idempotency: `ChunkStore` overwrites a
    /// bucket wholesale rather than merging into it, so a session split across
    /// two partial passes would otherwise lose the earlier pass's samples from
    /// any bucket both passes touched.
    ///
    /// Synchronous and slow for a long session, so never call it from the main actor.
    /// Each session is its own transaction, which lets a live recording write between them.
    @discardableResult
    static func processPending(_ dbPool: DatabasePool) throws -> Stats {
        var stats = Stats()
        let windows = try dbPool.read { db -> [SessionWindow] in
            guard let pending = try pendingRange(db) else { return [] }
            // With a long recording waiting, probing every past session would walk all
            // of its rows once per session. Only sessions that overlap it can match.
            return try sessionWindows(db)
                .filter { $0.start <= pending.upperBound && $0.end >= pending.lowerBound }
                .filter { try hasUndecodedRows(db, window: $0) }
        }
        for window in windows {
            stats.add(try dbPool.write { try normalize($0, window: window) })
        }

        // Frames that fall inside no session's window — received before the
        // first session row existed, or after one was closed. Marked decoded
        // so they don't re-scan forever; the bytes stay in the inbox.
        stats.orphanRows = try dbPool.write { db in
            try markOrphansDecoded(db, windows: sessionWindows(db))
        }
        return stats
    }

    /// Re-derives every BLE session from the inbox bytes. Deliberately explicit: it
    /// rewrites every chunk. Each session replaces its own rows in one transaction, so
    /// stopping part-way leaves the rest as they were instead of empty.
    @discardableResult
    static func replay(_ dbPool: DatabasePool) throws -> Stats {
        try normalizeAll(dbPool, windows: dbPool.read(sessionWindows))
    }

    /// Re-derives only the sessions an older decoder produced, which is how a new decoder
    /// reaches recordings already in the archive. Picks up where it left off if cancelled.
    @discardableResult
    static func upgradeOutdated(_ dbPool: DatabasePool) throws -> Stats {
        let windows = try dbPool.read { db in
            let outdated = try String.fetchSet(
                db, sql: "SELECT session_id FROM session_metrics WHERE algo_version < ?", arguments: [algoVersion]
            )
            return try sessionWindows(db).filter { outdated.contains($0.id) }
        }
        return try normalizeAll(dbPool, windows: windows)
    }

    private static func normalizeAll(_ dbPool: DatabasePool, windows: [SessionWindow]) throws -> Stats {
        var stats = Stats()
        for window in windows {
            try Task.checkCancellation()
            stats.add(try dbPool.write { try normalize($0, window: window) })
        }
        return stats
    }

    // MARK: - Session windows

    /// A session's frames are the inbox rows whose `received_at` falls in its
    /// window. Inbox rows carry no session id — `SpikeRecorder` writes them on
    /// the BLE callback path, where the cheapest possible write is the right
    /// call — so the association is reconstructed by time here. Sessions never
    /// overlap (one `BandConnection` at a time), which is what makes this sound.
    struct SessionWindow {
        let id: String
        let start: Int64
        /// Exclusive upper bound: the session's own `ended_at` when it was
        /// closed cleanly, otherwise the next session's start (a session that
        /// was never closed — app killed mid-session — owns everything up to
        /// the next one).
        let end: Int64
    }

    static func sessionWindows(_ db: GRDB.Database) throws -> [SessionWindow] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT id, started_at, ended_at FROM ble_sessions ORDER BY started_at ASC"
        )
        return rows.enumerated().map { index, row in
            let start: Int64 = row["started_at"]
            let explicitEnd: Int64? = row["ended_at"]
            let nextStart: Int64? = index + 1 < rows.count ? rows[index + 1]["started_at"] : nil
            let end = explicitEnd ?? nextStart ?? Int64.max
            return SessionWindow(id: row["id"], start: start, end: max(end, start))
        }
    }

    // The undecoded queries name their index. The inbox is hundreds of thousands of
    // BLE rows with a handful undecoded, and SQLite, holding no statistics, once
    // answered `source = ?` from a `(source, kind)` index instead — a walk of nearly the
    // whole table. `hasUndecodedRows` runs once per session inside `processPending`'s write
    // transaction, so on the phone that held the write lock and a full core for ~50 s
    // until iOS killed the app for CPU use.
    //
    // `INDEXED BY` rather than a planner hint because a silent fallback is the thing
    // to rule out: if the index is ever renamed or dropped, these statements fail to
    // prepare and the tests say so, instead of the app quietly walking the table again.

    static let undecodedInWindowSQL = """
        SELECT EXISTS (
            SELECT 1 FROM ingest_inbox INDEXED BY idx_inbox_pending
            WHERE source = ? AND decoded_at IS NULL AND received_at >= ? AND received_at <= ?
        )
        """

    static let pendingRangeSQL = """
        SELECT MIN(received_at) AS first, MAX(received_at) AS last FROM ingest_inbox INDEXED BY idx_inbox_pending
        WHERE source = ? AND decoded_at IS NULL
        """

    static let markWindowDecodedSQL = """
        UPDATE ingest_inbox INDEXED BY idx_inbox_pending SET decoded_at = ?, decoder_version = ?
        WHERE source = ? AND decoded_at IS NULL AND received_at >= ? AND received_at <= ?
        """

    static let undecodedSQL = """
        SELECT seq, received_at FROM ingest_inbox INDEXED BY idx_inbox_pending
        WHERE source = ? AND decoded_at IS NULL
        """

    private static func hasUndecodedRows(_ db: GRDB.Database, window: SessionWindow) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: undecodedInWindowSQL,
            arguments: [IngestInbox.Source.ble.rawValue, window.start, window.end]
        ) ?? false
    }

    /// When the undecoded frames arrived, or `nil` when there are none.
    private static func pendingRange(_ db: GRDB.Database) throws -> ClosedRange<Int64>? {
        let row = try Row.fetchOne(db, sql: pendingRangeSQL, arguments: [IngestInbox.Source.ble.rawValue])
        guard let first = row?["first"] as Int64?, let last = row?["last"] as Int64? else { return nil }
        return first...last
    }

    private static func markOrphansDecoded(_ db: GRDB.Database, windows: [SessionWindow]) throws -> Int {
        let rows = try Row.fetchAll(
            db,
            sql: undecodedSQL,
            arguments: [IngestInbox.Source.ble.rawValue]
        )
        var count = 0
        for row in rows {
            let receivedAt: Int64 = row["received_at"]
            let belongsToSession = windows.contains { receivedAt >= $0.start && receivedAt <= $0.end }
            guard !belongsToSession else { continue }
            try IngestInbox.markDecoded(db, seq: row["seq"], decoderVersion: decoderVersion)
            count += 1
        }
        return count
    }

    // MARK: - Per-session normalization

    /// Named for the same reason as the undecoded queries: without its index this is a
    /// scan of the entire inbox, run inside the write transaction on every launch and
    /// session end. The order is the index's own, so SQLite streams the rows; `ORDER BY
    /// seq` alone made it sort the whole session, payloads included, in memory.
    static let windowFramesSQL = """
        SELECT seq, kind, received_at, payload, codec FROM ingest_inbox INDEXED BY idx_inbox_received
        WHERE source = ? AND received_at >= ? AND received_at <= ?
        ORDER BY received_at ASC, seq ASC
        """

    /// Streams the session's frames, so memory follows the readings found, not the bytes
    /// read: a long recording's rows took about 70 MB held together.
    private static func normalize(_ db: GRDB.Database, window: SessionWindow) throws -> Stats {
        var stats = Stats()
        let rows = try Row.fetchCursor(
            db,
            sql: windowFramesSQL,
            arguments: [IngestInbox.Source.ble.rawValue, window.start, window.end]
        )
        let metadataKind = Ble.unknown0007CharacteristicUUID.uuidString
        let reassembler = FrameReassembler()
        var heartRate: [Sample] = []
        var beatIntervals: [Int64: [Int]] = [:]
        var rowCount = 0

        while let row = try rows.next() {
            rowCount += 1
            let kind: String = row["kind"]
            // fd4b0007 carries CBOR device metadata, not envelope-framed sensor
            // data (docs/PROTOCOL-GEN5.md). Feeding it to the reassembler would
            // corrupt the buffer with bytes that were never a frame.
            guard kind != metadataKind else { continue }

            let receivedAt: Int64 = row["received_at"]
            for frame in reassembler.feed(IngestInbox.payload(for: row)) {
                guard frame.headerCrcValid, frame.trailerCrcValid else {
                    stats.framesCorrupt += 1
                    continue
                }
                if let bpm = RealtimeHRDecoder.heartRateBpm(inner: frame.inner) {
                    heartRate.append(Sample(timestamp: receivedAt, value: Int64(bpm)))
                    stats.framesDecoded += 1
                } else if let record = SensorRecordDecoder.decode(inner: frame.inner) {
                    // Keyed by the record's own second, so one sent twice counts once.
                    if !record.beatIntervals.isEmpty { beatIntervals[record.recordedAt] = record.beatIntervals }
                    stats.framesDecoded += 1
                } else {
                    stats.framesUnmapped += 1
                }
            }
        }
        guard rowCount > 0 else { return stats }
        stats.sessionsProcessed = 1

        let beats = beatIntervals.sorted { $0.key < $1.key }.flatMap { second, intervals in
            intervals.map { BeatVariability.Beat(recordedAt: second, milliseconds: $0) }
        }

        // Full rewrite rather than merge: this pass re-read the session's entire
        // history, so what it computed is the complete truth for that session.
        try db.execute(sql: "DELETE FROM ts_chunk WHERE session_id = ?", arguments: [window.id])
        try db.execute(sql: "DELETE FROM ts_rollup_minute WHERE session_id = ?", arguments: [window.id])

        if !heartRate.isEmpty {
            try ChunkStore.write(
                db,
                channel: Channel.heartRate,
                sessionID: window.id,
                samples: heartRate.sorted { $0.timestamp < $1.timestamp },
                nominalHz: 1.0
            )
            stats.samplesWritten += heartRate.count
        }

        if !beats.isEmpty {
            try ChunkStore.write(
                db,
                channel: Channel.beatInterval,
                sessionID: window.id,
                samples: beats.map { Sample(timestamp: $0.recordedAt, value: Int64($0.milliseconds)) },
                nominalHz: nil
            )
            stats.samplesWritten += beats.count
        }

        try writeSessionMetrics(
            db, sessionID: window.id, heartRate: heartRate, variability: BeatVariability.summarize(beats), stats: stats
        )

        try db.execute(
            sql: markWindowDecodedSQL,
            arguments: [
                Int64(Date().timeIntervalSince1970), decoderVersion,
                IngestInbox.Source.ble.rawValue, window.start, window.end,
            ]
        )
        return stats
    }

    /// Writes what this session can actually report. `rmssd_milli` is NULL when the
    /// session has too few clean beat intervals, and `sdnn_milli`, `pnn50_pct`,
    /// `dfa_alpha1` and `respiratory_rate` always are: nothing has been checked against
    /// a reference that would support them. docs/ARCHITECTURE.md: "absent input yields
    /// unavailable, not zero."
    private static func writeSessionMetrics(
        _ db: GRDB.Database,
        sessionID: String,
        heartRate: [Sample],
        variability: BeatVariability.Summary,
        stats: Stats
    ) throws {
        let values = heartRate.map(\.value)
        let mean = values.isEmpty ? nil : Double(values.reduce(0, +)) / Double(values.count)
        let totalFrames = stats.framesDecoded + stats.framesUnmapped + stats.framesCorrupt
        // Share of CRC-valid frames we could actually turn into a sample. This
        // is the drift canary: a firmware change that moves or renames the
        // realtime record makes this collapse toward zero while frames keep
        // arriving.
        let signalQuality = totalFrames == 0 ? nil : Double(stats.framesDecoded) / Double(totalFrames)

        try db.execute(
            sql: """
            INSERT INTO session_metrics
                (session_id, rmssd_milli, sdnn_milli, pnn50_pct, dfa_alpha1,
                 rr_artifact_rejection_pct, respiratory_rate, signal_quality,
                 hr_mean, hr_min, hr_max, hr_sample_count,
                 decoded_frame_count, unmapped_frame_count, corrupt_frame_count,
                 algo_version, computed_at)
            VALUES (?, ?, NULL, NULL, NULL, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(session_id) DO UPDATE SET
                rmssd_milli = excluded.rmssd_milli,
                rr_artifact_rejection_pct = excluded.rr_artifact_rejection_pct,
                signal_quality = excluded.signal_quality,
                hr_mean = excluded.hr_mean,
                hr_min = excluded.hr_min,
                hr_max = excluded.hr_max,
                hr_sample_count = excluded.hr_sample_count,
                decoded_frame_count = excluded.decoded_frame_count,
                unmapped_frame_count = excluded.unmapped_frame_count,
                corrupt_frame_count = excluded.corrupt_frame_count,
                algo_version = excluded.algo_version,
                computed_at = excluded.computed_at
            """,
            arguments: [
                sessionID, variability.rmssdMilliseconds, variability.rejectedFraction.map { $0 * 100 }, signalQuality,
                mean, values.min(), values.max(), values.count,
                stats.framesDecoded, stats.framesUnmapped, stats.framesCorrupt,
                algoVersion, Int64(Date().timeIntervalSince1970),
            ]
        )
    }
}
