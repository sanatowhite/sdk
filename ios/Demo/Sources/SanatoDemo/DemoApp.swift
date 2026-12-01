import AppKitCommon
import AppKitUI
import SwiftUI

/// Entry point of the demo app. Not part of the SDK — see `ios/Demo/Package.swift`'s comment.
@main
struct SanatoDemoApp: App {
    var body: some Scene {
        WindowGroup {
            DemoTabs(initial: DemoTab.fromLaunchArguments)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.standard.surface)
        }
    }
}

/// Which tab the demo opens on.
///
/// Selectable from the command line (`simctl launch <udid> io.sanato.demo -demoTab runs`) so a
/// verification run can screenshot every tab without a UI-automation dependency — the alternative
/// is tapping by pixel coordinates, which is exactly the kind of thing that silently rots.
enum DemoTab: String, CaseIterable, Hashable {
    case coreUI
    case settings
    case auth
    case runs

    static var fromLaunchArguments: DemoTab {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-demoTab"), index + 1 < arguments.count else {
            return .coreUI
        }
        return DemoTab(rawValue: arguments[index + 1]) ?? .coreUI
    }
}

private struct DemoTabs: View {
    let initial: DemoTab
    @State private var selection: DemoTab

    init(initial: DemoTab) {
        self.initial = initial
        _selection = State(initialValue: initial)
    }

    var body: some View {
        TabView(selection: $selection) {
            StatesDemo()
                .tabItem { Label("Core UI", systemImage: "square.stack.3d.up") }
                .tag(DemoTab.coreUI)
            SettingsDemo()
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(DemoTab.settings)
            AuthDemo()
                .tabItem { Label("Auth", systemImage: "person.crop.circle") }
                .tag(DemoTab.auth)
            CapabilitiesDemo()
                .tabItem { Label("Runs", systemImage: "checklist") }
                .tag(DemoTab.runs)
        }
    }
}
