import SwiftUI
import AVFoundation
import Combine

struct MicrophonePane: View {
    @ObservedObject var settings: AppSettings = .shared
    @EnvironmentObject var coordinator: AppCoordinator
    @Environment(\.palette) var p
    @State private var devices: [(uid: String, name: String)] = []
    @State private var inUse = false

    private var currentDeviceName: String {
        guard !settings.deviceUid.isEmpty else { return "По умолчанию" }
        return devices.first(where: { $0.uid == settings.deviceUid })?.name ?? "По умолчанию"
    }

    @Environment(\.dictationMenu) private var menu
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Заголовок панели
                if menu == nil { Text("Микрофон")
                    .font(.system(size: 24))
                    .tracking(-0.3)
                    .foregroundStyle(p.ink)
                    .padding(.bottom, 28) }

                GCard {
                    GSettingRow("Устройство ввода", showTopDivider: false) {
                        if let menu {
                            let names = Dictionary(devices.map { ($0.uid, $0.name) }, uniquingKeysWith: { a, _ in a })
                            menu("Устройство ввода", $settings.deviceUid, [""] + devices.map(\.uid)) {
                                $0.isEmpty ? "По умолчанию" : names[$0] ?? "Недоступно"
                            }
                        } else {
                        Menu {
                            Button("По умолчанию") { settings.deviceUid = "" }
                            ForEach(devices, id: \.uid) { device in
                                Button(device.name) { settings.deviceUid = device.uid }
                            }
                        } label: {
                            GSelectLabel(currentDeviceName)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        }
                    }
                    .onChange(of: settings.deviceUid) { _, newUid in
                        coordinator.audio.applySettings(
                            deviceUid: newUid,
                            voiceProcessingEnabled: settings.noiseReduction
                        )
                    }

                    GSettingRow("Шумоподавление", desc: "Убирает фоновый шум") {
                        Toggle("Шумоподавление", isOn: $settings.noiseReduction)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(p.accent)
                            .onChange(of: settings.noiseReduction) { _, newValue in
                                coordinator.audio.applySettings(
                                    deviceUid: settings.deviceUid,
                                    voiceProcessingEnabled: newValue
                                )
                            }
                    }
                }
            }
            .padding(.horizontal, 56)
            .padding(.top, menu == nil ? 38 : 8).padding(.bottom, 32)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .disabled(inUse)
        .onReceive(coordinator.dictation.$state) { inUse = $0 != .idle }
        .onAppear { reloadDevices() }
        .onReceive(Publishers.Merge3(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification),
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ).debounce(for: .milliseconds(150), scheduler: RunLoop.main)) { _ in reloadDevices() }
    }

    private func reloadDevices() {
        devices = AudioDevices.list()
    }
}
