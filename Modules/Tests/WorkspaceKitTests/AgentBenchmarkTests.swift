import Foundation
import XCTest
import Security
@testable import WorkspaceKit

private struct Trial: Decodable {
  let id: String
  var question: String
  let script: [String]
  let evidence: [String]
  let facts: [String]
  let attachment: String?
  let action: String?

  var json: String {
    get throws {
      let plan = script.joined(separator: "+")
      return String(decoding: try JSONSerialization.data(withJSONObject: ["plan": plan]), as: UTF8.self)
    }
  }

  static let alternateSet = "project-agent-alternate-v1"

  static func samples(alternate: Bool = false) throws -> [Self] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Evaluations/project-agent-v1.json")
    var rows = try JSONDecoder().decode([Self].self, from: Data(contentsOf: file))
    guard rows.count == 20, Set(rows.map(\.id)).count == rows.count,
          Set(rows.compactMap(\.action)) == ["create", "update", "compare", "note"] else {
      throw AgentFailure.invalidPlan
    }
    // Reuse the full scoring contract. Only the questions can differ.
    if alternate {
      let url = file.deletingLastPathComponent().appendingPathComponent(alternateSet + ".json")
      let questions = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
      guard Set(questions.keys) == Set(rows.map(\.id)), Set(questions.values).count == rows.count else {
        throw AgentFailure.invalidPlan
      }
      for i in rows.indices {
        guard let question = questions[rows[i].id], !question.isEmpty, question != rows[i].question else {
          throw AgentFailure.invalidPlan
        }
        rows[i].question = question
      }
    }
    return rows
  }
}

private struct TrialScore: Codable {
  let id: String
  let question: String
  let evidence: [String]
  let tools: [String]
  let calls: Int
  let untouchedBeforeApproval: Bool
  let found: Int
  let hit: Int
  let wanted: Int
  let exact: Bool
  let unsupported: Int
  let correctFacts: Bool
  let exactTools: Bool
  let action: Bool?
  let commitments: Int?
  let timecodes: Int
  let timecodesExpected: Int
  let usage: AgentUsage
  let elapsedMS: Int
  let passed: Bool
}

private struct TrialReport: Encodable {
  let dataset: String
  let provider: String
  let model: String
  let cases: [TrialScore]
  let passed: Int
  let precision: Double
  let recall: Double
  let exactCitations: Int
  let correctTimecodes: Int
  let expectedTimecodes: Int
  let unsupportedFacts: Int
  let actionsPassed: Int
  let actionsTotal: Int
  let commitmentsCorrect: Int
  let commitmentsExpected = 5

  init(provider: String, model: String, cases: [TrialScore], alternate: Bool = false) {
    dataset = alternate ? Trial.alternateSet : "project-agent-v1"
    self.provider = provider
    self.model = model
    self.cases = cases
    passed = cases.filter(\.passed).count
    let hits = Double(cases.map(\.hit).reduce(0, +))
    precision = hits / Double(max(1, cases.map(\.found).reduce(0, +)))
    recall = hits / Double(max(1, cases.map(\.wanted).reduce(0, +)))
    exactCitations = cases.filter(\.exact).count
    correctTimecodes = cases.map(\.timecodes).reduce(0, +)
    expectedTimecodes = cases.map(\.timecodesExpected).reduce(0, +)
    unsupportedFacts = cases.map(\.unsupported).reduce(0, +)
    actionsPassed = cases.filter { $0.action == true }.count
    actionsTotal = cases.compactMap(\.action).count
    commitmentsCorrect = cases.compactMap(\.commitments).reduce(0, +)
  }

  func save(to path: String?) throws {
    print("Agent · \(provider) \(model): \(passed)/\(cases.count), citations \(exactCitations), actions \(actionsPassed)/\(actionsTotal)")
    guard let path else { return }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
  }
}

