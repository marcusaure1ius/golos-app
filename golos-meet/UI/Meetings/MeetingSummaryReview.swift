import SwiftUI

struct MeetingSummaryReview: View {
    let meetingID: String
    let name: String
    let folder: URL
    let replacing: Bool
    let onReady: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @EnvironmentObject private var projects: ProjectLibrary
    @EnvironmentObject private var processor: MeetingProcessor
    @State private var request: MeetingSummaryConsent?
    @State private var granted = Set<UUID>()
    @State private var sending = false
    @State private var policyEditor = false
    @State private var expanded = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Конспект встречи").font(.system(size: 20, weight: .medium))
            Text(name).font(.system(size: 15, weight: .medium)).lineLimit(2)
            if let request {
                review(request)
            } else if failure == nil {
                ProgressView("Проверяю разрешения…").padding(.vertical, 12)
            }
            if let failure {
                Text(failure).foregroundStyle(p.ink).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Закрыть") { dismiss() }.buttonStyle(GhostButton()).disabled(sending)
                Spacer()
                if let request, !request.blocked {
                    Button(sending ? "Готовлю конспект…" : "Отправить в OpenRouter") { submit(request) }
                        .buttonStyle(PrimaryButton())
                        .disabled(sending || granted != request.required)
                        .opacity(sending || granted != request.required ? 0.46 : 1)
                } else if failure != nil {
                    Button("Проверить снова") { Task { await prepare() } }.buttonStyle(PrimaryButton())
                }
            }
        }
        .font(.system(size: 13.5)).foregroundStyle(p.ink)
        .padding(22).frame(width: 540).background(p.content)
        .interactiveDismissDisabled(sending)
        .task(id: meetingID) { await prepare() }
    }

    @ViewBuilder private func review(_ context: MeetingSummaryConsent) -> some View {
        if context.owners.isEmpty {
            Text(MeetingSummaryIssue.unassigned.localizedDescription).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Для заголовка, конспекта и поручений модель получит текст всех реплик с обозначениями участников. Аудио останется на Mac.")
                .foregroundStyle(p.ink.opacity(0.76)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Text(context.model).foregroundStyle(p.ink.opacity(0.76)).lineLimit(1)
            if replacing {
                Text("Новый конспект заменит текущий. Отметки у поручений сбросятся.").fixedSize(horizontal: false, vertical: true)
            }
            Button {
                expanded.toggle()
            } label: {
                Label(expanded ? "Скрыть текст" : "Показать текст", systemImage: expanded ? "chevron.up" : "chevron.down")
            }.buttonStyle(GhostButton())
            if expanded {
                ScrollView {
                    Text(verbatim: InsightsPrompt.dialog(from: context.transcript))
                        .lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 105)
            }
            Divider()
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(context.owners) { owner in
                        let title = projects.project(owner.id) == nil ? owner.name : projects.displayName(for: owner.id)
                        if !context.blocked, context.required.contains(owner.id) {
                            Toggle("Разрешить один раз · " + title, isOn: Binding(
                                get: { granted.contains(owner.id) },
                                set: { if $0 { granted.insert(owner.id) } else { granted.remove(owner.id) } }
                            )).toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading).disabled(sending)
                        } else {
                            HStack {
                                Text(title).lineLimit(2)
                                Spacer()
                                Text(owner.cloudPolicy.questionLabel).foregroundStyle(p.ink.opacity(0.78)).lineLimit(2)
                            }
                        }
                    }
                }
            }.frame(height: min(CGFloat(context.owners.count * 36), 110))
            if !context.checkpoint.assignedManually && !context.blocked {
                Text("Проекты выбраны автоматически. Проверь их и подтверди отправку только для этой встречи.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if context.blocked {
                Text(MeetingSummaryIssue.blocked.localizedDescription).foregroundStyle(p.ink.opacity(0.8))
                Button("Разрешения проектов") { policyEditor = true }.buttonStyle(GhostButton())
                    .sheet(isPresented: $policyEditor, onDismiss: { Task { await prepare() } }) {
                        let denied = context.owners.filter { $0.cloudPolicy == .localOnly }.map(\.id)
                        ProjectCloudSettings(projectIDs: Set(denied), initialID: denied.first)
                    }
            }
        }
    }

    private func prepare() async {
        request = nil
        granted.removeAll()
        failure = nil
        do {
            request = try await MeetingSummaryConsent.prepare(id: meetingID, folder: folder, store: projects.store,
                                                              configured: { UISettings.shared.generationModel.rawValue })
        } catch {
            failure = (error as? MeetingSummaryIssue)?.localizedDescription ?? MeetingSummaryIssue.missing.localizedDescription
        }
    }

    private func submit(_ context: MeetingSummaryConsent) {
        guard !sending, !context.blocked, granted == context.required else { return }
        sending = true
        let approvals = granted
        Task {
            defer { sending = false }
            do {
                try await processor.submitSummary(context, approvals: approvals, client: QuestionOpenRouterClient())
                onReady()
                dismiss()
            } catch {
                request = nil
                failure = (error as? MeetingSummaryIssue)?.localizedDescription ?? MeetingSummaryIssue.provider.localizedDescription
            }
        }
    }
}
