import SwiftUI

struct LocalUsageView: View {
    @State private var index = LocalUsageIndex()
    @State private var enabled = false
    @State private var days = 7
    @State private var report: LocalUsageReport?
    @State private var loading = false
    @State private var error = false
    @State private var job: Task<Void, Never>?
    @State private var token = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.shared.localUsageConsent, isOn: $enabled).toggleStyle(.checkbox).font(.caption)
            Text(L10n.shared.localUsageHint).font(.caption2).foregroundStyle(.secondary)
            HStack {
                Picker("", selection: $days) {
                    Text("7 " + L10n.shared.localUsageDays).tag(7)
                    Text("30 " + L10n.shared.localUsageDays).tag(30)
                }.labelsHidden().frame(width: 115)
                Button(L10n.shared.localUsageAnalyze) { scan() }.disabled(!enabled || loading)
                Button(L10n.shared.localUsageClear) { clear() }.disabled(loading || report == nil)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
            if let report, enabled {
                if let first = report.days.first, let last = report.days.last {
                    Text(L10n.shared.date(first, date: .abbreviated, time: .omitted) + " - " + L10n.shared.date(last, date: .abbreviated, time: .omitted))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(report.providers) { provider in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(provider.provider.displayName).font(.subheadline.weight(.semibold))
                                    Spacer()
                                    if provider.partial { Text(L10n.shared.conversationLimited).font(.caption2).foregroundStyle(.orange) }
                                }
                                if provider.sessions == 0 {
                                    Text(L10n.shared.localUsageNoRecords).font(.caption2).foregroundStyle(.secondary)
                                } else {
                                    Text(L10n.shared.localUsageTokens + ": " + provider.totals.tokens.total.formatted())
                                        .font(.caption.monospacedDigit())
                                    trend(provider, dates: report.days)
                                    if let value = provider.totals.reportedUSD {
                                        Text(L10n.shared.localUsageReported + ": " + value.formatted(.currency(code: "USD").precision(.fractionLength(2...4))))
                                            .font(.caption)
                                    }
                                    if let value = provider.totals.estimatedUSD {
                                        Text(L10n.shared.localUsageEstimated + ": " + value.formatted(.currency(code: "USD").precision(.fractionLength(2...4))))
                                            .font(.caption)
                                    }
                                    if provider.totals.unpricedTokens > 0 {
                                        Text(L10n.shared.localUsageUnpriced + ": " + provider.totals.unpricedTokens.formatted())
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.045)))
                        }
                    }
                }
                Text(L10n.shared.localUsageEstimateHint).font(.caption2).foregroundStyle(.secondary)
            } else if error {
                Text(L10n.shared.conversationUnavailable).font(.caption).foregroundStyle(.orange)
            } else { Spacer() }
        }
        .onChange(of: enabled) { if !enabled { clear() } }
        .onChange(of: days) { clear() }
        .onDisappear { clear() }
    }

    private func trend(_ provider: LocalUsageProviderReport, dates: [Date]) -> some View {
        let maximum = max(1, provider.daily.map(\.tokens.total).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(provider.daily.enumerated()), id: \.offset) { offset, day in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(DS.Color.accent.opacity(day.tokens.total > 0 ? 0.75 : 0.15))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(2, 25 * CGFloat(day.tokens.total) / CGFloat(maximum)))
                    .help((dates.indices.contains(offset) ? L10n.shared.date(dates[offset], date: .abbreviated, time: .omitted) + ": " : "") + day.tokens.total.formatted())
                    .accessibilityLabel(day.tokens.total.formatted() + " " + L10n.shared.localUsageTokens)
            }
        }.frame(height: 26, alignment: .bottom)
    }

    private func scan() {
        guard enabled, !loading else { return }
        let request = UUID()
        token = request
        loading = true
        error = false
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let range = days
        job = Task {
            do {
                let value = try await index.refresh(home: home, environment: environment, days: range)
                guard !Task.isCancelled, token == request, enabled else { return }
                report = value
            } catch {
                guard !Task.isCancelled, token == request else { return }
                self.error = true
            }
            loading = false
        }
    }

    private func clear() {
        token = UUID()
        job?.cancel()
        job = nil
        report = nil
        error = false
        loading = false
        Task { await index.clear() }
    }
}
