import SwiftUI

struct AgentAttentionView: View {
    @Bindable var sessionStore: SessionStore
    @State private var progressPane: UUID?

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
                                HStack(spacing: 4) {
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
                                if let ref = entry.conversation, [.claude, .codex, .openCode].contains(ref.id.provider) {
                                    Button {
                                        progressPane = progressPane == entry.id ? nil : entry.id
                                    } label: {
                                        Image(systemName: "checklist").font(.system(size: 14)).padding(6)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L10n.shared.agentTaskProgress)
                                    .accessibilityLabel(L10n.shared.agentTaskProgress)
                                }
                                }
                            }
                        }
                    }
                }
            }
            if let pane = progressPane, let entry = entries.first(where: { $0.id == pane }),
               let reference = entry.conversation {
                Divider()
                AgentTaskProgressView(reference: reference)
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


private struct AgentTaskProgressView: View {
    let reference: ExternalConversationReference
    @State private var snapshot: AgentTaskSnapshot?
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.shared.agentTaskProgress).font(.caption.weight(.semibold))
            Text(L10n.shared.agentTaskProgressHint).font(.caption2).foregroundStyle(.secondary)
            if let snapshot {
                if snapshot.limited {
                    Text(L10n.shared.conversationLimited).font(.caption2).foregroundStyle(.orange)
                }
                if snapshot.items.isEmpty {
                    Text(L10n.shared.agentTaskProgressEmpty).font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(snapshot.items.enumerated()), id: \.offset) { _, item in
                                HStack {
                                    Image(systemName: icon(item.status)).foregroundStyle(item.status == .completed ? DS.Color.statusDone : .secondary)
                                    Text(item.text).lineLimit(2)
                                }.font(.caption)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 100)
                }
            } else if unavailable {
                Text(L10n.shared.agentTaskProgressUnavailable).font(.caption).foregroundStyle(.secondary)
            } else { ProgressView().controlSize(.small) }
        }
        .task(id: reference) {
            let reader = AgentProgressReader()
            snapshot = nil
            unavailable = false
            while !Task.isCancelled {
                do {
                    let result = try await reader.read(reference)
                    try Task.checkCancellation()
                    snapshot = result
                    unavailable = result == nil
                    if result == nil { break }
                    try await Task.sleep(for: .seconds(2))
                } catch is CancellationError { break }
                catch { unavailable = true; snapshot = nil; break }
            }
            await reader.clear()
        }
    }

    private func icon(_ status: AgentTaskItem.Status) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "clock"
        case .completed: return "checkmark.circle.fill"
        }
    }
}
