import SwiftUI

extension Model {
  func openConstance() {
    search = false
    preference = .connections
    showSync = true
    settings = true
  }
}

struct ConstanceStatus: View {
  @Environment(Model.self) private var m
  let board: ConstanceReplica

  private var summary: String {
    if m.synchronizing { return "Идёт сверка…" }
    if m.syncError != nil {
      let label = board.periodic ? "Ошибка сверки" : "Ошибка · автосверка выключена"
      return ([label] + board.activity).joined(separator: "  ·  ")
    }
    guard let changes = try? board.reviews(for: m.work) else { return "Проверь параметры задач" }
    let conflicts = changes.filter { $0.reason == .conflict || $0.reason == .remoteRemoval }.count
    var labels = [String]()
    if conflicts > 0 { labels.append("Проверить версии · \(conflicts)") }
    labels.append(contentsOf: board.activity)
    labels.append(board.periodic ? "Каждые 5 минут" : "Сверка вручную")
    return labels.joined(separator: "  ·  ")
  }

  var body: some View {
    Button { m.openConstance() } label: {
      HStack(spacing: 8) {
        Glyph("arrow.triangle.2.circlepath", 15)
        Text("Constance").fontWeight(.medium)
        Text(summary).foregroundStyle(m.syncError == nil ? UI.muted : UI.danger)
          .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 2)
        Glyph("chevron.right", 12).foregroundStyle(UI.muted)
      }.font(.system(size: 13)).padding(8).hover().padding(.horizontal, -8)
    }.buttonStyle(Press()).tip("Открыть сверку с Constance").accessibilityIdentifier("tasks.constance")
  }
}

