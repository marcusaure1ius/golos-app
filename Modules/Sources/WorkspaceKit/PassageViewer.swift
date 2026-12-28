import SwiftUI

/// The search windows overlap for long lines. Split the original only at
/// the highlighted range and the page boundaries so no text is repeated.
struct PassageLayout {
  struct Block: Identifiable {
    let id: Int
    let text: String
  }
  var blocks: [Block] = []
  var selected: Int?

  init(_ text: String, key: String?, phrase: String = "") {
    func append(_ slice: Substring, selected: Bool = false) {
      var remaining = slice
      while !remaining.isEmpty, !Task.isCancelled {
        let limit = remaining.index(remaining.startIndex, offsetBy: 2400, limitedBy: remaining.endIndex) ?? remaining.endIndex
        let end: String.Index
        if limit != remaining.endIndex,
           let boundary = remaining[..<limit].lastIndex(where: \.isNewline)
                           ?? remaining[..<limit].lastIndex(where: \.isWhitespace) {
          end = remaining.index(after: boundary)
        } else { end = limit }
        if selected { self.selected = blocks.count }
        blocks.append(.init(id: blocks.count, text: String(remaining[..<end])))
        remaining = remaining[end...]
      }
    }
    if let match = SourceExcerpt.range(of: phrase, in: text) {
      // Keep context on both sides of a literal hit, even when the matching
      // phrase crosses an indexing window or belongs to one very long line.
      let before = text.index(match.lowerBound, offsetBy: -240, limitedBy: text.startIndex) ?? text.startIndex
      let after = text.index(match.upperBound, offsetBy: 460, limitedBy: text.endIndex) ?? text.endIndex
      let first = text[before..<match.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? before
      let last = text[match.upperBound..<after].firstIndex(where: \.isNewline) ?? after
      append(text[..<first])
      append(text[first..<last], selected: true)
      append(text[last...])
      return
    }
    if let key, key.hasPrefix("text#"), let index = Int(key.dropFirst(5)), index >= 0 {
      let windows = LocalAnswerEngine.slices(text)
      if windows.indices.contains(index) {
        let focus = windows[index]
        append(text[..<focus.startIndex])
        append(focus, selected: true)
        append(text[focus.endIndex...])
        return
      }
    }
    append(text[...])
  }
}

struct LocalPassageViewer: View {
  let text: String
  let key: String?
  let scroll: ScrollViewProxy
  var phrase = ""
  @State private var layout: PassageLayout?
  @State private var didScroll = false

  private func marked(_ block: PassageLayout.Block) -> AttributedString {
    var text = AttributedString(block.text)
    if !phrase.isEmpty,
       let range = text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) {
      text[range].inlinePresentationIntent = .stronglyEmphasized
      text[range].backgroundColor = UI.blue.opacity(0.16)
    }
    return text
  }

  @ViewBuilder
  private func rows(_ layout: PassageLayout) -> some View {
    if key != nil && layout.selected == nil {
      Text("Исходный фрагмент не найден.").foregroundStyle(UI.muted).padding(.bottom, 8)
    }
    ForEach(layout.blocks) { block in
      let active = layout.selected == block.id
      (active ? Text(marked(block)) : Text(verbatim: block.text))
        .lineSpacing(5).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(active && phrase.isEmpty ? 10 : 0)
        .background(active && phrase.isEmpty ? UI.blue.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .id("local-\(block.id)")
    }
  }

  var body: some View {
    if let layout {
      // A lazy stack estimates the height of preceding off-screen text. With
      // mixed line lengths those estimates can land hundreds of lines away.
      Group {
        if layout.selected != nil {
          VStack(alignment: .leading, spacing: 0) { rows(layout) }
        } else {
          LazyVStack(alignment: .leading, spacing: 0) { rows(layout) }
        }
      }
      .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
        guard !didScroll, size.height > 0, let id = layout.selected else { return }
        didScroll = true
        scroll.scrollTo("local-\(id)", anchor: .center)
      }
    } else {
      ProgressView().controlSize(.small).task {
        let (value, focus, term) = (text, key, phrase)
        let job = Task.detached(priority: .userInitiated) { PassageLayout(value, key: focus, phrase: term) }
        let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        if !Task.isCancelled { layout = result }
      }
    }
  }
}
