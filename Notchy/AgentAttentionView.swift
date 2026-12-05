import SwiftUI

struct AgentAttentionView: View {
    @Bindable var sessionStore: SessionStore

    private func label(_ status: TerminalStatus) -> String {
        switch status {
        case .waitingForInput: return L10n.shared.attentionWaiting
        case .working: return L10n.shared.attentionWorking
        case .taskCompleted: return L10n.shared.attentionDone
        case .unknown: return L10n.shared.attentionUnknown
        case .interrupted: return L10n.shared.attentionInterrupted
        default: return L10n.shared.attentionIdle
        }
    }

    private func color(_ status: TerminalStatus) -> Color {
        switch status {
        case .waitingForInput: return DS.Color.statusWaiting
        case .working: return DS.Color.statusWorking
        case .taskCompleted: return DS.Color.statusDone
        default: return .secondary
        }
    }

    var body: some View {
        let entries = AgentAttentionEntry.collect(from: sessionStore.sessions)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.shared.attentionCenter).font(.headline)
                Spacer()
                Text("\(entries.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(L10n.shared.attentionCenterHint).font(.caption).foregroundStyle(.secondary)
            if entries.isEmpty {
                Text(L10n.shared.attentionEmpty).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(entries) { entry in
                                Button {
                                    sessionStore.visitAttentionEntry(entry)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Circle().fill(color(entry.status)).frame(width: 7, height: 7)
                                            Text(entry.project).font(.subheadline.weight(.medium)).lineLimit(1)
                                            Spacer()
                                            Text(label(entry.status)).font(.caption.weight(.medium)).foregroundStyle(color(entry.status))
                                            Text(duration(entry.elapsed(at: clock.date)))
                                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                        HStack {
                                            Text(entry.provider?.displayName ?? L10n.shared.attentionUnknown)
                                            Text(ShellSafety.sanitizeForDisplay(entry.directory)).lineLimit(1)
                                            Spacer()
                                        }.font(.caption).foregroundStyle(.secondary)
                                        if let event = entry.lastEvent { Text(event).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                                    }
                                    .padding(9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.045)))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(L10n.shared.privacyClose) { sessionStore.closeAttentionCenter() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 530, height: 380)
    }

    private func duration(_ seconds: Int) -> String {
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
