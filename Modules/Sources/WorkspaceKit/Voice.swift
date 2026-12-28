import SwiftUI
import DictationKit

@MainActor @Observable final class Voice {
  var levels = [Float](repeating: 0, count: 34)
  var active = false
  private(set) var finishing = false
  var hint = ""
  var settingsPage: PreferencePage {
    switch DictationFeature.recoveryPage(for: hint) {
    case .dictation: .voice
    case .models: .models
    case .microphone: .microphone
    }
  }
  private var generation = UUID()
  func stop() {
    guard active else { hint = ""; return }
    guard !finishing else { return }
    finishing = true
    hint = "Распознаю…"
    DictationFeature.shared.stopDraft(id: generation, cancel: false)
  }
  func cancel() {
    let id = generation
    generation = UUID()
    DictationFeature.shared.stopDraft(id: id, cancel: true)
    active = false
    finishing = false
    hint = ""
  }
  typealias Start = (UUID, @escaping (String) -> Void, @escaping (Float) -> Void, @escaping (String) -> Void) -> Void
  func start(_ m: Model, quick: Bool = false, using begin: Start? = nil) {
    guard !active else { return }
    if m.threads[m.current].token == nil { m.threads[m.current].token = UUID() }
    let token = m.threads[m.current].token
    generation = UUID()
    active = true
    finishing = false
    levels = Array(repeating: 0, count: levels.count)
    hint = "Готовлю микрофон…"
    let start = begin ?? DictationFeature.shared.startDraft
    let id = generation
    start(id, { [weak self, weak m] text in
      guard self?.generation == id, self?.active == true else { return }
      if quick {
        guard let m, !text.isEmpty else { return }
        m.quickDraft += (m.quickDraft.isEmpty ? "" : " ") + text
        return
      }
      guard let m, let index = m.threads.firstIndex(where: { $0.token == token }), !text.isEmpty else { return }
      let gap = m.threads[index].draft.isEmpty ? "" : " "
      m.threads[index].draft += gap + text
      m.save?()
    }, { [weak self] value in
      guard let self, generation == id, active, !finishing else { return }
      hint = "Диктовка"
      levels.removeFirst()
      levels.append(min(1,max(0,value * 7)))
    }, { [weak self] error in
      guard self?.generation == id else { return }
      self?.active = false
      self?.finishing = false
      self?.hint = error
    })
  }
}

struct VoicePill: View {
  let voice: Voice
  var body: some View {
    HStack(spacing: 10) {
      Glyph("mic", 15)
      HStack(spacing: 1.5) {
        let heights = Waveform.barHeights(levels: voice.levels, count: 34, maxHeight: 18, minHeight: 2)
        ForEach(heights.indices, id: \.self) { i in
          Capsule().frame(width: 1.6, height: heights[i])
        }
      }
      .frame(height: 18)
      Text(voice.hint).font(.system(size: 12.5, weight: .medium)).lineLimit(1).minimumScaleFactor(
        0.85)
      Button {
        voice.cancel()
      } label: {
        Glyph("xmark", 11).frame(width: 22, height: 22)
          .background(.white.opacity(0.17), in: Circle())
      }.buttonStyle(Press()).accessibilityLabel("Отменить диктовку").tip("Отменить диктовку")
    }.padding(.horizontal, 12).padding(.vertical, 7).foregroundStyle(.white).background(
      Color(white: 0.115), in: Capsule()
    ).shadow(color: .black.opacity(0.12), radius: 7, y: 3).frame(maxWidth: .infinity)
  }
}
