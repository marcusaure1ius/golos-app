import SwiftUI
import ServiceManagement

@MainActor
final class GeneralPaneViewModel: ObservableObject {
    @Published var autolaunchError: String?

    @available(macOS 13.0, *)
    func setAutolaunch(_ enabled: Bool) {
        do {
            try Autolaunch.setEnabled(enabled)
            autolaunchError = nil
        } catch {
            autolaunchError = error.localizedDescription
        }
    }
}

struct GeneralPane: View {
    @ObservedObject var settings: AppSettings = .shared
    @StateObject private var vm = GeneralPaneViewModel()
    @Environment(\.palette) var p

    var section = "general"

    var body: some View {
        if section == "general" {
                GCard {
                    GSettingRow("Запускать при входе в систему", showTopDivider: false) {
                        VStack(alignment: .trailing, spacing: 4) {
                            Toggle("", isOn: $settings.autolaunch).disabled(AppPaths.isolated != nil)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(p.accent)
                                .onChange(of: settings.autolaunch) { _, newValue in
                                    if #available(macOS 13.0, *) {
                                        let previous = !newValue
                                        vm.setAutolaunch(newValue)
                                        if vm.autolaunchError != nil {
                                            settings.autolaunch = previous
                                        }
                                    }
                                }
                            if let err = vm.autolaunchError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(p.danger)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
                .onAppear {
                    if AppPaths.isolated == nil { settings.autolaunch = Autolaunch.isEnabled }
                }
        } else {
                GCard {
                    GSettingRow("Уведомления о диктовке", showTopDivider: false) {
                        Toggle("", isOn: $settings.notifications)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(p.accent)
                    }
                    GSettingRow("Звук при старте и окончании") {
                        Toggle("", isOn: $settings.startSound)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(p.accent)
                    }
                }
            Button("Настроить уведомления в macOS") { Permissions.openNotificationsSettings() }
                .buttonStyle(GhostButton()).disabled(AppPaths.isolated != nil)
        }
    }
}
