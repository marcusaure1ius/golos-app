import SwiftUI

public enum WorkspaceTrack: String, Sendable, CaseIterable {
  case microphone = "mic"
  case participants = "system"
}

/// The host retains audio files and both decoder tracks. The chat can only
/// control the session the host opened for an authorized recording.
@MainActor public protocol WorkspacePlayback: AnyObject, Observable {
  var duration: TimeInterval { get }
  var currentTime: TimeInterval { get }
  var isPlaying: Bool { get }
  func hasAudio(on track: WorkspaceTrack, at time: TimeInterval) -> Bool
  func toggle()
  func seek(to time: TimeInterval)
  func stop()
}

extension WorkspaceLine {
  @MainActor func canPlay(on player: (any WorkspacePlayback)?) -> Bool {
    guard let player, let offset, let track else { return false }
    return player.hasAudio(on: track, at: offset)
  }

  var offset: TimeInterval? {
    guard let prefix = key?.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first,
          let value = Double(prefix), value.isFinite, value >= 0 else { return nil }
    return value
  }
}

extension Model {
  /// Check against the current transcript before playing an old citation.
  /// Displayed timecodes are rounded down. Never seek by the visible label.
  func playback(for line: WorkspaceLine, in recording: String, reusing previous: (any WorkspacePlayback)?)
    -> (any WorkspacePlayback)? {
    guard let time = line.offset,
          recordings.contains(where: { $0.id == recording && $0.hasAudio }),
          recordingSource.transcript(uid, recording).contains(where: {
            $0.key == line.key && $0.text == line.text && $0.speaker == line.speaker && $0.track == line.track
          }) else {
      previous?.stop()
      warning = "Реплика изменилась или запись больше недоступна. Открой встречу заново."
      return nil
    }
    guard let player = previous ?? recordingSource.player(uid, recording), line.canPlay(on: player) else {
      previous?.stop()
      warning = "Эту часть записи не удалось открыть. Проверь аудиодорожки встречи."
      return nil
    }
    player.seek(to: time)
    if !player.isPlaying { player.toggle() }
    if !player.isPlaying { warning = "Не удалось начать воспроизведение. Проверь устройство вывода звука." }
    return player
  }
}

/// A cue is a real button. Text selection in the transcript never starts sound.
public struct WorkspaceCue: View {
  let time: String
  let action: () -> Void
  @Environment(Layers.self) private var layers: Layers?

  public init(_ time: String, action: @escaping () -> Void) {
    self.time = time
    self.action = action
  }

  public var body: some View {
    let label = "Слушать с \(time)"
    let cue = Button(action: action) {
      HStack(spacing: 5) {
        Glyph("play", 13)
        Text(time).monospacedDigit()
      }
      .font(.system(size: 13, weight: .medium)).foregroundStyle(UI.blue)
      .padding(.horizontal, 7).frame(height: 26)
      .contentShape(Rectangle()).hover(false, 7)
    }.buttonStyle(Press()).accessibilityLabel(label)
    if layers != nil { cue.tip(label) } else { cue.help(label) }
  }
}

/// Shared by the recording page and the citation tray. Scrubbing previews
/// a time continuously but sends a single seek to the two synchronized tracks.
public struct WorkspacePlayerBar: View {
  private let player: any WorkspacePlayback
  private let close: (() -> Void)?
  @GestureState private var drag: Double?
  @State private var hovering = false
  @Environment(Layers.self) private var layers: Layers?

  public init(player: any WorkspacePlayback, close: (() -> Void)? = nil) {
    self.player = player
    self.close = close
  }

  static func time(_ time: TimeInterval) -> String {
    guard time.isFinite, time >= 0, time < 31_536_000 else { return "–:––" }
    let whole = Int(time)
    if whole >= 3600 {
      return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }
    return String(format: "%02d:%02d", whole / 60, whole % 60)
  }

  var fraction: Double {
    guard player.duration > 0 else { return 0 }
    return drag ?? min(1, max(0, player.currentTime / player.duration))
  }

  public var body: some View {
    HStack(spacing: 10) {
      control(player.isPlaying ? "pause" : "play",
              player.isPlaying ? "Пауза" : "Воспроизвести запись", player.toggle)
      Text(Self.time(drag.map { $0 * player.duration } ?? player.currentTime))
      GeometryReader { geo in
        let width = max(1, geo.size.width)
        let progress = width * fraction
        ZStack(alignment: .leading) {
          Capsule().fill(UI.muted.opacity(0.24)).frame(height: 4)
          Capsule().fill(Color.primary).frame(width: progress, height: 4)
          Circle().fill(Color.primary).frame(width: 10, height: 10)
            .scaleEffect(hovering || drag != nil ? 1.2 : 0.85)
            .offset(x: progress - 5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle()).liveHover { hovering = $0 }
        .gesture(DragGesture(minimumDistance: 0).updating($drag) { change, state, _ in
          state = min(1, max(0, change.location.x / width))
        }.onEnded { change in
          player.seek(to: min(1, max(0, change.location.x / width)) * player.duration)
        })
      }
      .frame(minWidth: 50, minHeight: 28, maxHeight: 28).padding(.horizontal, 4)
      .focusable()
      .onKeyPress(.leftArrow) { player.seek(to: player.currentTime - 5); return .handled }
      .onKeyPress(.rightArrow) { player.seek(to: player.currentTime + 5); return .handled }
      .accessibilityElement()
      .accessibilityLabel("Позиция в записи")
      .accessibilityValue(Self.time(player.currentTime) + " из " + Self.time(player.duration))
      .accessibilityAdjustableAction { direction in
        player.seek(to: player.currentTime + (direction == .increment ? 5 : -5))
      }
      Text(Self.time(player.duration)).foregroundStyle(UI.muted)
      if let close { control("xmark", "Закрыть плеер", close) }
    }
    .font(.system(size: 12.5, weight: .medium)).monospacedDigit().lineLimit(1)
    .padding(.horizontal, 8).padding(.vertical, 6)
    .background(UI.faint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }

  @ViewBuilder private func control(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
    let item = Button(action: action) {
      Glyph(icon, icon == "xmark" ? 12 : 17).frame(width: 28, height: 28).contentShape(Rectangle())
        .hover(false, 14)
    }
    .accessibilityLabel(label).buttonStyle(Press())
    if layers != nil { item.tip(label) } else { item.help(label) }
  }
}
