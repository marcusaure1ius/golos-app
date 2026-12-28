import SwiftUI

struct MonthPicker: View {
  @Binding var date: Date
  let currentDay: Date
  @State private var page: Date?
  static var calendar: Calendar { TaskDeadline.calendar }
  static func preset(_ name: String, now: Date = Date()) -> Date? {
    TaskDeadline.date(name, now: now)
  }
  static func days(_ month: Date) -> [Date?] {
    let cal = calendar
    guard let first = cal.dateInterval(of: .month, for: month)?.start,
          let range = cal.range(of: .day, in: .month, for: first) else { return [] }
    let offset = (cal.component(.weekday, from: first) + 5) % 7
    return (0..<42).map { i in
      guard range.contains(i - offset + 1) else { return nil }
      return cal.date(byAdding: .day, value: i - offset, to: first)
    }
  }
  private func turn(_ delta: Int) {
    let first = Self.calendar.dateInterval(of: .month, for: page ?? date)?.start ?? date
    page = Self.calendar.date(byAdding: .month, value: delta, to: first)
  }
  var body: some View {
    let month = page ?? date
    let days = Self.days(month)
    let cal = Self.calendar
    VStack(spacing: 8) {
      HStack(spacing: 6) {
        Text(cal.standaloneMonthSymbols[cal.component(.month, from: month) - 1].capitalized + " " +
             String(cal.component(.year, from: month)))
          .font(.system(size: 17, weight: .medium))
        Spacer()
        Button("Сегодня") { date = currentDay; page = nil }.padding(8).hover()
        arrow(-1)
        arrow(1)
      }
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 7), spacing: 4) {
        ForEach(["Пн","Вт","Ср","Чт","Пт","Сб","Вс"], id: \.self) {
          Text($0).foregroundStyle(UI.muted).frame(height: 24)
        }
        ForEach(days.indices, id: \.self) { i in
          if let day = days[i] {
            let selected = cal.isDate(day, inSameDayAs: date)
            let today = cal.isDate(day, inSameDayAs: currentDay)
            Button { date = day } label: {
              Text(String(cal.component(.day, from: day)))
                .font(.system(size: 16, weight: today || selected ? .semibold : .regular))
                .foregroundStyle(selected ? UI.paper : today ? UI.blue : Color.primary)
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(selected ? Color.primary : .clear, in: RoundedRectangle(cornerRadius: 11))
                .hover()
            }.accessibilityLabel(day.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier:"ru_RU"))))
              .accessibilityAddTraits(selected ? .isSelected : [])
          } else { Color.clear.frame(height: 40) }
        }
      }
    }
  }
  private func arrow(_ delta: Int) -> some View {
    Button { turn(delta) } label: {
      Glyph(delta < 0 ? "chevron.left" : "chevron.right", 15).frame(width: 38, height: 36).hover()
    }.accessibilityLabel(delta < 0 ? "Предыдущий месяц" : "Следующий месяц")
  }
}