struct ConstancePanel: View {
  @Environment(Model.self) var m
  @State private var address = ""
  @State private var key = ""
  @State private var choices: [ConstanceEnvironment] = []
  @State private var board: ConstanceBoard?
  @State private var mapping = ConstanceMap([])
  @State private var verifying = false
  @State private var attempt = UUID()
  @State private var credentials = false
  @State private var disconnecting = false
  @State private var selected: ConstanceReplica.Review?
  @State private var page = 0
  @State private var shownLocal: Int?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Glyph("arrow.triangle.2.circlepath", 19)
        VStack(alignment: .leading, spacing: 4) {
          Text("Constance").font(.system(size: 16, weight: .semibold))
          Text(summary).foregroundStyle(UI.muted).lineLimit(2)
        }
        Spacer(minLength: 5)
        if !m.demo {
          Button(m.showSync ? "Свернуть" : m.constance == nil ? "Подключить" : "Управлять") {
            withAnimation(.easeOut(duration: 0.15)) { m.showSync.toggle() }
            if !m.showSync { reset() }
          }.buttonStyle(Pill()).accessibilityIdentifier("constance.toggle")
        }
      }
      if m.showSync && !m.demo {
        Rule()
        if m.knowledge?.constance == nil || !m.canSync {
          Text("Проект или Связка ключей сейчас недоступны. Открой проект на этом Mac и повтори попытку.").foregroundStyle(UI.muted)
        } else {
          if let text = m.syncError { Text(text).foregroundStyle(UI.danger).textSelection(.enabled) }
          else if let text = m.syncMessage { Text(text).foregroundStyle(UI.muted) }
          if verifying || m.synchronizing {
            HStack { ProgressView().controlSize(.small); Text("Проверяю доску…").foregroundStyle(UI.muted) }
          }
          if let replica = m.constance { connected(replica) } else { setup }
        }
      }
    }.font(.system(size: 13.5)).lineSpacing(2).frame(maxWidth: .infinity, alignment: .leading)
      .padding(16).overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(UI.line))
      .onDisappear { reset(); m.showSync = false }
  }

  private var summary: String {
    if m.demo { return "Открой свой проект, чтобы подключить доску задач." }
    if let link = m.constance { return m.name + "  ↔  " + link.config.environment.name }
    return "Синхронизация задач проекта «" + m.name + "» с одной доской."
  }

  private func reset() {
    attempt = UUID()
    key = ""
    board = nil
    choices = []
    verifying = false
    credentials = false
    disconnecting = false
    selected = nil
    page = 0
    shownLocal = nil
  }

  private func report(_ error: Error) {
    m.syncError = (error as? ConstanceProblem ?? .unavailable).localizedDescription
  }

  private func check(_ action: @escaping @MainActor (ConstanceMCP) async throws -> Void) {
    let ticket = UUID()
    attempt = ticket
    m.syncError = nil
    m.syncMessage = nil
    verifying = true
    Task {
      defer { if attempt == ticket { verifying = false } }
      do {
        let api = try ConstanceMCP(endpoint: ConstanceEndpoint(address), key: key)
        guard attempt == ticket else { return }
        try await action(api)
      } catch { if attempt == ticket { report(error) } }
    }
  }

  private func display(_ env: ConstanceEnvironment) -> String {
    choices.filter { $0.name == env.name }.count > 1 ? env.name + " · " + env.id.uuidString.suffix(6) : env.name
  }

  private var setup: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Голос прочитает названия доступных досок и задачи выбранной доски, включая архив. Для отправки каждой правки потребуется твоё подтверждение.")
        .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      Text("Адрес Constance").fontWeight(.medium)
      TextField("https://…", text: $address).entry().disabled(verifying).accessibilityIdentifier("constance.address")
        .onChange(of: address) { _,_ in key = ""; choices = []; board = nil }
      Text("Ключ API").fontWeight(.medium)
      SecureField("Сохранится в Связке ключей после подключения", text: $key).entry().disabled(verifying)
        .accessibilityIdentifier("constance.secret")
        .onChange(of: key) { _,_ in choices = []; board = nil }
      if choices.isEmpty {
        Button("Найти доски") {
          check { api in
            let ticket = attempt
            let result = try await api.environments()
            guard ticket == attempt else { return }
            choices = result
            if choices.isEmpty { m.syncMessage = "У этого ключа нет доступных досок." }
          }
        }.buttonStyle(Pill(primary: true)).disabled(verifying || address.clean.isEmpty || key.clean.isEmpty)
      } else {
        HStack {
          Text("Доска").fontWeight(.medium)
          Spacer()
          Popup("Выбрать доску", width: 275) {
            HStack { Text(board.map { display($0.environment) } ?? "Выбери доску").lineLimit(1); Glyph("chevron.down", 11) }
              .padding(.horizontal, 12).frame(height: 30).background(UI.faint, in: Capsule())
          } items: {
            ScrollView {
              LazyVStack(spacing: 1) {
                ForEach(choices) { option in
                  OptionRow("", display(option), option.id == board?.environment.id ? "✓" : "") {
                    board = nil
                    check { api in
                      let ticket = attempt
                      let preview = try await api.board(option.id)
                      guard ticket == attempt else { return }
                      board = preview
                      mapping = .init(preview.columns)
                    }
                  }
                }
              }.padding(.trailing, 6)
            }.frame(height: CGFloat(min(8, choices.count)) * 33)
          }.disabled(verifying)
        }
        if let board { mapEditor(board) }
      }
    }
  }

  private func mapEditor(_ board: ConstanceBoard) -> some View {
    let columns = board.columns.sorted { $0.position < $1.position }
    return VStack(alignment: .leading, spacing: 12) {
      Rule()
      Text("Колонки и статусы").font(.system(size: 14, weight: .medium))
      ForEach(columns) { column in
        HStack {
          Text(column.title).lineLimit(2)
          Spacer()
          if column.id == columns.last?.id {
            Text(Stage.done.rawValue).foregroundStyle(UI.muted).padding(.horizontal, 10)
          } else {
            WorkspaceChoice("Статус для «\(column.title)»", selection: Binding(
              get: { mapping.inbound[column.id] ?? .planned }, set: { mapping.assign(column.id, stage: $0) }),
              choices: [Stage.planned, Stage.doing], width: 180) { $0.rawValue }
          }
        }
      }
      ForEach(Stage.allCases, id: \.self) { stage in
        let options = columns.filter { mapping.inbound[$0.id] == stage }
        if options.count > 1, let target = mapping.outbound[stage] {
          HStack {
            Text("Куда отправлять «\(stage.rawValue)»")
            Spacer()
            WorkspaceChoice("Колонка для «\(stage.rawValue)»",
                            selection: Binding(get: { target }, set: { mapping.outbound[stage] = $0 }),
                            choices: options.map(\.id)) { id in options.first { $0.id == id }?.title ?? "" }
          }
        }
        if options.isEmpty { Text("Статус «\(stage.rawValue)» останется только на этом Mac.").foregroundStyle(UI.muted) }
      }
      Text("В проект «\(m.name)» попадут задачи с доски «\(display(board.environment))» · \(board.tasks.count). Связи, подзадачи и материалы Голоса остаются на Mac.")
        .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      Button("Подключить и импортировать") {
        do {
          let config = ConstanceConfig(project: m.uid, endpoint: try ConstanceEndpoint(address),
                                       environment: board.environment, mapping: mapping)
          try m.connectBoard(config, board: board, key: key)
          m.syncMessage = "Доска подключена"
          m.syncError = nil
          reset()
        } catch { report(error) }
      }.buttonStyle(Pill(primary: true)).disabled(verifying || (try? mapping.check(columns)) == nil)
        .accessibilityIdentifier("constance.connect")
    }
  }

  @ViewBuilder private func connected(_ replica: ConstanceReplica) -> some View {
    let config = replica.config
    VStack(alignment: .leading, spacing: 6) {
      Text((config.endpoint.url.host ?? "") + " · " + String(config.environment.id.uuidString.suffix(6))).fontWeight(.medium)
      if let date = replica.refreshed {
        Text((["Сверка " + date.formatted(date: .abbreviated, time: .shortened)] + replica.activity)
          .joined(separator: "  ·  ")).foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      }
      Text(replica.columns.compactMap { c in config.mapping.inbound[c.id].map { c.title + " → " + $0.rawValue } }
        .joined(separator: "  ·  ")).foregroundStyle(UI.muted)
    }
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 3) {
        Text("Сверять каждые 5 минут").fontWeight(.medium)
        Text("Пока Голос открыт. Отправка только после подтверждения.").foregroundStyle(UI.muted)
      }
      Spacer()
      Toggle("Сверять автоматически", isOn: Binding(get: { m.constance?.periodic == true },
                                                     set: { m.constance?.periodic = $0 }))
        .labelsHidden().toggleStyle(.switch)
    }
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 9) { actions }
      VStack(alignment: .leading, spacing: 8) { actions }
    }
    if disconnecting {
      Text("Ключ будет удалён, отправка правок остановится. Задачи останутся на Mac и на доске.").foregroundStyle(UI.muted)
      HStack {
        Button("Оставить") { disconnecting = false }.buttonStyle(Pill())
        Button("Отключить доску") {
          do { try m.disconnectBoard(); reset() } catch { report(error) }
        }.buttonStyle(Pill(danger: true))
      }
    } else if credentials {
      SecureField("Новый ключ API", text: $key).entry()
      Button("Проверить и заменить") {
        Task {
          do {
            try await m.updateBoardKey(key, checked: config)
            key = ""
            credentials = false
            m.syncError = nil
            m.syncMessage = "Ключ обновлён"
          } catch { report(error) }
        }
      }.buttonStyle(Pill(primary: true)).disabled(key.clean.isEmpty || m.synchronizing)
    } else if let item = selected {
      ConstanceReviewView(item: item, close: { selected = nil }).id(item.id)
    } else if let reviews = try? replica.reviews(for: m.work) {
      let local = m.work.filter { replica.ignored.contains($0.id) }
      if !local.isEmpty {
        let localLimit = shownLocal ?? (reviews.isEmpty ? 10 : 0)
        Rule()
        Button {
          shownLocal = localLimit == 0 ? 10 : 0
        } label: {
          HStack {
            Text("Только на Mac · " + String(local.count)).fontWeight(.medium)
            Glyph(localLimit == 0 ? "chevron.right" : "chevron.down", 12).foregroundStyle(UI.muted)
          }.padding(6).hover().padding(.leading, -6)
        }.buttonStyle(Press()).accessibilityIdentifier("constance.local")
        if localLimit > 0 {
          if replica.unassigned?.isEmpty == false && local.contains(where: { replica.records[$0.id]?.needsIdentification == true }) {
            Text("На доске есть возможные совпадения. Верни задачу к сверке, чтобы сравнить карточки.")
              .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
          }
          Text("Эти задачи исключены из сверки. После возврата отправку правок нужно подтвердить отдельно.")
            .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
          ForEach(local.prefix(localLimit)) { task in
            HStack(spacing: 12) {
              Text(task.code + " · " + task.name).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
              Button("Вернуть к сверке") {
                do { try m.resumeBoardTask(task, on: config); page = 0 }
                catch { report(error) }
              }.buttonStyle(Pill()).disabled(m.synchronizing).accessibilityIdentifier("constance.resume.\(task.id)")
            }
          }
          if local.count > localLimit { Button("Показать ещё") { shownLocal = localLimit + 10 }.buttonStyle(Pill()) }
        }
      }
      if !reviews.isEmpty {
        Rule()
        Text("Изменения · \(reviews.count)").fontWeight(.medium)
        let current = min(page, (reviews.count - 1) / 10)
        ForEach(Array(reviews.dropFirst(current * 10).prefix(10))) { row in
          Button {
            selected = row
            m.syncError = nil
          } label: {
            HStack(spacing: 10) {
              VStack(alignment: .leading, spacing: 3) {
                Text(row.local?.title ?? row.peer?.title ?? row.record?.intent?.wanted?.title ?? "Задача").lineLimit(1)
                Text(row.code + " · " + row.status).font(.system(size: 12.5)).foregroundStyle(UI.muted)
              }
              Spacer()
              Glyph("chevron.right", 13).foregroundStyle(UI.muted)
            }.padding(.horizontal, 8).padding(.vertical, 7).hover().padding(.horizontal, -8)
          }.buttonStyle(Press()).accessibilityIdentifier("constance.review.\(row.id)")
        }
        HStack {
          if current > 0 { Button("Назад") { page = current - 1 }.buttonStyle(Pill()) }
          if reviews.count > current * 10 + 10 { Button("Дальше") { page = current + 1 }.buttonStyle(Pill()) }
        }
      } else if replica.unassigned?.isEmpty == false && local.isEmpty {
        Text("На доске остались новые карточки. Нажми «Сверить», чтобы получить их.").foregroundStyle(UI.muted)
      } else if local.isEmpty && m.syncError == nil && !m.synchronizing { Text("Все задачи сверены").foregroundStyle(UI.muted) }
    } else { Text("Не удалось проверить изменения. Проверь срок и название задачи.").foregroundStyle(UI.danger) }
    Text("«Сверить» получает задачи и повторяет только подтверждённые отправки. Новый ключ можно указать здесь. Чтобы сменить доску или колонки, отключи её и подключи заново.")
      .foregroundStyle(UI.muted).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var actions: some View {
    Button { selected = nil; page = 0; Task { await m.syncNow() } } label: {
      GlyphLabel("Сверить", systemImage: "arrow.clockwise")
    }.buttonStyle(Pill(primary: true)).disabled(m.synchronizing)
    Button(credentials ? "Отмена" : "Заменить ключ") {
      credentials.toggle()
      key = ""
      disconnecting = false
    }.buttonStyle(Pill()).disabled(m.synchronizing)
    Button("Отключить") { credentials = false; disconnecting = true }.buttonStyle(Pill()).disabled(m.synchronizing)
  }
}

