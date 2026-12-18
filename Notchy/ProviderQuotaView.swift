import SwiftUI

struct ProviderQuotaView: View {
    @Bindable var sessionStore: SessionStore
    @AppStorage("enabledQuotaProviders") private var enabledStorage = ""
    @State private var showLocalUsage = false
    @State private var states: [AgentProvider: QuotaState] = [:]
    @State private var tasks: [AgentProvider: Task<Void, Never>] = [:]

    private var enabled: Set<AgentProvider> {
        Set(enabledStorage.split(separator: ",").compactMap { AgentProvider(rawValue: String($0)) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.shared.quotaCenter).font(.headline)
            Text(L10n.shared.quotaCenterHint).font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $showLocalUsage) {
                Text(L10n.shared.quotaCenter).tag(false)
                Text(L10n.shared.localUsageTitle).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if showLocalUsage {
                LocalUsageView()
            } else {
            TimelineView(.periodic(from: .now, by: 5)) { clock in
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(ProviderQuotaLoader.supported, id: \.self) { provider in
                            card(provider, now: clock.date)
                        }
                    }
                }
            }
            }
            HStack {
                Spacer()
                Button(L10n.shared.privacyClose) { sessionStore.closeQuotaCenter() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 530, height: 460)
        .task { states = await sessionStore.quotaCache.snapshot() }
        .onChange(of: showLocalUsage) {
            if showLocalUsage {
                for task in tasks.values { task.cancel() }
                tasks.removeAll()
            }
        }
        .onDisappear {
            for task in tasks.values { task.cancel() }
            tasks.removeAll()
        }
    }

    private func card(_ provider: AgentProvider, now: Date) -> some View {
        let state = states[provider] ?? QuotaState()
        let active = enabled.contains(provider)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(provider.displayName).font(.subheadline.weight(.semibold))
                Spacer()
                Toggle(L10n.shared.quotaEnable, isOn: Binding(get: { enabled.contains(provider) },
                                                            set: { setEnabled($0, provider: provider) }))
                    .toggleStyle(.checkbox).font(.caption)
                Button(L10n.shared.quotaRead) { read(provider) }
                    .disabled(!active || tasks[provider] != nil || (state.nextAllowed ?? .distantPast) > now)
            }
            Text(hint(provider)).font(.caption2).foregroundStyle(.secondary)
            if !active {
                Text(L10n.shared.quotaDisabled).font(.caption).foregroundStyle(.secondary)
            } else if let reading = state.lastGood {
                HStack {
                    Text(L10n.shared.date(reading.observedAt, date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                    if state.isStale(at: now) { Text(L10n.shared.quotaStale).font(.caption2).foregroundStyle(.orange) }
                }
                ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, window in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text((window.scope.map { $0 + " " } ?? "") + duration(window.minutes)).font(.caption)
                            Spacer()
                            Text(window.usedPercent.formatted(.number.precision(.fractionLength(0...1))) + "%")
                                .font(.caption.monospacedDigit())
                        }
                        ProgressView(value: window.usedPercent, total: 100)
                            .tint(tint(window.usedPercent))
                        Text(window.resetsAt.map { L10n.shared.quotaReset + ": " + L10n.shared.date($0, date: .abbreviated, time: .shortened) }
                             ?? L10n.shared.quotaResetUnknown).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else if tasks[provider] != nil {
                ProgressView().controlSize(.small)
            }
            if active, let failure = state.failure {
                Text(message(failure)).font(.caption2).foregroundStyle(.orange)
            }
            if active, let retry = state.nextAllowed, retry > now {
                Text(L10n.shared.quotaRetry + ": " + L10n.shared.date(retry, date: .omitted, time: .shortened))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.045)))
    }

    private func setEnabled(_ value: Bool, provider: AgentProvider) {
        var next = enabled
        if value { next.insert(provider) }
        else {
            next.remove(provider)
            tasks.removeValue(forKey: provider)?.cancel()
            states.removeValue(forKey: provider)
            Task { await sessionStore.quotaCache.disable(provider) }
        }
        enabledStorage = next.map(\.rawValue).sorted().joined(separator: ",")
    }

    private func read(_ provider: AgentProvider) {
        guard enabled.contains(provider), tasks[provider] == nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let screen = provider == .claude ? sessionStore.activeSession.flatMap {
            TerminalManager.shared.visibleClaudeQuotaText(for: $0.focusedPaneId)
        } : nil
        let cache = sessionStore.quotaCache
        tasks[provider] = Task {
            let state = await cache.refresh(provider, enabled: true) {
                await ProviderQuotaLoader.load(provider, home: home, environment: environment, claudeScreen: screen)
            }
            guard !Task.isCancelled, enabled.contains(provider) else { return }
            states[provider] = state
            tasks.removeValue(forKey: provider)
        }
    }

    private func hint(_ provider: AgentProvider) -> String {
        switch provider {
        case .claude: return L10n.shared.quotaClaudeHint
        case .openCode: return L10n.shared.quotaOpenCodeHint
        default: return L10n.shared.quotaCodexHint
        }
    }

    private func message(_ failure: QuotaFailure) -> String {
        switch failure {
        case .unavailable: return L10n.shared.quotaUnavailable
        case .authentication: return L10n.shared.quotaAuthentication
        case .invalidResponse: return L10n.shared.quotaInvalidResponse
        case .rateLimited: return L10n.shared.quotaLimited
        case .network: return L10n.shared.quotaNetwork
        }
    }

    private func tint(_ usedPercent: Double) -> Color {
        switch QuotaSeverity.level(usedPercent: usedPercent) {
        case .normal: return DS.Color.accent
        case .warning: return DS.Color.statusWorking
        case .critical: return .red
        }
    }

    private func duration(_ minutes: Int) -> String {
        if minutes >= 1440, minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes >= 60, minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }
}
