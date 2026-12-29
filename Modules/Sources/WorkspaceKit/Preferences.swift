import SwiftUI
import DictationKit

public enum PreferencePage: String, CaseIterable {
  case general = "Общие", appearance = "Внешний вид", notifications = "Уведомления", hotkeys = "Сочетания клавиш"
  case agent = "Агент", models = "Модели", automations = "Автоматизации"
  case voice = "Диктовка", microphone = "Микрофон", recording = "Запись встреч", dictionary = "Словарь"
  case connections = "Подключения", storage = "Хранилище", privacy = "Конфиденциальность"

  static let groups: [(title: String, pages: [Self])] = [
    ("Приложение", [.general, .appearance, .notifications, .hotkeys]),
    ("Искусственный интеллект", [.agent, .models, .automations]),
    ("Голос и звук", [.voice, .microphone, .recording, .dictionary]),
    ("Данные", [.connections, .storage, .privacy])
  ]

  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "sun.max"
    case .notifications: "bell"
    case .hotkeys: "keyboard"
    case .agent: "sparkles"
    case .automations: "automation"
    case .models: "cpu"
    case .voice: "waveform"
    case .microphone: "mic"
    case .recording: "record.circle"
    case .dictionary: "book"
    case .connections: "link"
    case .storage: "internaldrive"
    case .privacy: "lock"
    }
  }
}

