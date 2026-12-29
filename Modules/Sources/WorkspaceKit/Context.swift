import SwiftUI

enum Removal: Identifiable {
  case project(Model)
  case chat(Int)
  case task(Int)
  var id: String { String(describing: self) }
}
struct Minutes: Codable, Identifiable, Equatable, Sendable {
  var id = UUID()
  var name: String, text: String
  var date = Date()
  func matches(_ q: String) -> Bool {
    q.isEmpty || name.localizedCaseInsensitiveContains(q)
      || text.localizedCaseInsensitiveContains(q)
  }
  func quote(_ q: String) -> String {
    let snippet = LocalDoc(url: URL(fileURLWithPath: "/"), text: text, status: "").excerpt(q)
    return "Из встречи «\(name)»\n\n> " + snippet
  }
}
enum Sample {
  static let lines = [
    (
      "31:52", "Мария Орлова",
      "Сейчас ночная выгрузка попадает в модель только к шести утра. Если платёж прошёл днём, до завтра мы его не увидим."
    ),
    (
      "32:14", "Антон Морозов",
      "Тогда договорились. Считаем признаки онлайн в момент платежа. Сначала проверяем лимиты, потом считаем признаки и передаём результат модели."
    ),
    (
      "32:38", "Мария Орлова",
      "Окно наблюдения пока оставляем открытым. Уточни, за сколько дней нам нужна история."
    ),
    ("33:05", "Антон Морозов", "Я обновлю схему и к пятнице проверю расчёт на выборке."),
  ]
  static let intro =
    "Каждую ночь сервис выгружает операции за предыдущие сутки и пересчитывает признаки до 06:00. Модель использует последний готовый набор."
  static let steps = [
    "Проверка лимитов", "Загрузка признаков из ночной выгрузки", "Оценка риска по модели",
  ]
  static let result =
    "После проверки лимитов сервис должен рассчитать признаки по свежим операциям. Вторая версия документа ещё описывает старый порядок."
  static let document =
    (["Подготовка данных", intro, "Обработка платежа"] + steps + ["Решение на встрече", result])
    .joined(separator: "\n")
  static func content(_ d: Detail) -> String {
    d == .doc
      ? document : lines.map { [$0.0, $0.1, $0.2].joined(separator: " ") }.joined(separator: "\n")
  }
  static func source(_ d: Detail, _ q: String) -> Attachment {
    if d == .meeting, !q.isEmpty,
      let hit = lines.first(where: {
        ($0.0 + " " + $0.1 + " " + $0.2).localizedCaseInsensitiveContains(q)
      })
    {
      return .talk(hit.0)
    }
    return Attachment(d)
  }
}
extension Model {
  static let decisionSources: [Attachment] = [.talk("32:14"), .talk("32:38"), .talk("33:05")]
  static let decision =
    "На встрече решили считать признаки **при каждом платеже**. Антон обновит схему и к пятнице проверит расчёт на выборке. Окно наблюдения пока не определили."
  func meetingsList() {
    if prepareMaterials?(.project(uid)) == true { return }
    if linked { browse(.project(uid)); return }
    listing = true
    open(.meeting)
  }
  func discuss(_ i: Int) {
    let id = i == 1 ? 25 : 24
    let n = letters[i]
    letters[i].read = true
    if let j = threads.firstIndex(where: { $0.topic == id }) { show(j) } else { newChat() }
    threads[current].alertText = n.title + "\n" + n.text
    if i == 0 {
      attach(.talk("32:14"))
    } else if let task = work.first(where: { $0.id == id }) {
      attach(Attachment(task))
    }
    focusPrompt += 1
  }
  func eraseChat(_ id: Int) {
    guard threads.indices.contains(id) else { return }
    for reply in threads[id].messages where reply.status?.pending == true { stopReply(reply.id) }
    let next = current == id ? max(0, id - 1) : current - (current > id ? 1 : 0)
    var list = threads
    list.remove(at: id)
    if list.isEmpty { list = [Conversation(id: 0, title: "Новый чат", question: "", answer: "")] }
    for i in list.indices { list[i].id = i }
    history = [next]
    future = []
    threads = list
    rename = nil
  }
  func eraseTask(_ id: Int) {
    guard let idx = work.firstIndex(where: { $0.id == id }) else { return }
    removeTaskData(id, at: idx)
    finishTaskRemoval(at: idx)
  }
  func finishTaskRemoval(at idx: Int) {
    if selected > idx { selected -= 1; return }
    guard selected == idx else { return }
    selected = 0
    cancelPart()
    if tabs.contains(.task) {
      if pane == .task { open(.tasks) }
      close(.task)
    }
  }
  func removeTaskData(_ id: Int, at idx: Int) {
    high = max(high, id)
    work.remove(at: idx)
    let mine: (Attachment) -> Bool = { $0.taskID == id && ($0.ownerID == nil || $0.ownerID == self.uid) }
    for i in threads.indices { threads[i].attachments.removeAll(where: mine) }
    for i in work.indices where work[i].links?.contains(where: mine) == true {
      if work[i].provenance == nil { work[i].provenance = work[i].links }
      work[i].links?.removeAll(where: mine)
    }
    links.removeAll(where: mine)
  }
  var similar: Work? {
    work.first { item in
      LocalQuestion.normalize(item.name) == LocalQuestion.normalize(draftTask)
        || (reviewing && demo && item.id == 24
          && links.contains { $0.kind == .doc || ($0.kind == .meeting && $0.meetingID == nil) })
    }
  }
  var validTask: Bool { !draftTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  var scopeName: String {
    if scope != "Только встреча" { return scope }
    return meetings.first { $0.id == scopeMeeting }?.name
      ?? (demo ? Detail.meeting.title : "Выбери встречу")
  }
}
struct Meetings: View {
  @Environment(Model.self) var m
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      GlyphLabel(m.name, systemImage: "folder").foregroundStyle(UI.muted)
      HStack {
        Text("Встречи").font(.system(size: 23, weight: .semibold))
        Spacer()
        Button("Добавить встречу") { m.meetingForm = true }.buttonStyle(Pill())
      }
      MaterialScope(meetings: true)
      if m.meetings.isEmpty && !m.demo {
        Text(
          "Здесь пока нет встреч. Добавь название и текст расшифровки, чтобы искать по встрече и обсуждать её в чате."
        ).foregroundStyle(UI.muted).lineSpacing(4)
      }
      ForEach(m.meetings) { t in
        row(Attachment(t), t.date.formatted(date: .abbreviated, time: .shortened), t.text)
      }
      if m.demo {
        row(
          Attachment(.meeting), "Демо · 42 мин",
          "Решили считать признаки в момент платежа. Антон проверит расчёт на выборке к пятнице.")
      }
    }
  }
  @ViewBuilder func row(_ a: Attachment, _ time: String, _ line: String) -> some View {
    Rule()
    Button {
      m.view(a)
    } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(a.name).fontWeight(.medium)
          Spacer()
          Text(time).font(.system(size: 12.5)).foregroundStyle(UI.muted)
        }
        Text(line).foregroundStyle(UI.muted).lineLimit(2).multilineTextAlignment(.leading)
      }.padding(10).hover()
    }
  }
}
struct TranscriptForm: View {
  @Environment(Model.self) var m
  @State var title = ""
  @State var bodyText = ""
  var body: some View {
    FormCard(title: "Добавить встречу", cancel: { m.meetingForm = false }) {
      Text("Название встречи *")
      TextField("Например, планирование", text: $title).entry()
      Text("Расшифровка *")
      Text("Вставь текст целиком или по репликам с новой строки.\nНапример, 00:15 Анна — Обсудим план на неделю.")
        .font(.system(size: 13)).foregroundStyle(UI.muted).lineSpacing(3)
      TextEditor(text: $bodyText).textEditorStyle(.plain).font(.system(size: 14)).scrollContentBackground(.hidden).frame(height: 150).entry()
      HStack {
        if title.clean.isEmpty || bodyText.clean.isEmpty {
          Text(title.clean.isEmpty && bodyText.clean.isEmpty ? "* Оба поля обязательны" :
            (title.clean.isEmpty ? "Введи название встречи" : "Добавь текст расшифровки"))
            .foregroundStyle(UI.muted).font(.system(size: 13))
        }
        Spacer()
        Button("Добавить") {
          let t = Minutes(name: title.clean, text: bodyText.clean)
          m.meetings.insert(t, at: 0)
          m.meetingForm = false
          m.view(Attachment(t))
        }.buttonStyle(Pill(primary: true)).disabled(title.clean.isEmpty || bodyText.clean.isEmpty)
      }
    }
  }
}
struct MeetingPath: View {
  @Environment(Model.self) var m
  var body: some View {
    HStack {
      GlyphLabel(m.name, systemImage: "folder")
      Glyph("chevron.right", 11)
      Button("Встречи") { m.meetingsList() }.foregroundStyle(UI.blue).padding(4).hover()
    }.foregroundStyle(UI.muted)
  }
}