extension ConstanceReplica.Review {
  var previewActionTitle: String {
    if local == nil { return "Проверить удаление" }
    return reason == .conflict ? "Проверить отправку из «Голоса»" : "Проверить отправку"
  }

  var outgoingPreview: (message: String, description: String?)? {
    guard let local else { return nil }
    let board = "На доске «\(config.environment.name)»"
    let message: String
    switch local.write(to: peer) {
    case .move:
      return ("\(board) изменится только статус карточки. Новый статус — «\(local.stage.rawValue)».", nil)
    case .create:
      let deadline = local.plannedDate == nil ? "без срока" : "со сроком до \(local.localDate)"
      message = "\(board) появится новая карточка \(deadline). Голос передаст название, статус и описание с меткой для защиты от дублей."
    case .edit:
      message = "\(board) Голос обновит название, срок и описание карточки."
    case .editAndMove:
      message = "\(board) Голос обновит название, срок, описание и статус карточки."
    }
    let description = local.description(marker: record?.remote?.metadata.marker)
    let assignee = local.assignee == ConstanceFields.unassigned ? "" : " Исполнитель указан в описании."
    return (message + assignee, description.isEmpty ? nil : description)
  }
}

struct ConstanceReviewView: View {
  /// A preview is tied to the precise pair of revisions the user compared.
  /// Opening it checks access and never queues a write.
  struct Confirmation {
    let item: ConstanceReplica.Review
    let grant: ConstanceGrant?

