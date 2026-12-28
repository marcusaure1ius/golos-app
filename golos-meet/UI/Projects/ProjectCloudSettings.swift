import SwiftUI

struct ProjectCloudSettings: View {
    let projectIDs: Set<UUID>
    let initialID: UUID?
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var selectedID: UUID?
    @State private var policy: ProjectCloudPolicy = .localOnly
    @State private var saving = false
    @State private var message: String?

    private var owners: [KnowledgeProject] { projects.projects.filter { projectIDs.contains($0.id) } }
    @State private var hovered: ProjectCloudPolicy?
    private var canSave: Bool {
        guard !saving, projects.isReady, let owner = owners.first(where: { $0.id == selectedID }) else { return false }
        return owner.cloudPolicy != policy
    }

    static func selection(_ initial: UUID?, ids: [UUID]) -> UUID? {
        if let initial { return ids.contains(initial) ? initial : nil }
        return ids.count == 1 ? ids[0] : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Доступ к моделям").font(.system(size: 20, weight: .medium))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                        .frame(width: 26, height: 26).contentShape(Circle())
                }.buttonStyle(.plain).accessibilityLabel("Закрыть").disabled(saving)
            }
            if owners.count == 1, let id = selectedID, owners[0].id == id {
                Label(projects.displayName(for: id), systemImage: "folder")
                    .font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            } else if owners.isEmpty {
                Text("Проект недоступен. Проверь список проектов.").foregroundStyle(p.muted)
            } else {
                Menu {
                    ForEach(owners) { project in
                        Button(projects.displayName(for: project.id)) {
                            selectedID = project.id
                            loadPolicy()
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder")
                        Text(selectedID.map { projects.displayName(for: $0) } ?? "Выбрать проект")
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 12))
                    }.padding(11).background(p.cardSel, in: RoundedRectangle(cornerRadius: 12))
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).disabled(saving)
            }
            Text("Эти правила действуют для всех серверов чата, включая локальный. Для фоновой обработки используется OpenRouter.")
                .font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.74)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(ProjectCloudPolicy.allCases, id: \.self) { value in
                    let checked = value == policy && selectedID != nil
                    Button {
                        policy = value
                        message = nil
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16)).foregroundStyle(checked ? p.ink : p.muted)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(value.questionLabel).font(.system(size: 14, weight: .medium))
                                Text(value.explanation).font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.72))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }.multilineTextAlignment(.leading).padding(11).contentShape(Rectangle())
                            .background(hovered == value ? p.selection : (checked ? p.cardSel : .clear),
                                        in: RoundedRectangle(cornerRadius: 12))
                    }
                    .onHover { if $0 { hovered = value } else if hovered == value { hovered = nil } }
                    .buttonStyle(.plain).accessibilityLabel(value.questionLabel)
                    .accessibilityValue(checked ? "Выбрано" : "Не выбрано")
                    .disabled(saving || selectedID == nil)
                }
            }
            Text(message ?? "Если источник общий, нужны разрешения всех его проектов. Настройки остальных проектов сохранятся.")
                .font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.74)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Готово") { dismiss() }.buttonStyle(GhostButton()).disabled(saving)
                Spacer()
                Button(saving ? "Сохраняю…" : "Сохранить режим") { save() }.buttonStyle(PrimaryButton())
                    .disabled(!canSave).opacity(canSave ? 1 : 0.45)
            }
        }.padding(22).frame(width: 510).foregroundStyle(p.ink).background(p.content)
            .interactiveDismissDisabled(saving)
            .task {
                await projects.reload()
                selectedID = Self.selection(initialID, ids: owners.map(\.id))
                loadPolicy()
            }
    }
    private func loadPolicy() { policy = owners.first { $0.id == selectedID }?.cloudPolicy ?? .localOnly; message = nil }
    private func save() {
        guard canSave, let selectedID else { return }; saving = true
        Task {
            do {
                try await projects.setCloudPolicy(policy, for: selectedID)
                message = "Режим сохранён. В чате можно проверить материалы перед отправкой."
            } catch { message = "Не удалось сохранить режим. Обновите проекты и повторите действие." }
            saving = false
        }
    }
}

/// Пользовательские названия политик облака (экран «Вопросы» удалён — #113/#123;
/// метка используется настройками разрешений, панелью памяти и чатом Агента).
extension ProjectCloudPolicy {
    var explanation: String {
        switch self {
        case .localOnly: "Вопросы и материалы проекта остаются на этом Mac."
        case .askEveryTime: "Каждый запрос с вопросом или материалами требует отдельного согласия."
        case .allowSelectedContext: "Голос сможет использовать выбранные материалы для ответов и памяти проекта. Перед отправкой вопроса в чате ты увидишь его содержимое."
        }
    }

    var questionLabel: String {
        switch self {
        case .localOnly: "Только на этом Mac"
        case .askEveryTime: "Спрашивать каждый раз"
        case .allowSelectedContext: "Разрешать выбранный контекст"
        }
    }
}
