import SwiftUI
import WorkspaceKit

/// Selecting an editor never routes a chat to it. Activation is explicit, even
/// if the server only advertised one model. Discovery carries no user context.
struct ChatConnectionPanel: View {
    @ObservedObject var settings: UISettings
    @Environment(\.palette) private var p
    @State private var server = ModelEndpoint.openRouter
    @State private var adding = false
    @State private var address = ""
    @State private var draft = ""
    @State private var saved = false
    @State private var failure: String?
    @State private var confirmRemoval = false
    @State private var fetching: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var names: [String] = []
    @State private var catalogRefreshed = false
    @State private var model = ""
    @State private var manual = false
    @State private var filter = ""
    @State private var attempted = false

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selection: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [String] { filter.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(filter) } }
    private var isActive: Bool { server == settings.chatRoute.endpoint && selection == settings.chatRoute.model }
    private var buttonText: String {
        if adding || !trimmed.isEmpty { return "Сохранить и найти модели" }
        return "Обновить список моделей"
    }
    private var canQuery: Bool {
        fetching == nil && (adding ? !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  : saved || server.loopback || !trimmed.isEmpty)
    }

    private func edited(_ value: Binding<String>) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { newValue in
            guard newValue != value.wrappedValue else { return }
            if fetching != nil { stop() }
            failure = nil
            value.wrappedValue = newValue
        })
    }

    var body: some View {
        GCard {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Активная модель").font(.system(size: 13)).foregroundStyle(p.muted)
                    Text(verbatim: settings.chatRoute.label).font(.system(size: 15, weight: .medium))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                if adding {
                    HStack {
                        Text("Новый сервер").fontWeight(.medium)
                        Spacer()
                        Button("Отмена") { edit(server) }.buttonStyle(GhostButton())
                    }
                    field("Адрес API") {
                        TextField("Адрес API", text: edited($address), prompt: Text("https://api.openai.com/v1"))
                            .autocorrectionDisabled()
                    }
                    caption("Укажи базовый адрес OpenAI-совместимого API. Для сервера на localhost ключ можно оставить пустым.")
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        caption("Настраиваемый сервер")
                        HStack(alignment: .top, spacing: 12) {
                            ViewThatFits(in: .horizontal) {
                                if server.displayName == server.id {
                                    serverChoice.fixedSize()
                                }
                                // Show the complete key destination if the picker uses
                                // a short name or the full address cannot fit on one line.
                                VStack(alignment: .leading, spacing: 6) {
                                    serverChoice
                                    Text(verbatim: server.id).textSelection(.enabled)
                                        .font(.system(size: 13)).foregroundStyle(p.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                            Button("Добавить сервер") {
                                edit(server)
                                adding = true
                                model = ""
                                saved = false
                            }.buttonStyle(GhostButton()).fixedSize()
                        }
                    }
                }
                field("Ключ API") {
                    SecureField("Ключ API", text: edited($draft),
                                prompt: Text(saved ? "••••••••••" : "Вставь ключ"))
                        .onSubmit { if canQuery { discover() } }
                }
                if saved {
                    caption("Ключ хранится в связке ключей macOS и действует только для этого адреса.")
                } else if !adding && server.loopback {
                    caption("Для локального сервера ключ можно не указывать.")
                } else {
                    caption("Если указан ключ, Голос сохранит его в связке ключей macOS. Сервер получит запрос на список моделей.")
                }
                HStack(spacing: 10) {
                    if fetching != nil {
                        ProgressView().controlSize(.small)
                        Text("Ищу модели…").foregroundStyle(p.muted)
                        Button("Остановить") { stop() }.buttonStyle(GhostButton())
                    } else {
                        Button(buttonText) { discover() }.buttonStyle(PrimaryButton())
                            .disabled(!canQuery).opacity(canQuery ? 1 : 0.5)
                    }
                    Spacer(minLength: 0)
                    if !adding, saved || server != .openRouter {
                        Button(server == .openRouter ? "Удалить ключ" : "Удалить сервер") {
                            confirmRemoval = true
                        }.buttonStyle(GhostButton())
                    }
                }
                if let failure {
                    Text(failure).font(.system(size: 13.5)).foregroundStyle(p.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !adding, fetching == nil, saved || server.loopback || attempted {
                    modelPicker
                }
            }.font(.system(size: 14)).padding(18)
        }
        .onAppear { edit(settings.chatRoute.endpoint) }
        .onDisappear { stop(); draft = "" }
        .confirmationDialog(server == .openRouter ? "Удалить ключ OpenRouter?" : "Удалить сервер и его ключ?",
                            isPresented: $confirmRemoval) {
            Button("Удалить", role: .destructive) { remove() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(verbatim: server.id + "\n\n" + (server == settings.chatRoute.endpoint && server != .openRouter
                 ? "Для новых запросов будет выбран OpenRouter. Перед отправкой Голос покажет адрес и модель."
                 : "Сохранённые чаты и материалы останутся на этом Mac."))
        }
    }

    private var serverChoice: some View {
        WorkspaceChoice("Настраиваемый сервер", selection: Binding(get: { server }, set: { edit($0) }),
                        choices: settings.connections.servers, width: 350) { $0.displayName }
    }

    private var catalogTitle: String {
        if names.isEmpty { return "Модель" }
        return catalogRefreshed ? "Найденные модели · \(names.count)" : "Ранее загруженные модели · \(names.count)"
    }

    @ViewBuilder private var modelPicker: some View {
        Divider()
        HStack {
            Text(catalogTitle).fontWeight(.medium)
            Spacer()
            if !names.isEmpty {
                Button(manual ? "Выбрать из списка" : "Ввести вручную") {
                    manual.toggle()
                    if !manual && !names.contains(model) { model = names.first ?? "" }
                }.buttonStyle(GhostButton())
            }
        }
        if manual || names.isEmpty {
            field("ID модели") {
                TextField("ID модели", text: edited($model), prompt: Text("Идентификатор модели")).autocorrectionDisabled()
            }
        } else {
            if names.count > 8 {
                field("Поиск") {
                    TextField("Найти модель", text: $filter, prompt: Text("По названию или ID")).autocorrectionDisabled()
                }
            }
            if visible.isEmpty {
                caption("Подходящих моделей нет. Измени запрос или введи ID вручную.")
            } else {
                WorkspaceChoice("Модель чата", selection: $model, choices: visible, width: 380) { $0 }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if isActive {
            caption("Эта модель выбрана для чата и агента.")
        } else {
            Button("Выбрать для чата и агента") {
                do {
                    let key = try server.storedKey()
                    try settings.connections.select(server, model: selection, excluding: key)
                    failure = nil
                } catch { failure = error.localizedDescription }
            }.buttonStyle(PrimaryButton())
                .disabled(!ModelEndpoint.validModel(selection) || !trimmed.isEmpty || (!manual && !names.isEmpty && !visible.contains(selection)))
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).frame(width: 88, alignment: .leading)
            content().textFieldStyle(.plain).padding(.horizontal, 12).frame(height: 35)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.fieldBorder))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(p.muted).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func stop() {
        generation = UUID()
        fetching?.cancel()
        fetching = nil
    }

    private func edit(_ endpoint: ModelEndpoint) {
        stop()
        adding = false
        server = endpoint
        address = ""
        draft = ""
        names = settings.modelCatalog[endpoint] ?? []
        catalogRefreshed = false
        filter = ""
        attempted = false
        manual = false
        saved = false
        failure = nil
        model = settings.connections.models[endpoint.id] ?? (endpoint == .openRouter ? settings.generationModel.rawValue : "")
        if model.isEmpty { model = names.first ?? "" }
        manual = !names.isEmpty && !names.contains(model)
        if !AppRuntime.isTestHost, !AppRuntime.uiTestShell {
            do { saved = try !endpoint.storedKey().isEmpty }
            catch { failure = error.localizedDescription }
        }
    }

    private func remove() {
        stop()
        do {
            if !AppRuntime.isTestHost && !AppRuntime.uiTestShell {
                try Keychain.writeChecked(nil, account: server.keyAccount)
            }
            settings.connections.forget(server)
            settings.modelCatalog[server] = nil
            edit(settings.chatRoute.endpoint)
        } catch { failure = error.localizedDescription }
    }

    private func discover() {
        stop()
        catalogRefreshed = false
        failure = nil
        do {
            let endpoint = try adding ? ModelEndpoint(address) : server
            if adding && settings.connections.servers.contains(endpoint) {
                failure = "Этот сервер уже добавлен. Выбери его в списке, чтобы обновить ключ."
                return
            }
            if AppRuntime.isTestHost || AppRuntime.uiTestShell {
                guard AppRuntime.uiTestShell, endpoint.loopback, trimmed.isEmpty else {
                    failure = "В тестовой копии доступен только локальный сервер без ключа."
                    return
                }
            }
            let key = try !trimmed.isEmpty || adding ? trimmed : endpoint.storedKey()
            _ = try endpoint.bearer(key)
            let register = adding || !trimmed.isEmpty
            let originalAddress = address
            let originalDraft = draft
            let token = generation
            fetching = Task {
                defer { if token == generation { fetching = nil } }
                do {
                    var list = [String]()
                    var manualReason: ModelConnectionError?
                    do { list = try await endpoint.discover(key: key) }
                    catch let error as ModelConnectionError {
                        switch error {
                        case .http(404), .http(405), .invalid, .empty: manualReason = error
                        default: throw error
                        }
                    }
                    guard !Task.isCancelled, token == generation,
                          originalDraft == draft, originalAddress == address else { return }
                    if !trimmed.isEmpty {
                        try Keychain.writeChecked(Data(key.utf8), account: endpoint.keyAccount)
                    }
                    if register { settings.connections.register(endpoint) }
                    settings.modelCatalog[endpoint] = list
                    edit(endpoint)
                    catalogRefreshed = true
                    attempted = true
                    if let first = list.first, !list.contains(model) {
                        model = first
                        manual = false
                    }
                    failure = manualReason?.errorDescription
                } catch {
                    guard !Task.isCancelled, token == generation,
                          originalDraft == draft, originalAddress == address else { return }
                    failure = error.localizedDescription
                }
            }
        } catch { failure = error.localizedDescription }
    }
}
