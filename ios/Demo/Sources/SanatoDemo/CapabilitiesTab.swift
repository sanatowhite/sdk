import AppKitUI
import SwiftUI

/// The capability matrix — one row per module, each row a real round trip.
///
/// This tab *is* the source of truth for "what does this SDK do": the row ids are the contract
/// shared with the Android demo, the statuses are the only three words both sides may use, and
/// the detail line is what `Documents/capability-matrix.json` carries.
struct CapabilitiesTab: View {
    @EnvironmentObject private var matrix: MatrixStore
    @State private var expanded: Set<String> = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: AppSpacing.l.value) {
                    header
                    ForEach(CapabilityRow.Tier.allCases) { tier in
                        let rows = matrix.rows.filter { $0.tier == tier }
                        VStack(spacing: AppSpacing.s.value) {
                            DemoSectionHeader(
                                title: tier.rawValue,
                                trailing: "\(rows.filter { $0.status == .pass }.count)/\(rows.count)"
                            )
                            ForEach(rows) { row in rowView(row) }
                        }
                    }
                    footnote
                }
                .padding(AppSpacing.l.value)
                .padding(.bottom, DemoChrome.tabBarClearance)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Capabilities")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Run all") {
                        Task { await matrix.run() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .disabled(matrix.isRunning)
                    .tint(DemoChrome.accent)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s.value) {
            HStack(spacing: AppSpacing.s.value) {
                Text("ios")
                    .font(.caption.monospaced().weight(.bold))
                    .padding(.horizontal, AppSpacing.s.value)
                    .padding(.vertical, AppSpacing.xxs.value)
                    .overlay(
                        RoundedRectangle(cornerRadius: DemoChrome.cardRadius / 2)
                            .stroke(.secondary, lineWidth: 1)
                    )
                Text("\(matrix.rows.count) modules")
                    .font(.subheadline)
                Spacer()
                if matrix.isRunning { ProgressView() }
            }
            let counts = matrix.counts
            Text("PASS \(counts.pass) · FAIL \(counts.fail) · SKIPPED \(counts.skipped)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Text(matrix.documentURL.lastPathComponent)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
        .demoCard()
    }

    private func rowView(_ row: CapabilityRow) -> some View {
        let isExpanded = expanded.contains(row.id)
        return VStack(alignment: .leading, spacing: AppSpacing.xs.value) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s.value) {
                Text(row.id)
                    .font(.caption.monospaced())
                    .frame(width: DemoChrome.matrixIDWidth, alignment: .leading)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(row.module)
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                StatusBadge(status: row.status)
            }
            Text(row.detail)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(isExpanded ? nil : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isExpanded {
                Divider()
                VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
                    ForEach(Array(row.facts.enumerated()), id: \.offset) { _, fact in
                        Text(fact)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Text("android: \(row.androidModule)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .demoRowCard()
        .contentShape(Rectangle())
        .onTapGesture {
            if isExpanded { expanded.remove(row.id) } else { expanded.insert(row.id) }
        }
    }

    private var footnote: some View {
        Text("Tap a row for the values it produced. Rows are real round trips against a loopback HTTP server, the app's own container, or injected clocks — never the internet.")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
