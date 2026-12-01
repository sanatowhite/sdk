import AppKitUI
import SwiftUI

/// The operations that need a human finger: write a log, emit telemetry, probe the network, run a
/// backup, pause a download, step the safe-mode state machine. Each button runs the same code the
/// matrix row runs, so a failure is reproducible by hand.
struct DiagnosticsTab: View {
    @EnvironmentObject private var matrix: MatrixStore

    private enum Probe: String, CaseIterable, Identifiable, Hashable {
        case log
        case telemetry
        case network
        case bridge
        case backup
        case download
        case safeMode

        var id: String { rawValue }

        var title: String {
            switch self {
            case .log: return "LogKit pipeline"
            case .telemetry: return "Telemetry signals"
            case .network: return "Network probes"
            case .bridge: return "Authorized request (bridge)"
            case .backup: return "Backup + restore"
            case .download: return "Download pause / resume"
            case .safeMode: return "Safe mode state machine"
            }
        }

        var action: String {
            switch self {
            case .log: return "Write 20 · flush · export · scan"
            case .telemetry: return "Emit every signal"
            case .network: return "Probe 200 · 500 · 429"
            case .bridge: return "401 → refresh → replay"
            case .backup: return "Snapshot 3 files, restore, diff"
            case .download: return "1 MiB, pause at 30%, resume"
            case .safeMode: return "Lock → grace → unlock"
            }
        }
    }

    @State private var outputs: [String: [String]] = [:]
    @State private var busy: Probe?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: AppSpacing.l.value) {
                    ForEach(Probe.allCases) { probe in
                        section(probe)
                    }
                }
                .padding(AppSpacing.l.value)
                .padding(.bottom, DemoChrome.tabBarClearance)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Diagnostics")
        }
    }

    private func section(_ probe: Probe) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            HStack(alignment: .firstTextBaseline) {
                Text(probe.title).font(.subheadline.weight(.semibold))
                Spacer()
                if busy == probe { ProgressView() }
            }
            Button(probe.action) { run(probe) }
                .buttonStyle(.bordered)
                .tint(DemoChrome.accent)
                .disabled(busy != nil)
            DemoOutput(lines: outputs[probe.rawValue] ?? [])
        }
        .demoCard()
    }

    private func run(_ probe: Probe) {
        guard busy == nil else { return }
        busy = probe
        Task {
            outputs[probe.rawValue] = await lines(for: probe)
            busy = nil
        }
    }

    private func lines(for probe: Probe) async -> [String] {
        switch probe {
        case .log:
            let lab = await Task.detached { LogLab.run() }.value
            return verdict(lab)
        case .telemetry:
            return verdict(TelemetryLab.run())
        case .safeMode:
            return verdict(SafeModeLab.run())
        case .backup:
            return verdict(await BackupLab.run())
        case .network:
            guard let server = await matrix.loopbackServer() else { return ["loopback server did not start"] }
            return verdict(await NetworkLab.run(server: server))
        case .bridge:
            guard let server = await matrix.loopbackServer() else { return ["loopback server did not start"] }
            return verdict(await AuthNetBridgeLab.run(server: server))
        case .download:
            guard let server = await matrix.loopbackServer() else { return ["loopback server did not start"] }
            return verdict(await DownloadLab.run(server: server))
        }
    }

    private func verdict(_ lab: LabResult) -> [String] {
        lab.lines + [lab.ok ? "→ PASS \(lab.summary)" : "→ FAIL \(lab.failures.joined(separator: "; "))"]
    }
}
