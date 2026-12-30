import Foundation

/// Scope words and the object of an action can be the very same noun.
/// «Кто подготовит документы на встрече?» must still search the meeting,
/// and the matched sentence must mention documents, not just preparation.
struct QuestionSources: Sendable {
  private(set) var scopes: Set<String> = []
  private(set) var subjects: Set<String> = []
  private(set) var meeting = false
  private(set) var document = false
  var subjectRoots: Set<String> { Set(subjects.map(LocalQuestion.root)) }

  private static let fileWords: Set<String> = [
    "документ", "документа", "документе", "документу", "документом", "документы", "документов",
    "документах", "документам", "документами", "файл", "файла", "файле", "файлу", "файлом",
    "файлы", "файлов", "файлах", "файлам", "файлами"
  ]
  private static let audioWords: Set<String> = LocalQuestion.meetingNouns.union(LocalQuestion.recordingNouns)
    .union(["созвон", "созвона", "созвоне", "созвону", "созвонах", "созвонов", "созвоны", "совещание",
            "совещания", "совещании", "совещаний", "совещанию", "совещаниях", "расшифровка", "расшифровку",
            "расшифровке", "расшифровках", "расшифровки", "расшифровок"])
  private static let objects: Set<String> = [
    "документ", "документы", "документом", "документами", "файл", "файлы", "файлом", "файлами",
    "встречу", "встречи", "запись", "записи",
    "аудиозапись", "видеозапись", "совещание", "совещания", "созвон", "созвоны", "расшифровку", "расшифровки"
  ]
  private static let signals: Set<String> = [
    "в", "во", "из", "по", "на", "согласно", "с", "со", "после", "итоги", "итог", "резюме", "перескажи",
    "найди", "покажи", "сравни", "открой", "анализ", "версии", "содержание", "конспект", "текст"
  ]

  init(_ text: String, namedToken: Int?, summary: Bool) {
    let tokens = LocalQuestion.words(text)
    document = LocalQuestion.has(text, ["в инструкции", "по инструкции", "из инструкции", ".pdf", ".csv", ".docx", ".txt", ".md"])
    meeting = LocalQuestion.has(text, ["в протокол", "из протокол"])
    for (i, word) in tokens.enumerated() {
      let audio = Self.audioWords.contains(word)
      guard audio || Self.fileWords.contains(word) else { continue }
      let previous = i > 0 ? tokens[i - 1] : ""
      let transcript = word == "встречи" && previous == "этой" && i >= 2 &&
        ["расшифровке", "расшифровки", "протоколе", "протокола", "записи"].contains(tokens[i - 2])
      let recent = previous == "свежей" || (previous == "новой" && i >= 2 && tokens[i - 2] == "самой")
      let marked = transcript || recent || Self.signals.contains(previous) ||
        ["последн", "прикрепленн", "приложенн", "выбранн", "загруженн"].contains(where: previous.hasPrefix)
      if i > 0 && !marked && !summary && i != namedToken && Self.objects.contains(word) {
        subjects.insert(word)
      } else {
        scopes.insert(word)
        if audio { meeting = true } else { document = true }
      }
    }
  }
}