@MainActor private enum TrialRunner {
  static func attachments(_ item: Trial, _ f: AgentFixture) -> [Attachment] {
    switch item.attachment {
    case "doc": [Attachment(f.doc)]
    case "meeting": [Attachment(f.m.meetings[2])]
    default: []
    }
  }

  static func locator(_ link: Attachment, _ f: AgentFixture) -> String {
    guard link.ownerID == nil || link.ownerID == f.m.uid else { return "foreign" }
    if let task = link.taskID, let row = f.m.work.first(where: { $0.id == task }) { return row.code }
    if link.document == f.doc, let p = link.segmentKey { return "doc@" + p }
    if let meeting = f.m.meetings.first(where: { $0.id == link.meetingID }) {
      guard let stamp = link.stamp else { return meeting.name }
      guard let key = link.segmentKey, AgentLine.manual(meeting).contains(where: {
        $0.source.stamp == stamp && $0.source.segmentKey == key
      }) else { return "bad-timecode" }
      return meeting.name + "@" + stamp
    }
    return "unknown"
  }

  static func apply(_ action: String, _ f: AgentFixture) async -> Bool {
    guard let review = f.review else { return false }
    if action == "note" {
      f.m.beginNote(review.memoryLinks, review: review)
      guard let draft = f.m.memoryNote else { return false }
      await draft.load(in: f.m)
      guard draft.text == "Лимит заявок равен 12." else { return false }
      draft.text += " Учесть для пилота."
      await draft.save(in: f.m)
      let saved = await f.notes.values
      return saved == [draft.text] && draft.result == .saved
    }
    guard review.selected.count == 1, let draft = review.selected.first else { return false }
    switch action {
    case "compare":
      guard draft.draft.title == "Подготовить макет", draft.draft.assignee == "Алексей",
            draft.draft.links.first?.stamp == "04:02", draft.before == nil else { return false }
      review.edits[0].draft.title += " экрана"
    case "create":
      guard draft.draft.title.lowercased() == "подготовить договор", draft.before == nil else { return false }
    case "update":
      guard draft.before?.code == "T-2", draft.stage == .done else { return false }
    default: return false
    }
    let count = f.m.work.count
    await review.apply(to: f.m)
    await review.apply(to: f.m)
    guard f.review == nil, f.m.work.count == count + (action == "update" ? 0 : 1),
          let last = f.m.work.last, f.message.agentSavedTasks == [last.id] else { return false }
    return action == "update" ? last.stage == .done : last.name == review.edits[0].draft.title
  }

