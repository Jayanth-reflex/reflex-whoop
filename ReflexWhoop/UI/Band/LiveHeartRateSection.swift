import SwiftUI

/// The current heart rate as it arrives, and the last 20 minutes of it.
///
/// Two views because they change at different rates: the number every second or so, the
/// chart every few seconds. Read together, each new number would lay the chart out again.
struct LiveHeartRateSection: View {
    let recorder: SpikeRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            CurrentHeartRate(recorder: recorder)
            RecentHeartRate(recorder: recorder)
        }
        .padding(.vertical, 4)
    }
}

/// The number changes without animating: iOS draws rolling digits with a blur on the CPU,
/// which at a new reading a second kept up to 60% of a core busy.
private struct CurrentHeartRate: View {
    let recorder: SpikeRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "heart.fill")
                    .font(.title)
                    .foregroundStyle(Color.roseQuartz)
                    .accessibilityHidden(true)
                if let bpm = recorder.lastHeartRateBpm {
                    HeroValue(bpm.formatted(), unit: "bpm")
                } else {
                    HeroValue("—", unit: nil)
                        .accessibilityLabel("Waiting for heart rate")
                }
            }
            Text(recorder.lastHeartRateBpm == nil ? "Waiting for the first reading" : "Live from your band")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct RecentHeartRate: View {
    let recorder: SpikeRecorder

    var body: some View {
        if recorder.signal.recentHeartRate.readings.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                AdaptiveRow {
                    Text("Last 20 minutes")
                        .font(.footnote.weight(.semibold))
                } trailing: {
                    if let range = recorder.signal.recentHeartRate.bpmRange {
                        Text("\(range.lowerBound.formatted())–\(range.upperBound.formatted()) bpm")
                            .font(.footnote)
                            .monospacedDigit()
                    }
                }
                .foregroundStyle(.secondary)

                HeartRateChart(readings: recorder.signal.recentHeartRate.readings, maximumGap: 3 * HeartRateWindow.minimumSpacing)
                    .frame(height: 150)
            }
            .padding()
            .background(Color.surface, in: .rect(cornerRadius: 24))
        }
    }
}
