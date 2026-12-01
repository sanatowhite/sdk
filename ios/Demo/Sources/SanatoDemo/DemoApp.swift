import AppKitUI
import SwiftUI

/// Entry point of the demo app. Not part of the SDK — see `ios/Demo/Package.swift`'s comment.
@main
struct SanatoDemoApp: App {
    @StateObject private var matrix = MatrixStore()

    var body: some Scene {
        WindowGroup {
            DemoTabs(initial: DemoTab.fromLaunchArguments)
                .environmentObject(matrix)
                .appTheme(.standard)
                .task {
                    // The matrix is the source of truth, so it runs on every launch that asks for
                    // it — `run-demo.sh` reads the JSON it writes. `-demoMatrix no` skips the run
                    // for the extra launches that only take screenshots of the other tabs.
                    if DemoConfig.runsMatrixOnLaunch {
                        await matrix.run()
                    }
                }
        }
    }
}

enum DemoConfig {
    static var runsMatrixOnLaunch: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-demoMatrix"), index + 1 < arguments.count else {
            return true
        }
        return arguments[index + 1] != "no"
    }
}

/// The four tabs. Same order, same labels, same ids on Android.
enum DemoTab: String, CaseIterable, Hashable {
    case capabilities
    case components
    case screens
    case diagnostics

    static var fromLaunchArguments: DemoTab {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-demoTab"), index + 1 < arguments.count else {
            return .capabilities
        }
        return DemoTab(rawValue: arguments[index + 1]) ?? .capabilities
    }
}

private struct DemoTabs: View {
    @State private var selection: DemoTab

    init(initial: DemoTab) {
        _selection = State(initialValue: initial)
    }

    var body: some View {
        TabView(selection: $selection) {
            CapabilitiesTab()
                .tabItem { Label("Capabilities", systemImage: "square.grid.2x2") }
                .tag(DemoTab.capabilities)
            ComponentsTab()
                .tabItem { Label("Components", systemImage: "square.stack.3d.up") }
                .tag(DemoTab.components)
            ScreensTab()
                .tabItem { Label("Screens", systemImage: "rectangle.on.rectangle") }
                .tag(DemoTab.screens)
            DiagnosticsTab()
                .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }
                .tag(DemoTab.diagnostics)
        }
        .tint(DemoChrome.accent)
    }
}
