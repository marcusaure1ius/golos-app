import SwiftUI

enum Block: Equatable {
  case heading(Int, String)
  case paragraph(String)
  case bullet(Int, String, String)
  case line
  case quote(String)
  case code(String, String)
  case table([[String]])
  case quotedTable([[String]])
  static func parse(_ text: String) -> [Block] {
    let lines = text.components(separatedBy: "\n")
    var i = 0
    var out = [Block]()
    func cells(_ s: String) -> [String] {
      s.trimmingCharacters(in: CharacterSet(charactersIn: "| ")).components(separatedBy: "|").map {
        $0.trimmingCharacters(in: .whitespaces)
      }
    }
    while i < lines.count {
      let raw = lines[i]
      let s = raw.trimmingCharacters(in: .whitespaces)
      i += 1
      if s.isEmpty { continue }
      if s.hasPrefix("~~~") || s.hasPrefix("```") {
        let fence = s.prefix(3)
        var code = [String]()
        while i < lines.count && !lines[i].hasPrefix(fence) {
          code.append(lines[i])
          i += 1
        }
        i += 1
        out.append(.code(String(s.dropFirst(3)), code.joined(separator: "\n")))
        continue
      }
      if s.contains("|"), i < lines.count, lines[i].contains("-"), lines[i].contains("|"),
        cells(lines[i]).allSatisfy({ $0.allSatisfy { "-: ".contains($0) } })
      {
        var rows = [cells(s)]
        i += 1
        while i < lines.count && lines[i].contains("|") {
          rows.append(cells(lines[i]))
          i += 1
        }
        out.append(.table(rows))
        continue
      }
      let hashes = s.prefix { $0 == "#" }.count
      if hashes > 0 && hashes <= 6 && s.dropFirst(hashes).first == " " {
        out.append(.heading(hashes, String(s.dropFirst(hashes + 1))))
      } else if ["---", "***", "___"].contains(s) {
        out.append(.line)
      } else if s.hasPrefix(">") {
        let content = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        if i < lines.count, lines[i].hasPrefix("> "), let header = WorkspaceTable(content),
           let fields = header.cells(String(lines[i].dropFirst(2))) {
          out.append(.quotedTable([header.header, fields]))
          i += 1
        } else {
          out.append(.quote(content))
        }
      } else if let mark = s.split(separator: " ").first,
        ["-", "+", "*"].contains(mark) || (mark.last == "." && Int(mark.dropLast()) != nil)
      {
        out.append(
          .bullet(
            min(4, raw.prefix { $0 == " " }.count / 2), mark.last == "." ? String(mark) : "•",
            String(s.dropFirst(mark.count + 1))))
      } else {
        out.append(.paragraph(s))
      }
    }
    return out
  }
}
struct MarkdownAnswer: View {
  let text: String
  func inline(_ line: String) -> Text {
    var rich =
      (try? AttributedString(
        markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(line)
    for run in rich.runs where run.inlinePresentationIntent?.contains(.code) == true {
      rich[run.range].font = Font.system(size: 14, design: .monospaced)
      rich[run.range].backgroundColor = UI.faint
    }
    return Text(rich)
  }

  var body: some View {
    let blocks = Block.parse(text)
    VStack(alignment: .leading, spacing: 11) {
      ForEach(blocks.indices, id: \.self) { i in
        switch blocks[i] {
        case .heading(let level, let title):
          inline(title).font(
            .system(size: level == 1 ? 22 : level == 2 ? 19 : 16, weight: .semibold)
          ).padding(.top, i == 0 ? 0 : 7)
        case .paragraph(let s): inline(s)
        case .line: Rule()
        case .quote(let s):
          HStack {
            RoundedRectangle(cornerRadius: 1.5).fill(.secondary.opacity(0.45)).frame(width: 3)
            Text(verbatim: s)
          }.fixedSize(horizontal: false, vertical: true).foregroundStyle(UI.muted)
        case .bullet(let depth, let label, let s):
          HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(label).frame(minWidth: 18, alignment: .trailing)
            inline(s)
          }.padding(.leading, CGFloat(depth * 17))
        case .table(let rows):
          WorkspaceGrid(rows: rows, selected: [], cell: inline)
        case .quotedTable(let rows):
          WorkspaceGrid(rows: rows, selected: []) { Text(verbatim: $0) }
        case .code(let lang, let body): CodeSnippet(lang: lang, code: body)
        }
      }
    }.lineSpacing(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(
      maxWidth: .infinity, alignment: .leading
    )
    .environment(
      \.openURL,
      OpenURLAction { url in
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
      })
  }
}
struct CodeSnippet: View {
  var lang: String, code: String
  @State var copied = false
  var highlighted: AttributedString {
    var a = AttributedString(code)
    for (expression, color) in [
      (
        #"\b(let|var|import|return|if|else|func|class|struct|for|in|true|false|def|const|function|from|SELECT|WHERE|FROM)\b"#,
        Color.purple
      ), (#"\b\d+\b"#, Color.blue), (#""[^"\n]*""#, Color.green), (#"(?m)//.*$"#, Color.secondary),
    ] {
      if let re = try? NSRegularExpression(pattern: expression) {
        for hit in re.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
          if let r = Range(hit.range, in: code), let range = Range(r, in: a) {
            a[range].foregroundColor = color
          }
        }
      }
    }
    return a
  }
  var body: some View {
    VStack(spacing: 6) {
      HStack {
        Text(lang.isEmpty ? "Код" : lang).font(.caption)
        Spacer()
        Icon(copied ? "checkmark" : "doc.on.doc", "Скопировать код") {
          #if UITEST
            let board = NSPasteboard(name: .init("FocusTest." + TestSession.runID.uuidString))
          #else
            let board = NSPasteboard.general
          #endif
          board.clearContents()
          board.setString(code, forType: .string)
          #if UITEST
            TestSession.trace(
              board.string(forType: .string) == "let score = 92"
                ? "copy sample OK" : "copy mismatch")
            board.releaseGlobally()
          #endif
          copied = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1) { copied = false }
        }
      }.foregroundStyle(UI.muted)
      ScrollView(.horizontal) {
        Text(highlighted).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
      }
    }.padding(12).background(UI.faint, in: RoundedRectangle(cornerRadius: 11))
  }
}

/// The answer and cited document share spacing, horizontal scrolling and
/// header style. Only agent-authored Markdown can opt into rich cells.
struct WorkspaceGrid: View {
  let rows: [[String]]
  let selected: Set<Int>
  let cell: (String) -> Text

  var body: some View {
    ScrollView(.horizontal) {
      Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
        ForEach(rows.indices, id: \.self) { r in
          GridRow {
            ForEach(rows[r].indices, id: \.self) { c in
              let value = rows[r][c]
              cell(value)
                .fontWeight(r == 0 ? .semibold : .regular)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(r == 0 ? UI.faint : (selected.contains(r) ? UI.blue.opacity(0.12) : .clear))
                .overlay(alignment: .bottom) { if r + 1 < rows.count { Rule() } }
            }
          }
        }
      }
      .font(.system(size: 14))
      .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(UI.line, lineWidth: 1))
      .padding(.bottom, 8)
    }.fixedSize(horizontal: false, vertical: true)
  }
}
