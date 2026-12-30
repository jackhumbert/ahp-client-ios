import AgentHostProtocol
import SwiftUI

/// How much of each agent's account is left, by machine (the ahp-py `quota`
/// extension; see `Store/AccountQuota.swift`).
struct UsageView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var result: AccountQuotaResult?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                switch result {
                case nil:
                    if error == nil {
                        HStack {
                            ProgressView()
                            Text("Loading usage…").foregroundStyle(.secondary)
                        }
                    }
                case .unsupported, .quotas([], incomplete: false):
                    ContentUnavailableView(
                        "No Usage to Show",
                        systemImage: "gauge.with.dots.needle.33percent",
                        description: Text("No agent on this server reports its account's limits.")
                    )
                case .quotas(let quotas, let incomplete):
                    ForEach(quotas) { quota in
                        section(quota)
                    }
                    if incomplete {
                        Text("Some machines did not answer.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: store.connectionState) { await load() }
            // Its own task: a redraw during the pull would cancel this one.
            .refreshable { await Task { await load() }.value }
        }
    }

    private func load() async {
        guard store.connectionState == .connected else {
            if result == nil { error = "Not connected" }
            return
        }
        do {
            let fetched = try await store.fetchAccountQuota()
            guard !Task.isCancelled else { return }
            result = fetched
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func section(_ quota: AccountQuota) -> some View {
        Section {
            if let pools = quota.reading?.snapshot.pools, pools.contains(where: { !$0.meters.isEmpty }) {
                ForEach(pools) { pool in
                    ForEach(pool.meters) { meter in
                        QuotaMeterRow(
                            meter: meter,
                            pool: pools.count > 1 ? pool.label : nil,
                            readAt: quota.reading?.receivedAt.flatMap(AHPTimestamp.date(from:))
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No reading right now")
                    Text("Some agents only learn their limits by running, so this can fill in after the next message.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(title(quota.source))
        }
    }

    /// "Claude · Studio", or just "Claude" where there is one machine.
    private func title(_ source: QuotaSource) -> String {
        let agent = store.agentName(for: source.label ?? source.id)
        guard store.hasSeveralMachines, let node = source.meta?.node else { return agent }
        return "\(agent) · \(store.machines.first { $0.id == node }?.label ?? node)"
    }
}

private struct QuotaMeterRow: View {
    let meter: QuotaMeter
    let pool: String?
    let readAt: Date?

    private var tint: Color {
        switch meter.level {
        case .ok: .accentColor
        case .warning: .orange
        case .exceeded: .red
        }
    }

    /// "Dec 30, 11:20 AM": no limit's window is long enough to need the year.
    private static func short(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(meter.title)
                Spacer()
                Text(meter.amount ?? meter.statusText ?? "Unknown")
                    .monospacedDigit()
                    .foregroundStyle(meter.level == .ok ? Color.secondary : tint)
            }
            if let fraction = meter.usedFraction {
                ProgressView(value: fraction).tint(tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let pool, pool.localizedCaseInsensitiveCompare(meter.title) != .orderedSame {
                    Text(pool)
                }
                if let reason = meter.meta?.statusReason {
                    Text(reason)
                }
                if let reset = meter.resetDate {
                    Text("Resets \(reset.formatted(.relative(presentation: .named))), \(Self.short(reset))")
                }
                if let seen = meter.observedDate ?? readAt {
                    Text("As of \(Self.short(seen))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
