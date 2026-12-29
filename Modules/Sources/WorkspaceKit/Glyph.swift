import SwiftUI

/// Outlines on a 20 pt grid. Closed contours use continuous corners, bends use curves.
struct Glyph: View {
  let key: String
  var size: CGFloat
  init(_ key: String, _ size: CGFloat = 15) {
    self.key = key
    self.size = size
  }
  var body: some View {
    if let path = Self.outline(key) {
      Canvas { ctx, box in
        ctx.scaleBy(x: box.width / 20, y: box.height / 20)
        ctx.stroke(
          path, with: .foreground,
          style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
      }.frame(width: size, height: size)
    } else {
      Image(systemName: key).font(.system(size: size - 1)).frame(width: size, height: size)
    }
  }
  static func outline(_ key: String) -> Path? {
    var p = Path()
    func m(_ x: CGFloat, _ y: CGFloat) { p.move(to: .init(x: x, y: y)) }
    func l(_ x: CGFloat, _ y: CGFloat) { p.addLine(to: .init(x: x, y: y)) }
    func q(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat) {
      p.addQuadCurve(to: .init(x: a, y: b), control: .init(x: x, y: y))
    }
    func line(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) {
      m(a, b)
      l(c, d)
    }
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) {
      p.addRoundedRect(
        in: CGRect(x: x, y: y, width: w, height: h), cornerSize: CGSize(width: r, height: r),
        style: .continuous)
    }
    func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
      p.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }
    func plus(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
      line(x - r, y, x + r, y)
      line(x, y - r, x, y + r)
    }
    func pen() {
      m(8.1, 10.6)
      l(15.3, 3.4)
      q(16.8, 1.9, 18, 3.2)
      q(19.1, 4.4, 17.6, 5.9)
      l(10.5, 13)
      q(10, 13.5, 9.2, 13.7)
      l(7.1, 14.1)
      q(6.5, 14.2, 6.6, 13.5)
      l(7.2, 11.8)
      q(7.5, 11.1, 8.1, 10.6)
    }
    switch key {
    case "arrow.triangle.2.circlepath":
      m(3, 9); q(4, 2.5, 10, 2.5); q(14, 2.5, 16.6, 6)
      m(16.6, 2.5); l(16.6, 6.4); l(12.7, 6.4)
      m(17, 11); q(16, 17.5, 10, 17.5); q(6, 17.5, 3.4, 14)
      m(3.4, 17.5); l(3.4, 13.6); l(7.3, 13.6)
    case "laptopcomputer":
      box(3, 3.5, 14, 10.5, 2.2)
      m(3, 14)
      q(0, 17, 2.5, 16.9)
      l(17.5, 16.9)
      q(20, 17, 17, 14)
    case "lock":
      box(3.7, 8.4, 12.6, 9.3, 2.6)
      m(6.4, 8.4)
      l(6.4, 5.9)
      q(6.4, 2.1, 10, 2.1)
      q(13.6, 2.1, 13.6, 5.9)
      l(13.6, 8.4)
      line(10, 12, 10, 14)
    case "square.and.pencil":
      m(10, 3)
      l(7.3, 3)
      q(2.1, 3, 2.1, 8)
      l(2.1, 12.8)
      q(2.1, 18, 7.3, 18)
      l(12.1, 18)
      q(17.2, 18, 17.2, 12.8)
      l(17.2, 10.3)
      pen()
    case "pencil":
      m(4.5, 12)
      l(13.5, 3)
      q(15.3, 1.2, 17, 3)
      q(18.8, 4.7, 17, 6.5)
      l(8, 15.5)
      q(7.3, 16.2, 6.2, 16.5)
      l(3.5, 17.2)
      q(2.4, 17.5, 2.8, 16.3)
      l(3.5, 13.8)
      q(3.8, 12.7, 4.5, 12)
      line(12.5, 4, 16, 7.5)
    case "tray":
      m(2, 11.7)
      q(2, 10.6, 2.5, 9.4)
      l(4.3, 5.6)
      q(5.2, 3.5, 7.6, 3.5)
      l(12.4, 3.5)
      q(14.8, 3.5, 15.7, 5.6)
      l(17.5, 9.4)
      q(18, 10.6, 18, 11.7)
      l(18, 13)
      q(18, 16.7, 14, 16.7)
      l(6, 16.7)
      q(2, 16.7, 2, 13)
      p.closeSubpath()
      m(2.4, 10.5)
      l(5.5, 10.5)
      q(6.6, 10.5, 7.1, 11.5)
      q(7.6, 13, 10, 13)
      q(12.4, 13, 12.9, 11.5)
      q(13.4, 10.5, 14.5, 10.5)
      l(17.6, 10.5)
    case "folder", "folder.fill":
      m(2, 8.3)
      l(2, 7)
      q(2, 3.4, 5.5, 3.4)
      l(7, 3.4)
      q(8.3, 3.4, 9.3, 4.5)
      q(10.1, 5.5, 11.7, 5.5)
      l(14.6, 5.5)
      q(18, 5.5, 18, 9)
      if key == "folder.fill" {
        m(2, 8.3)
        l(2, 13.6)
        q(2, 16.8, 5.3, 16.8)
        l(13.6, 16.8)
        q(16.4, 16.8, 17.2, 14.4)
        l(18.4, 11)
        q(19.1, 8.9, 16.7, 8.9)
        l(7.7, 8.9)
        q(5.3, 8.9, 4.5, 11.2)
        l(2.9, 15.6)
      } else {
        l(18, 13.2)
        q(18, 16.8, 14.3, 16.8)
        l(5.7, 16.8)
        q(2, 16.8, 2, 13.2)
        l(2, 8.3)
        l(18, 8.3)
      }
    case "text.book.closed":
      box(3.6, 2.2, 12.8, 15.6, 2.8)
      line(3.9, 14, 16, 14)
      line(7.1, 6.1, 12.9, 6.1)
      line(7.1, 9.3, 11.2, 9.3)
    case "books.vertical":
      box(2, 3.2, 3.4, 13.6, 1.4)
      line(2.4, 12.8, 5.1, 12.8)
      line(8.3, 4, 8.3, 16.5)
      var book = Path()
      book.addRoundedRect(
        in: CGRect(x: 13, y: 3.4, width: 3.5, height: 13.4),
        cornerSize: .init(width: 1.5, height: 1.5), style: .continuous)
      p.addPath(
        book,
        transform: CGAffineTransform(translationX: 14.75, y: 10).rotated(by: -0.28).translatedBy(
          x: -14.75, y: -10))
    case "doc.text":
      m(8, 2)
      l(10.4, 2)
      q(11.9, 2, 13, 3.1)
      l(15.4, 5.5)
      q(16.6, 6.7, 16.6, 8.5)
      l(16.6, 13.7)
      q(16.6, 18, 12.3, 18)
      l(7.7, 18)
      q(3.4, 18, 3.4, 13.7)
      l(3.4, 6.3)
      q(3.4, 2, 8, 2)
      m(11.2, 2.3)
      l(11.2, 5)
      q(11.2, 7.5, 13.7, 7.5)
      l(16.2, 7.5)
      line(6.9, 10.5, 13, 10.5)
      line(6.9, 13.6, 11.3, 13.6)
    case "bubble.left":
      m(9.8, 2.7)
      q(18, 2.7, 18, 9.5)
      q(18, 16, 10.3, 16)
      q(9.3, 16, 8.6, 15.9)
      q(8, 15.8, 7.3, 16.2)
      q(5.6, 17.4, 3.7, 17.3)
      q(3, 17.3, 3.4, 16.6)
      q(4.6, 14.5, 3.7, 13.6)
      q(2, 11.9, 2, 9.5)
      q(2, 2.7, 9.8, 2.7)
    case "doc.on.doc":
      box(2, 6.8, 11.2, 11.2, 3.6)
      m(6.8, 6.5)
      q(6.8, 2, 10.7, 2)
      l(14, 2)
      q(18, 2, 18, 6)
      l(18, 9.3)
      q(18, 13.2, 13.5, 13.2)
    case "checklist":
      m(2, 4.9)
      l(3.2, 6.1)
      q(3.8, 6.7, 4.4, 6)
      l(6.8, 3.3)
      circle(4.5, 14, 2.2)
      line(10, 5, 18, 5)
      line(10, 14, 18, 14)
    case "checkmark.circle":
      circle(10, 10, 8)
      m(6.5, 10.1)
      l(8.2, 11.9)
      q(8.9, 12.6, 9.6, 11.8)
      l(13.6, 7.5)
    case "automation":
      box(2, 2.5, 6, 6, 2)
      box(12, 11.5, 6, 6, 2)
      m(8, 5.5); l(12, 5.5); q(15, 5.5, 15, 8.5); l(15, 11.5)
      m(5, 11); l(5, 12); q(5, 14.5, 7.5, 14.5); l(8.8, 14.5)
    case "play":
      m(5, 4.6)
      q(5, 2.3, 7, 3.5)
      l(16.3, 9)
      q(18, 10, 16.3, 11)
      l(7, 16.5)
      q(5, 17.7, 5, 15.4)
      p.closeSubpath()
    case "pause":
      for x: CGFloat in [4.6, 11.9] {
        p.addRoundedRect(in: CGRect(x: x, y: 3.6, width: 3.5, height: 12.8),
                         cornerSize: CGSize(width: 1.6, height: 1.6), style: .continuous)
      }
    case "waveform":
      line(2, 9, 2, 11)
      line(6, 5.5, 6, 14.5)
      line(10, 2, 10, 18)
      line(14, 5, 14, 15)
      line(18, 8, 18, 12)
    case "list.bullet", "list.bullet.indent":
      for y: CGFloat in [4.6, 10, 15.4] {
        line(2.6, y, 3.2, y)
        line(7.4, y, 17.8, y)
      }
    case "text.quote":
      for x: CGFloat in [3.5, 11.5] {
        m(x, 7.6)
        q(x, 4, x + 3.6, 3.1)
        circle(x + 1.8, 7.6, 1.8)
      }
      line(3, 13, 17, 13)
      line(3, 17, 13, 17)
    case "plus.square", "square":
      box(2, 2, 16, 16, 4.8)
      if key == "plus.square" { plus(10, 10, 3.7) }
    case "sidebar.left", "sidebar.right":
      box(1.5, 3, 17, 14, 4.2)
      let x: CGFloat = key == "sidebar.left" ? 7 : 13
      line(x, 3.3, x, 16.7)
    case "magnifyingglass":
      circle(8.6, 8.6, 6.4)
      line(13.3, 13.3, 18, 18)
    case "plus": plus(10, 10, 6.8)
    case "xmark":
      line(4, 4, 16, 16)
      line(4, 16, 16, 4)
    case "chevron.left":
      m(13, 3.6)
      l(7.8, 8.8)
      q(6.6, 10, 7.8, 11.2)
      l(13, 16.4)
    case "chevron.right":
      m(7, 3.6)
      l(12.2, 8.8)
      q(13.4, 10, 12.2, 11.2)
      l(7, 16.4)
    case "chevron.down":
      m(3.6, 7)
      l(8.8, 12.2)
      q(10, 13.4, 11.2, 12.2)
      l(16.4, 7)
    case "checkmark":
      m(3.4, 10)
      l(7, 13.6)
      q(8, 14.6, 9, 13.4)
      l(16.6, 5.2)
    case "arrow.up":
      line(10, 17, 10, 3.4)
      m(3.5, 9.4)
      l(8.7, 4.2)
      q(10, 2.9, 11.3, 4.2)
      l(16.5, 9.4)
    case "mic":
      box(7, 1.7, 6, 10.4, 3)
      m(4.1, 9)
      q(4.1, 15.1, 10, 15.1)
      q(15.9, 15.1, 15.9, 9)
      line(10, 15.1, 10, 18.1)
    case "trash":
      line(2.8, 5, 17.2, 5)
      box(7, 1.9, 6, 3, 1.5)
      m(4.6, 5)
      l(5.3, 16)
      q(5.4, 18, 7.3, 18)
      l(12.7, 18)
      q(14.6, 18, 14.7, 16)
      l(15.4, 5)
      line(8.3, 8.6, 8.5, 14.1)
      line(11.7, 8.6, 11.5, 14.1)
    default: return nil
    }
    return p
  }
}
struct GlyphLabel: View {
  let text: String, key: String
  init(_ text: String, systemImage: String) {
    self.text = text
    key = systemImage
  }
  var body: some View {
    Label {
      Text(text)
    } icon: {
      Glyph(key, 16)
    }
  }
}
