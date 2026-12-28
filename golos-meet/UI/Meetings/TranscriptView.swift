import SwiftUI
import WorkspaceKit

/// Рендер транскрипта: сегменты «я/участники» с таймкодом, цветовое различение спикеров.
struct TranscriptView: View {
    @Environment(\.palette) var p
    let transcript: Transcript
    var player: MeetingPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(transcript.segments.enumerated()), id: \.offset) { _, seg in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        let time = TranscriptMerger.timecode(seg.start)
                        if let player, player.hasAudio(on: seg.speaker.track, at: seg.start) {
                            WorkspaceCue(time) {
                                player.seek(to: seg.start)
                                if !player.isPlaying { player.toggle() }
                            }.padding(.leading, -7)
                        } else {
                            Text(time).monospacedDigit().foregroundStyle(p.muted)
                        }
                        Text(seg.speaker.displayName).foregroundStyle(speakerColor(seg.speaker))
                        if let player, !player.hasAudio(on: seg.speaker.track, at: seg.start) {
                            Text("· Без аудио").foregroundStyle(p.muted)
                        }
                    }
                    .font(.system(size: 13, weight: .medium))
                    Text(seg.text)
                        .font(.system(size: 14))
                        .foregroundStyle(p.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func speakerColor(_ s: Speaker) -> Color {
        switch s {
        case .me:           return p.accent
        case .participants: return p.muted
        }
    }
}
