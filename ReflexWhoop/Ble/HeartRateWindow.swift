import Foundation

/// The last few minutes of live heart rate, for the Band tab's chart. Display
/// state only: every reading already reaches the database through the inbox.
///
/// Holds one reading every few seconds, not every one. Each change redraws the whole
/// chart, and at the band's rate that meant laying out thousands of marks a second.
struct HeartRateWindow: Equatable {
    static let minimumSpacing: TimeInterval = 5

    let span: TimeInterval
    private(set) var readings: [HeartRateReading] = []

    init(span: TimeInterval) {
        self.span = span
    }

    /// Keeps the reading if it is far enough from the last one kept.
    mutating func append(bpm: Int, at time: Date) {
        if let last = readings.last, time.timeIntervalSince(last.time) < Self.minimumSpacing { return }
        readings.append(HeartRateReading(time: time, bpm: Double(bpm)))
        let cutoff = time.addingTimeInterval(-span)
        if let firstKept = readings.firstIndex(where: { $0.time >= cutoff }), firstKept > 0 {
            readings.removeFirst(firstKept)
        }
    }

    var bpmRange: ClosedRange<Double>? {
        guard let lowest = readings.map(\.bpm).min(), let highest = readings.map(\.bpm).max() else { return nil }
        return lowest...highest
    }
}
