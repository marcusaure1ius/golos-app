// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "GolosModules", platforms: [.macOS("15.2")],
    products: [.library(name: "GolosModules", targets: ["DictationKit","WorkspaceKit","AppUpdates"])],
    targets: [
        .target(name: "AppUpdates"),
        .executableTarget(name: "GolosUpdater", dependencies: ["AppUpdates"]),
        .testTarget(name: "UpdateTests", dependencies: ["AppUpdates"]),
        // The workspace owns onboarding, preferences and the menu bar.
        // Keep the imported standalone surfaces out of the shipped library.
        .target(name: "DictationKit", exclude: [
            "UI/Onboarding", "UI/MenuBar", "UI/Shell",
            "UI/Settings/SettingsWindow.swift", "UI/Settings/SidebarView.swift",
            "UI/Settings/Panes/AboutPane.swift"
        ]),
        .target(name: "WorkspaceKit",dependencies:["DictationKit"]),
        .testTarget(name: "DictationKitTests",dependencies:["DictationKit"]),
        .testTarget(name: "WorkspaceKitTests",dependencies:["WorkspaceKit"])
    ])
