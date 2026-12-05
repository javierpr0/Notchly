import SwiftUI

struct AgentResourceInventoryView: View {
    let directory: String
    @Environment(\.dismiss) private var dismiss
    @State private var provider: AgentProvider
    @State private var kind: AgentResource.Kind?
    @State private var query = ""
    @State private var report: AgentResourceReport?
    @State private var loading = false
    @State private var failed = false
    @State private var revision = UUID()

    private struct Scan: Equatable {
        let provider: AgentProvider
        let revision: UUID
    }

    init(directory: String, initialProvider: AgentProvider) {
        self.directory = directory
        _provider = State(initialValue: AgentResourceScanner.supported.contains(initialProvider) ? initialProvider : .claude)
    }

    private func stateLabel(_ state: AgentResource.State) -> String {
        switch state {
        case .available: return L10n.shared.resourceAvailable
        case .shadowed: return L10n.shared.resourceShadowed
        case .enabled: return L10n.shared.resourceEnabled
        case .disabled: return L10n.shared.resourceDisabled
        case .configured: return L10n.shared.resourceConfigured
        case .unavailable: return L10n.shared.resourceUnavailable
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.shared.resourceInventory).font(.headline)
                Spacer()
                Button(L10n.shared.conversationRefresh) { revision = UUID() }
            }
            Text(L10n.shared.resourceInventoryHint).font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $provider) {
                ForEach(AgentResourceScanner.supported, id: \.self) { Text($0.displayName).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Picker("", selection: $kind) {
                    Text(L10n.shared.resourceAll).tag(nil as AgentResource.Kind?)
                    Text("Skills").tag(AgentResource.Kind.skill as AgentResource.Kind?)
                    Text("Plugins").tag(AgentResource.Kind.plugin as AgentResource.Kind?)
                }.pickerStyle(.segmented).labelsHidden()
                TextField(L10n.shared.resourceSearch, text: $query).textFieldStyle(.roundedBorder)
            }
            if let report {
                let items = report.resources.filter { item in
                    (kind == nil || item.kind == kind) &&
                    (query.isEmpty || item.name.localizedCaseInsensitiveContains(query) || item.description.localizedCaseInsensitiveContains(query))
                }
                Text("\(items.count) / \(report.resources.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(item.name).fontWeight(.medium)
                                    Spacer()
                                    Text(stateLabel(item.state)).font(.caption)
                                        .foregroundStyle(item.state == .unavailable ? Color.orange : Color.secondary)
                                }
                                if !item.description.isEmpty {
                                    Text(item.description).font(.caption).lineLimit(3)
                                }
                                Text(L10n.shared.resourceScope(item.scope) + " · " + ShellSafety.sanitizeForDisplay(item.origin))
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                                Divider()
                            }
                        }
                        if items.isEmpty { Text(L10n.shared.resourceEmpty).foregroundStyle(.secondary) }
                    }
                }
                if report.partial { Text(L10n.shared.conversationLimited).font(.caption2).foregroundStyle(.orange) }
            } else { Spacer() }
            if loading { ProgressView().controlSize(.small) }
            if failed { Text(L10n.shared.resourceEmpty).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(L10n.shared.privacyClose) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(14).frame(width: 620, height: 460)
        .task(id: Scan(provider: provider, revision: revision)) {
            loading = true
            failed = false
            report = nil
            let current = provider
            let home = FileManager.default.homeDirectoryForCurrentUser
            let environment = ProcessInfo.processInfo.environment
            let worker = Task.detached(priority: .utility) {
                try AgentResourceScanner.scan(project: URL(fileURLWithPath: directory), home: home, environment: environment, provider: current)
            }
            let result = await withTaskCancellationHandler(operation: { await worker.result }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            loading = false
            switch result {
            case .success(let value): report = value
            case .failure: failed = true
            }
        }
    }
}
