import Foundation
import AVFoundation
import Observation
import WorkspaceKit

extension Speaker {
    nonisolated var track: WorkspaceTrack { self == .me ? .microphone : .participants }
}

/// Синхронное воспроизведение двух дорожек встречи (mic + system) как одной записи.
/// Обе стартуют в t=0, поэтому играют/сикаются вместе по общему таймлайну.
@MainActor
@Observable final class MeetingPlayer: WorkspacePlayback {
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    let duration: TimeInterval

    private let players: [AVAudioPlayer]
    private let tracks: [WorkspaceTrack: AVAudioPlayer]
    @ObservationIgnored private var ticker: Timer?

    var hasAudio: Bool { !players.isEmpty }

    init(folder: URL) {
        var loaded: [WorkspaceTrack: AVAudioPlayer] = [:]
        for channel in WorkspaceTrack.allCases {
            for ext in ["wav", "caf"] {
                let url = folder.appendingPathComponent("\(channel.rawValue).\(ext)")
                guard RecordingFolder.isRegular(url),
                      let p = try? AVAudioPlayer(contentsOf: url),
                      p.duration.isFinite, p.duration > 0 else { continue }
                // Prefer WAV on a tie, but don't mask a longer, valid CAF
                // after an interrupted restore or a truncated manual copy.
                if p.duration > (loaded[channel]?.duration ?? 0) { loaded[channel] = p }
            }
        }
        tracks = loaded
        players = WorkspaceTrack.allCases.compactMap { loaded[$0] }
        duration = loaded.values.map(\.duration).max() ?? 0
    }

    func hasAudio(on track: WorkspaceTrack, at time: TimeInterval) -> Bool {
        guard let audio = tracks[track] else { return false }
        return time >= 0 && time < audio.duration
    }

    deinit { ticker?.invalidate() }

    func toggle() {
        guard hasAudio else { return }
        if isPlaying { pause() } else { play() }
    }

    private func play() {
        if currentTime >= duration { currentTime = 0 }
        // Both tracks share a clock. A shorter track which has already
        // finished must remain silent, never start over at the later cue.
        let active = players.filter { currentTime < $0.duration }
        guard let first = active.first else { return }
        for track in active {
            track.currentTime = currentTime
            track.prepareToPlay()
        }
        let at = first.deviceCurrentTime + 0.035
        guard active.allSatisfy({ $0.play(atTime: at) }) else {
            for track in players { track.stop() }
            isPlaying = false
            return
        }
        isPlaying = true
        startTicker()
    }

    private func pause() {
        for track in players { track.pause() }
        isPlaying = false
        ticker?.invalidate()
        ticker = nil
        syncCurrentTime()
    }

    func stop() {
        for track in players {
            track.stop()
            track.currentTime = 0
        }
        isPlaying = false
        ticker?.invalidate()
        ticker = nil
        currentTime = 0
    }

    /// A seek while playing can cross either end of a shorter track.
    /// Reschedule both, so jumping back brings the missing speaker back.
    func seek(to t: TimeInterval) {
        guard t.isFinite else { return }
        let clamped = min(max(0, t), duration)
        let resume = isPlaying
        if resume { pause() }
        currentTime = clamped
        for track in players {
            track.currentTime = clamped < track.duration ? clamped : 0
        }
        if resume, clamped < duration { play() }
    }

    private func startTicker() {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onTick() }
        }
    }

    private func onTick() {
        guard isPlaying else { return }
        syncCurrentTime()
        if !players.contains(where: \.isPlaying) {   // доиграли до конца
            isPlaying = false
            currentTime = duration
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func syncCurrentTime() {
        currentTime = players.map(\.currentTime).max() ?? 0
    }
}
