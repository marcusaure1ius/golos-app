import SwiftUI

/// Small, literal snippets. Quotes from a user's file are never parsed as
/// Markdown, and a result does not retain an entire SQLite chunk.
public struct SourceExcerpt: Equatable, Sendable {
  public let leading: String
  public let match: String
  public let trailing: String

  public static func range(of phrase: String, in text: String) -> Range<String.Index>? {
    let term = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return nil }
    return text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
  }

  public init?(_ text: String, matching phrase: String) {
    guard let range = Self.range(of: phrase, in: text) else { return nil }
    let start = text.index(range.lowerBound, offsetBy: -45, limitedBy: text.startIndex) ?? text.startIndex
    let end = text.index(range.upperBound, offsetBy: 82, limitedBy: text.endIndex) ?? text.endIndex
    func flat(_ part: Substring) -> String {
      String(part.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    }
    leading = (start == text.startIndex ? "" : "…") + flat(text[start..<range.lowerBound])
    match = flat(text[range].prefix(160))
    trailing = (text[range].count > 160 ? "…" : flat(text[range.upperBound..<end])) +
      (text[range].count <= 160 && end != text.endIndex ? "…" : "")
  }

  /// A ranked result may have matched individual words or only the
  /// meaning. Don't emphasize a phrase that isn't actually in the source.
  init?(hit text: String, query: String) {
    if let phrase = Self(text, matching: query) {
      self = phrase
      return
    }
    let terms = LocalQuestion.words(query).filter { $0.count > 2 || $0.contains(where: \.isNumber) }
    for term in terms.prefix(20).sorted(by: { $0.count > $1.count }) {
      if let token = Self(text, matching: term) {
        self = token
        return
      }
    }
    let prefix = text.clean.prefix(128)
    guard !prefix.isEmpty else { return nil }
    leading = String(prefix.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    match = ""
    trailing = prefix.endIndex == prefix.base.endIndex ? "" : "…"
  }

  var styled: AttributedString {
    var hit = AttributedString(match)
    hit.inlinePresentationIntent = .stronglyEmphasized
    return AttributedString(leading) + hit + AttributedString(trailing)
  }

  static func passage(_ text: String, matching phrase: String) -> String? {
    guard let match = range(of: phrase, in: text) else { return nil }
    let windows = LocalAnswerEngine.slices(text)
    let whole = windows.firstIndex { $0.startIndex <= match.lowerBound && $0.endIndex >= match.upperBound }
    let closest = whole ?? windows.firstIndex { $0.indices.contains(match.lowerBound) }
    return closest.map { "text#\($0)" }
  }
}

/// Only keep a small, plain-text excerpt in the palette. Selection carries
/// an exact range (when unambiguous), never a copy of the indexed text.
struct PaletteHit {
  let link: Attachment
  let excerpt: SourceExcerpt?

  init(_ match: WorkspaceMatch, link: Attachment, query: String) {
    var target = link
    let text = match.passage.text
    excerpt = SourceExcerpt(hit: text, query: query)
    if let file = link.document, target.documentHighlight == nil,
       let range = SourceExcerpt.range(of: query, in: text) {
      target.documentHighlight = .init(in: text, excerpt: String(text[range]), filename: file.filename)
    }
    self.link = target
  }
}

/// One row for imported versions, watched files and manual transcripts.
public struct WorkspaceSourceRow: View {
  let title: String
  let icon: String
  let subtitle: String
  let date: Date?
  let excerpt: SourceExcerpt?
  let action: @MainActor () -> Void

  public init(_ title: String, icon: String = "doc.text", subtitle: String,
              date: Date?, excerpt: SourceExcerpt? = nil, action: @escaping @MainActor () -> Void) {
    self.title = title
    self.icon = icon
    self.subtitle = subtitle
    self.date = date
    self.excerpt = excerpt
    self.action = action
  }

  public var body: some View {
    Button { action() } label: {
      HStack(spacing: 12) {
        Glyph(icon, 17).foregroundStyle(UI.muted)
        VStack(alignment: .leading, spacing: 5) {
          Text(verbatim: title).font(.system(size: 14, weight: .medium))
            .lineLimit(2).truncationMode(.middle)
          Text(verbatim: subtitle).font(.system(size: 13)).foregroundStyle(UI.muted)
            .lineLimit(2).truncationMode(.middle)
          if let excerpt {
            Text(excerpt.styled).font(.system(size: 13)).lineSpacing(2)
              .lineLimit(2).padding(.top, 1)
          }
        }
        Spacer(minLength: 10)
        if let date {
          Text(date, style: .date).font(.system(size: 13)).foregroundStyle(UI.muted).fixedSize()
        }
        Glyph("chevron.right", 12).foregroundStyle(UI.muted)
      }.padding(12).contentShape(Rectangle()).hover()
    }.buttonStyle(.plain)
  }
}

/// Match the highlighted row, including its project and precise source
/// revision. New matches may arrive or disappear between a frame and Return.
struct PaletteSelection: Equatable {
  enum Key: Equatable {
    case action(String), thread(Int), task(Int), source(Attachment)
  }
  let project: UUID
  let query: String
  let key: Key

  func index(in choices: [Self]) -> Int? { choices.firstIndex(of: self) }
}
