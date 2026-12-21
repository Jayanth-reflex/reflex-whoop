import Foundation

/// Heart-rate variability from the time between beats.
///
/// RMSSD, the root mean square of successive differences, is taken over five-minute
/// windows and averaged, following the 1996 Task Force's short-term recording length.
/// Before that, intervals no heart produces are dropped, and so is any that differs from
/// the one before it by more than a fifth: a missed or doubled beat, which would
/// otherwise dominate the result.
enum BeatVariability {
    struct Beat {
        /// Unix seconds.
        let recordedAt: Int64
        let milliseconds: Int
    }

    struct Summary: Equatable {
        /// `nil` when too few clean beats support a figure.
        let rmssdMilliseconds: Double?
        /// Share of intervals dropped as implausible. `nil` with no beats at all.
        let rejectedFraction: Double?
    }

    private static let plausibleMilliseconds = 300...2000
    private static let maximumRelativeChange = 0.2
    /// Beats further apart than this aren't neighbours: something between them was missed.
    private static let maximumGapSeconds: Int64 = 2
    private static let windowSeconds: Int64 = 300
    private static let minimumDifferencesPerWindow = 30
    private static let minimumWindows = 3

    /// `beats` must be in the order they happened.
    static func summarize(_ beats: [Beat]) -> Summary {
        guard let first = beats.first else { return Summary(rmssdMilliseconds: nil, rejectedFraction: nil) }

        var windows: [Int64: (sumOfSquares: Double, count: Int)] = [:]
        var previous: Beat?
        var rejected = 0
        for beat in beats {
            guard plausibleMilliseconds.contains(beat.milliseconds) else {
                rejected += 1
                previous = nil
                continue
            }
            if let previous, beat.recordedAt - previous.recordedAt <= maximumGapSeconds {
                let difference = Double(beat.milliseconds - previous.milliseconds)
                if abs(difference) < maximumRelativeChange * Double(previous.milliseconds) {
                    let window = (beat.recordedAt - first.recordedAt) / windowSeconds
                    windows[window, default: (0, 0)].sumOfSquares += difference * difference
                    windows[window, default: (0, 0)].count += 1
                } else {
                    rejected += 1
                }
            }
            previous = beat
        }

        let figures = windows.values
            .filter { $0.count >= minimumDifferencesPerWindow }
            .map { ($0.sumOfSquares / Double($0.count)).squareRoot() }
        return Summary(
            rmssdMilliseconds: figures.count >= minimumWindows ? figures.reduce(0, +) / Double(figures.count) : nil,
            rejectedFraction: Double(rejected) / Double(beats.count)
        )
    }
}