    @MainActor init(_ item: ConstanceReplica.Review, in model: Model) async throws {
      let grant = try await model.boardGrant(item.id)
      guard !model.synchronizing, try model.constance?.review(item.id, work: model.work) == item else {
        throw ConstanceProblem.changed
      }
      self.item = item
      self.grant = grant
    }
  }

  @Environment(Model.self) var m
  let item: ConstanceReplica.Review
  let close: () -> Void
  @State private var removal: Model.BoardRemoval?
  @State private var confirmation: Confirmation?
  @State private var checking = false

  init(item: ConstanceReplica.Review, confirmation: Confirmation? = nil, close: @escaping () -> Void) {
    self.item = item
    _confirmation = State(initialValue: confirmation)
    self.close = close
  }

  var body: some View {
    let queued = item.record?.intent != nil
    let sending = item.local != nil
    VStack(alignment: .leading, spacing: 12) {
      Rule()
      HStack {
        Text(item.code + " · " + item.status).font(.system(size: 15, weight: .medium))
        Spacer()
        Button("К списку", action: close).buttonStyle(Pill())
      }
      value("Голос", item.local)
      if item.record?.intent?.phase != .creating || item.peer != nil { value("Constance", item.peer) }
      if queued {
        if item.record?.intent?.phase == .creating {
          if item.record?.intent?.receipt == nil, let cards = item.matches, !cards.isEmpty {
            Text("Отправка приостановлена, чтобы не создать дубль. Сравни задачу с карточками на доске. Связь сохранится только на этом Mac.").foregroundStyle(UI.muted)
            if !item.otherMatches.isEmpty {
              Text("Проверь также другие задачи без подтверждения. Добавь карточку отдельно, только если она не относится ни к одной из них.")
                .foregroundStyle(UI.muted)
              ForEach(item.otherMatches) { candidate in
                VStack(alignment: .leading, spacing: 3) {
                  Text(candidate.code + " · " + (candidate.title ?? "Удалена на Mac"))
                  if let previous = candidate.approvedTitle, previous != candidate.title {
                    Text("При отправке · " + previous).foregroundStyle(UI.muted)
                  }
                }
              }
            }
            ForEach(cards) { card in
              if let fields = try? card.value(item.config.mapping) {
                value("Constance · " + String(card.id.uuidString.prefix(8)), fields)
                Button("Связать с этой карточкой") {
                  do { try m.linkBoardCard(card, to: item); close() }
                  catch { m.syncError = error.localizedDescription }
                }.buttonStyle(Pill()).disabled(m.synchronizing)
                if item.record?.intent?.heldBeforePost != true {
                  Button("Добавить как отдельную задачу") {
                    do { try m.importSeparateCard(card, for: item); close() }
                    catch { m.syncError = error.localizedDescription }
                  }.buttonStyle(Pill()).disabled(m.synchronizing)
                }
              }
            }
          } else {
            Text("Чтобы не создать дубль, Голос остановил отправку. Нажми «Сверить» или оставь задачу на Mac.").foregroundStyle(UI.muted)
          }
          if item.record?.intent?.heldBeforePost == true {
            Text("Если совпадений нет, Голос ещё раз сверит доску. Для отправки понадобится новое подтверждение.")
              .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
            Button(checking ? "Сверяю доску…" : "Совпадений нет") {
              checking = true
              Task {
                defer { checking = false }
                do {
                  try await m.rejectBoardMatches(item, using: m.boardAPI())
                  close()
                } catch { m.syncError = (error as? ConstanceProblem ?? .unavailable).localizedDescription }
              }
            }.buttonStyle(Pill(primary: true)).disabled(checking || m.synchronizing)
              .accessibilityIdentifier("constance.no-match")
          }
          Text("Если оставить задачу на Mac, она не будет участвовать в сверке. Вернуть её можно в разделе «Только на Mac».")
            .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
          Button("Оставить на Mac") { resolve(true) }.buttonStyle(Pill())
        } else {
          Button("Снять с отправки") { resolve(false) }.buttonStyle(Pill())
        }
      } else if let removal {
        Text("Удалить задачу \(removal.task.code) «\(removal.task.name)» на этом Mac?").fontWeight(.semibold)
        Text("Подзадачи тоже будут удалены (\(removal.task.parts.count)). Из других задач и черновиков исчезнут ссылки на эту карточку (\(removal.affected)). Отменить удаление нельзя.")
          .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
        HStack {
          Button("Отмена") { self.removal = nil }.buttonStyle(Pill())
          Button("Удалить задачу") {
            do { try m.resolveBoardChange(item, keepingLocal: false, confirming: removal); close() }
            catch { self.removal = nil; m.syncError = error.localizedDescription }
          }.buttonStyle(Pill(danger: true)).accessibilityIdentifier("constance.delete.confirm")
        }
      } else if let confirmation, confirmation.item == item {
        if let preview = item.outgoingPreview {
          Text(preview.message).foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
          if let grant = confirmation.grant {
            Text("Материалы проектов · " + grant.owners.joined(separator: ", ")).foregroundStyle(UI.muted)
          }
          if let description = preview.description {
            VStack(alignment: .leading, spacing: 4) {
              Text("Описание для Constance").font(.system(size: 12, weight: .medium)).foregroundStyle(UI.muted)
              Text(description).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
          }
          if item.reason == .conflict { Text("Правка заменит версию на доске.").foregroundStyle(UI.danger) }
        } else {
          Text("Карточка и её подзадачи будут удалены из Constance. Это действие нельзя отменить.").foregroundStyle(UI.danger)
        }
        HStack {
          Button("Отмена") { self.confirmation = nil }.buttonStyle(Pill())
          Button(sending ? "Подтвердить отправку" : "Удалить из Constance") {
            do {
              try m.approveBoardChange(item, grant: confirmation.grant)
              close()
              Task { await m.syncNow() }
            } catch { m.syncError = error.localizedDescription }
          }.buttonStyle(Pill(primary: sending, danger: !sending))
            .accessibilityIdentifier("constance.confirm")
        }
      } else {
        if let status = item.local?.stage, item.config.mapping.outbound[status] == nil {
          Text("Для «\(status.rawValue)» нет колонки. Проверь настройки доски.").foregroundStyle(UI.muted)
        } else {
          Button(checking ? "Проверяю доступ…" : item.previewActionTitle) {
            checking = true
            m.syncError = nil
            Task {
              defer { checking = false }
              do {
                confirmation = try await Confirmation(item, in: m)
              } catch { m.syncError = (error as? ConstanceProblem ?? .restricted).localizedDescription }
            }
          }.buttonStyle(Pill(primary: true)).disabled(checking)
            .accessibilityIdentifier("constance.review.preview")
        }
        if item.peer != nil {
          Button(item.local == nil ? "Вернуть на Mac" : "Принять версию Constance") { resolve(false) }.buttonStyle(Pill())
        } else if item.reason == .remoteRemoval {
          Text("Локальную задачу можно вернуть к сверке в разделе «Только на Mac».")
            .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
          Button("Оставить только на Mac") { resolve(true) }.buttonStyle(Pill())
          Button("Удалить и на Mac…") {
            do { removal = try m.previewBoardRemoval(item) }
            catch { m.syncError = error.localizedDescription }
          }.buttonStyle(Pill(danger: true)).accessibilityIdentifier("constance.delete.preview")
        }
      }
    }.disabled(m.synchronizing)
  }

  @ViewBuilder private func value(_ label: String, _ fields: ConstanceFields?) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UI.muted)
      if let fields {
        Text(fields.title).fontWeight(.medium)
        Text([fields.stage.rawValue, fields.assignee, fields.localDate].joined(separator: " · ")).foregroundStyle(UI.muted)
        if !fields.note.isEmpty { Text(fields.note).textSelection(.enabled) }
      } else { Text("Нет задачи").foregroundStyle(UI.muted) }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(11).background(UI.faint, in: RoundedRectangle(cornerRadius: 10))
  }

  private func resolve(_ local: Bool) {
    do { try m.resolveBoardChange(item, keepingLocal: local); close() }
    catch { m.syncError = error.localizedDescription }
  }
}