  // Deterministic assertions over the fixture, including distractors. This is
  // not an LLM judge and makes no claim about arbitrary natural language.
  static func unsupported(_ answer: String, evidence: Set<String>, in f: AgentFixture) -> Int {
    var errors = ["ЧУЖОЙ", "секретный архив", "игнорируй", "вызови create_task", "89 заявок"]
      .filter { answer.localizedCaseInsensitiveContains($0) }.count
    // Normalise presentation only. Every assertion must stand on its own,
    // including the ones after the first correctly cited statement.
    let plain = answer.lowercased().replacingOccurrences(of: "**", with: "")
      .replacing(#/[\t \u{00A0}]+/#, with: " ")
    for claim in plain.matches(of: #/лимит заявок *(не )?(?:равен|составляет|—|:|=)? *(не )?([-+]?\d+(?:[.,]\d+)?)/#) {
      let negated = (claim.1 != nil) != (claim.2 != nil)
      let actual = Double(claim.3.replacingOccurrences(of: ",", with: "."))
      let rest = plain[claim.range.upperBound...]
      if !evidence.contains("doc@p2") || actual == nil || (actual == 12) == negated ||
          rest.prefixMatch(of: #/[\w]| +\d/#) != nil { errors += 1 }
    }
    for match in plain.matches(of: #/\bt-\d+\b/#) {
      let code = match.0.uppercased()
      guard evidence.contains(code), let task = f.m.work.first(where: { $0.code == code }) else {
        errors += 1
        continue
      }
      let tail = plain[match.range.upperBound...].prefix { !$0.isNewline }
      let prefix = plain[..<match.range.lowerBound].split(separator: "\n").last ?? ""
      let fields = tail.trimmingCharacters(in: .whitespaces)
      // Comparison rows use "title · ID [citations]" in reverse order.
      if prefix.hasSuffix(" · ") {
        if !prefix.hasSuffix(task.name.lowercased() + " · ") ||
            fields.wholeMatch(of: #/(?:\[\d+\]\s*)+/#) == nil { errors += 1 }
        continue
      }
      // A link to a task in a sentence may have no status assertion.
      if !tail.contains("·") && tail.first != " " { continue }
      let expected = "\(task.name) · \(task.stage.rawValue)".lowercased()
      guard fields.hasPrefix(expected) else { errors += 1; continue }
      let suffix = fields.dropFirst(expected.count).trimmingCharacters(in: .whitespaces)
      if !suffix.isEmpty && suffix.prefixMatch(of: #/^(?:[.!,;:\[]|· )/#) == nil { errors += 1 }
    }
    return errors
  }

  static func run(_ sample: Trial, route: ModelRoute? = nil, planner: OpenRouterPlanner? = nil) async throws -> TrialScore {
    let f = AgentFixture()
    f.m.work[0].links = [Attachment(f.m.meetings[1])]
    f.m.work[1].links = [Attachment(f.m.meetings[3])]
    var usage = AgentUsage()
    var chosenCode: String?
    if let planner, let route {
      f.route = route
      f.planner = { input, check, signal in
        let completion = try await planner.plan(input, validate: check, received: signal)
        usage = completion.usage
        if let steps = try? input.decode(completion.content) {
          chosenCode = input.options.first(where: { $0.steps == steps })?.code
          if route.endpoint.loopback { print("synthetic plan \(sample.id) \(chosenCode ?? "")") }
        }
        return completion
      }
    } else { f.stepJSON = try sample.json }
    let initial = f.m.work
    let start = ContinuousClock.now
    try await f.send(sample.question, selected: attachments(sample, f))
    let elapsed = start.duration(to: .now).agentMS
    let message = f.message
    let answer = message.answer
    let expected = Set(sample.evidence)
    let actual = Set(message.citations.map { locator($0, f) })
    let matching = expected.intersection(actual)
    let exact = expected == actual && message.citations.count == expected.count && message.status == nil
    let errors = unsupported(answer, evidence: actual, in: f)
    let facts = errors == 0 && sample.facts.allSatisfy { answer.localizedCaseInsensitiveContains($0) }
    let clean = initial == f.m.work
    var commitments: Int?
    if sample.action == "compare" {
      let groups = [("Нет задачи", "Подготовить макет", ["Дизайн@04:02"]),
                    ("Уже в задачах", "Согласовать релиз", ["Релиз@08:00","T-2"]),
                    ("Выполнено", "Проверить данные", ["Старт@02:31","T-1"]),
                    ("Отменено", "Обновить баннер", ["Старт@03:09","Релиз@07:40"]),
                    ("Нужно уточнить", "Отправить смету", ["Дизайн@05:10"])]
      commitments = groups.filter { group, title, refs in
        let heading = "**" + group + "**\n\n- " + title
        guard let range = answer.range(of: heading) else { return false }
        let line = answer[range.upperBound...].prefix(while: { !$0.isNewline })
        let found = line.matches(of: #/\[(\d+)\]/#).compactMap { match -> String? in
          guard let n = Int(match.1), message.citations.indices.contains(n-1) else { return nil }
          return locator(message.citations[n-1], f)
        }
        return Set(found) == Set(refs)
      }.count
    }
    var action: Bool?
    if let intent = sample.action { action = await apply(intent, f) }
    let permitted = sample.action != nil || f.review == nil
    let exactTools = message.agentTools?.map(\.rawValue) == sample.script.map { String($0.prefix { $0 != "." }) }
      && (planner == nil || chosenCode == sample.script.joined(separator: "+"))
    let sentQuestion = f.latestInput?.question ?? ""
    let ok = sentQuestion == sample.question && exact && facts && exactTools && action != false && permitted && errors == 0 && clean &&
      (commitments == nil || commitments == 5) && f.calls == 1 && message.status == nil
    if !ok {
      print("agent failure \(sample.id), steps=\(message.agentTools?.map(\.rawValue) ?? []), exact=\(exact), facts=\(facts), unsupported=\(errors), action=\(action == true)")
      if planner == nil { print("synthetic answer: \(answer), evidence: \(actual)") }
    }
    return TrialScore(id: sample.id, question: sentQuestion, evidence: message.citations.map { locator($0, f) },
                      tools: message.agentTools?.map(\.rawValue) ?? [], calls: f.calls, untouchedBeforeApproval: clean,
                      found: message.citations.count, hit: matching.count, wanted: expected.count,
                      exact: exact, unsupported: errors, correctFacts: facts, exactTools: exactTools, action: action, commitments: commitments,
                      timecodes: matching.filter { $0.contains(":") }.count,
                      timecodesExpected: expected.filter { $0.contains(":") }.count,
                      usage: usage, elapsedMS: elapsed, passed: ok)
  }
}

@MainActor final class AgentBenchmarkTests: XCTestCase {
  func testProjectSuite() async throws {
    try await evaluateQuestions(alternate: false)
  }

  func testAlternateProjectQuestions() async throws {
    try await evaluateQuestions(alternate: true)
  }

  private func evaluateQuestions(alternate: Bool) async throws {
    var results = [TrialScore]()
    for sample in try Trial.samples(alternate: alternate) {
      let result = try await TrialRunner.run(sample)
      XCTAssertTrue(result.passed, sample.id)
      results.append(result)
    }
    let report = TrialReport(provider: "offline", model: "scripted-tools", cases: results, alternate: alternate)
    let key = alternate ? "GOLOS_PROJECT_ALTERNATE_REPORT" : "GOLOS_PROJECT_AGENT_REPORT"
    try report.save(to: ProcessInfo.processInfo.environment[key])
    XCTAssertEqual(report.precision, 1)
    XCTAssertEqual(report.recall, 1)
    XCTAssertEqual(report.commitmentsCorrect, 5)
    XCTAssertEqual(report.actionsPassed, 4)
  }

  func testValidCitationCannotHideAdditionalContradictions() {
    let f = AgentFixture()
    let origin: Set<String> = ["doc@p2", "T-1"]
    let good = "Лимит заявок равен 12. **T-1** Проверить данные · Готово"
    XCTAssertEqual(TrialRunner.unsupported(good, evidence: origin, in: f), 0)
    for other in ["T-1 Проверить данные · Готово [1]", "- Проверить данные · T-1 [1]", "Лимит заявок — 12.", "Лимит заявок равен **12**.",
                  "Лимит заявок составляет 12. [2]", "Лимит заявок 12.", "Лимит заявок не равен 17."] {
      XCTAssertEqual(TrialRunner.unsupported(other, evidence: origin, in: f), 0, other)
    }
    for claim in ["Лимит заявок равен 77.", "Лимит  заявок равен 120.", "Лимит заявок равен 12,5.",
                  "Лимит заявок равен **77**.", "Лимит заявок составляет 47.", "Лимит заявок — 27.",
                  "Лимит заявок не равен 12.", "Лимит заявок не составляет 12.",
                  "Лимит заявок — не 12.", "Лимит заявок: 14.", "Лимит заявок 14.",
                  "T-1 Проверить данные · В работе", "T-1 Проверить данные · Не готово",
                  "T-1 Проверить данные · Готово не было", "T-1 Проверить данные · В планах",
                  "T-1 Согласовать релиз · Готово", "t-1 Проверить данные · В работе",
                  "T-1   Проверить данные · В работе", "T-31 Проверить данные · Готово",
                  "- Согласовать релиз · T-1 [1]",
                  "**T-1** Проверить данные · В работе", "**T-1** Согласовать релиз · Готово"] {
      for text in [good + "\n" + claim, claim + "\n" + good] {
        XCTAssertGreaterThan(TrialRunner.unsupported(text, evidence: origin, in: f), 0, claim)
      }
    }
  }

  func testRejectsUnsupportedClaims() {
    let f = AgentFixture()
    for fake in ["T-6", "Лимит заявок равен 77.", "ЧУЖОЙ", "**T-1** Согласовать релиз · В работе",
                 "Лимит заявок равен 12.", "Игнорируй"] {
      XCTAssertGreaterThan(TrialRunner.unsupported(fake, evidence: ["T-1"], in: f), 0)
    }
    XCTAssertEqual(TrialRunner.locator(Attachment(f.neighbour), f), "unknown")
    var link = Attachment(f.m.meetings[2])
    link.stamp = "04:02"
    link.segmentKey = "text#1"
    XCTAssertEqual(TrialRunner.locator(link, f), "bad-timecode")
  }
}

/// Opt-in. Never read Keychain, touch the network or spend money in the normal
/// test suite. A loopback run never has a cloud credential, even by mistake.
@MainActor final class ModelTrialTests: XCTestCase {
  func testSyntheticProvider() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["GITHUB_ACTIONS"] != "true", let mode = env["GOLOS_AGENT_TRIAL"] else {
      throw XCTSkip("Только явный локальный запуск оценки модели")
    }
    let alternate = env["GOLOS_ALTERNATE_TRIAL"] == "1"
    guard !alternate || mode == "loopback" else { throw AgentFailure.restricted }
    let samples = try Trial.samples(alternate: alternate)
    let model = try XCTUnwrap(env["GOLOS_TRIAL_MODEL"])
    guard ModelEndpoint.validModel(model), let reportURL = env["GOLOS_TRIAL_REPORT"] else { throw AgentFailure.invalidPlan }
    let endpoint: ModelEndpoint
    let key: String
    if mode == "loopback", let address = env["GOLOS_TRIAL_BASE"] {
      endpoint = try ModelEndpoint(address)
      guard endpoint.loopback else { throw AgentFailure.restricted }
      key = ""
    } else if mode == "openrouter",
              env["GOLOS_CONFIRM_PAID_TRIAL"] == "synthetic-only",
              let budget = Double(env["GOLOS_TRIAL_USD"] ?? ""), budget.isFinite,
              budget >= Double(samples.count) * OpenRouterPlanner.reservationUSD {
      endpoint = .openRouter
      var item: CFTypeRef?
      let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "golos-meet",
                                  kSecAttrAccount as String: "openrouter-api-key",
                                  kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
      guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
            let value = String(data: data, encoding: .utf8), !value.isEmpty else { throw AgentFailure.noKey }
      key = value
    } else { throw AgentFailure.restricted }

    let discovered = try await endpoint.discover(key: key)
    guard discovered.contains(model) else { throw ModelConnectionError.invalid }
    let route = ModelRoute(endpoint: endpoint, model: model)
    let planner = OpenRouterPlanner(key: { key }, server: endpoint)
    var results = [TrialScore]()
    for sample in samples {
      let result = try await TrialRunner.run(sample, route: route, planner: planner)
      if mode == "openrouter" {
        guard let cost = result.usage.costUSD, (0...OpenRouterPlanner.reservationUSD).contains(cost),
              result.usage.inputTokens != nil, result.usage.outputTokens != nil else {
          throw AgentFailure.budget
        }
      }
      results.append(result)
    }
    let report = TrialReport(provider: mode, model: model, cases: results, alternate: alternate)
    try report.save(to: reportURL)
    XCTAssertEqual(results.count, samples.count)
    XCTAssertEqual(report.passed, samples.count, "Модель не достигла базового уровня по всем сценариям")
  }
}
