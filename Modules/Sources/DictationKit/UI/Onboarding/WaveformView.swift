import SwiftUI

struct WaveformView: View {
    var levels: [Float]
    var live: Bool
    var barCount: Int = 7
    var maxHeight: CGFloat = 90
    /// Усиление уровня перед отрисовкой: RMS речи мал (~0.05–0.2), без gain
    /// столбики почти не видны. Клампится в [0,1] внутри.
    var gain: Float = 6

    private let idleColor = Color.secondary.opacity(0.35)
    private let liveColor = Color.primary

    var body: some View {
        let amplified = levels.map { Swift.min(1, $0 * gain) }
        let heights = Waveform.barHeights(levels: amplified, count: barCount, maxHeight: maxHeight)
        HStack(spacing: 5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule()
                    .fill(live ? liveColor : idleColor)
                    .frame(width: 6, height: max(3, h))
            }
        }
        .frame(height: maxHeight)
        .animation(.easeOut(duration: 0.12), value: heights)
    }
}