struct Preferences: View {
  @Environment(Library.self) private var library
  @Environment(\.recordContent) var records
  @Environment(Model.self) var m
  @Environment(Layers.self) var layers
  var width: CGFloat
  var compact: Bool
  @State private var voiceTab = "Диктовка"
  private var page: PreferencePage { m.preference }
  var body: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        Button {
          if m.runOrigin != nil && page == .automations { library.returnFromInboxRun(m) }
          else { m.settings = false }
        } label: {
          GlyphLabel("Вернуться в приложение", systemImage: "arrow.left")
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).hover()
        }.padding(.horizontal, 8).padding(.top, 43)
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment: .leading, spacing: compact ? 0 : 2) {
              ForEach(PreferencePage.groups, id: \.title) { group in
                Text(group.title).font(.system(size: 13, weight: .medium)).foregroundStyle(UI.muted)
                  .padding(.leading, 8).padding(.top, compact ? 9 : 17).padding(.bottom, compact ? 3 : 5)
                ForEach(group.pages, id: \.self) { item in
                  Button { voiceTab = "Диктовка"; m.preference = item } label: {
                    GlyphLabel(item.rawValue, systemImage: item.symbol)
                      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
                      .frame(height: compact ? 28 : 31).contentShape(Rectangle()).hover(page == item)
                  }.id(item).accessibilityAddTraits(page == item ? .isSelected : [])
                }
              }
            }.padding(.horizontal, 8).padding(.bottom, compact ? 8 : 20)
          }.onAppear { proxy.scrollTo(page) }.onChange(of: page) { _, value in
            layers.dismiss()
            voiceTab = "Диктовка"
            proxy.scrollTo(value)
          }
        }
      }.frame(width: min(max(width, 244), 316)).background(UI.rail)
      Border()
      VStack(alignment: .leading, spacing: 0) {
        Text(page.rawValue).font(.system(size: 24)).tracking(-0.3)
          .padding(.horizontal, 56).padding(.top, 48).padding(.bottom, 20)
        if page == .voice {
          HStack(spacing: 5) {
            ForEach(["Диктовка", "История", "Статистика"], id: \.self) { tab in
              Button { voiceTab = tab } label: {
                Text(tab).padding(.horizontal, 12).frame(height: 29).hover(voiceTab == tab)
              }.accessibilityAddTraits(voiceTab == tab ? .isSelected : [])
            }
          }.padding(.horizontal, 56).padding(.bottom, 16)
        }
        content.id(page).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }.frame(maxWidth: 880).frame(maxWidth: .infinity)
    }
  }

  @ViewBuilder private var content: some View {
    @Bindable var m = m
    switch page {
    case .voice where voiceTab != "Диктовка":
      dictation(voiceTab == "История" ? "history" : "stats")
    case .hotkeys, .microphone, .dictionary:
      dictation(String(describing: page))
    default:
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          switch page {
          case .general:
            dictation("general")
            HStack {
              Text("Показывать открытые задачи под чатами проекта").font(.system(size: 15))
              Spacer()
              Toggle("Открытые задачи", isOn: $m.showTasks).labelsHidden().toggleStyle(.switch)
            }.padding(.horizontal, 17).padding(.vertical, 15)
              .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(UI.line))
          case .automations:
            AutomationPanel().id(m.uid)
          case .connections:
            ConstancePanel().id(m.uid)
          case .appearance:
            theme
          case .notifications:
            InboxPreferences()
            Text("Диктовка").font(.system(size: 16, weight: .semibold))
            dictation("notifications")
          case .voice: dictation("voice")
          case .agent:
            Text("По умолчанию Голос ищет на этом Mac. В меню «На Mac» выбери «Агент проекта», чтобы модель составила план по твоему вопросу. Голос покажет, что получит сервер, и попросит подтвердить изменения в проекте.")
              .foregroundStyle(UI.muted).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 18) {
              Button("Сервер, ключ и модель") { m.preference = .connections }
              Button("Разрешения проектов") { m.preference = .privacy }
            }.foregroundStyle(UI.blue)
            Rule()
            setting("Длина ответа", "Для новых вопросов в чате.", $m.length, ["Обычно", "Кратко"])
            setting("Область поиска", "Где искать, если к сообщению ничего не прикреплено.", Binding(get: { m.defaultScope }, set: { m.scope = $0 }),
                    ["Весь проект", "Только задачи"])
          default: EmptyView()
          }
          if [.agent, .models, .connections, .storage, .privacy, .recording].contains(page) {
            if let render = records.render {
              render(.preferences(page)).buttonStyle(.automatic)
            } else if page != .connections && page != .agent {
              Text("Этот раздел доступен в полной сборке приложения.").foregroundStyle(UI.muted)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 56).padding(.vertical, 8).padding(.bottom, 36)
      }
    }
  }

  private func dictation(_ section: String) -> some View {
    DictationPreferences(section: section) { title, value, choices, label in
      AnyView(WorkspaceChoice(title, selection: value, choices: choices, label: label))
    }.buttonStyle(.automatic)
  }

  private var theme: some View {
              HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                  Text("Цветовой режим").fontWeight(.medium)
                  Text("Системная тема повторяет настройки macOS.").font(.system(size: 13))
                    .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                ForEach(["Системная", "Светлая", "Тёмная"], id: \.self) { theme in
                  Button {
                    m.appearance = theme
                  } label: {
                    VStack(spacing: 6) {
                      WorkspaceThemeSwatch(theme: theme, selected: m.appearance == theme)
                      Text(theme).font(.system(size: 12.5)).foregroundStyle(UI.muted)
                    }
                  }
                  .accessibilityLabel(theme)
                  .accessibilityAddTraits(m.appearance == theme ? .isSelected : [])
                }
              }
  }
  func setting(_ title: String, _ note: String, _ selection: Binding<String>, _ options: [String])
    -> some View
  {
    HStack {
      VStack(alignment: .leading, spacing: 7) {
        Text(title).fontWeight(.medium)
        Text(note).foregroundStyle(UI.muted).font(.system(size: 13))
      }
      Spacer()
      Choice(title, options, value: selection) {
        Text(selection.wrappedValue).padding(.leading, 5).padding(.trailing, 4)
      }.fixedSize().overlay(RoundedRectangle(cornerRadius: 9).stroke(UI.line)).padding(.trailing, 1)
    }
  }
}


struct WorkspaceThemeSwatch: View {
  let theme: String
  let selected: Bool

  var body: some View {
    HStack(spacing: 0) {
      ForEach(0..<2, id: \.self) { half in
        let dark = theme == "Тёмная" || (theme == "Системная" && half == 1)
        HStack(spacing: 0) {
          if half == 0 {
            Rectangle().fill(Color.gray.opacity(0.22)).frame(width: 16)
          }
          VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<4, id: \.self) { j in
              Capsule().fill(j == 1 ? Color.blue : Color.gray.opacity(0.32))
                .frame(height: 2)
                .padding(.trailing, j % 2 == 0 ? 6 : 0)
            }
          }.padding(4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dark ? GolosPalette.dark.content : GolosPalette.light.content)
      }
    }.frame(width: 74, height: 51).clipShape(RoundedRectangle(cornerRadius: 7))
      .overlay(
        RoundedRectangle(cornerRadius: 7).strokeBorder(
          selected ? UI.blue : UI.line, lineWidth: selected ? 2 : 1))
  }
}
