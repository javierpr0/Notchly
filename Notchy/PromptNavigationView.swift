import SwiftUI

struct PromptNavigationView: View {
    let paneId: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var index: TerminalPromptIndex?
    @State private var instanceId: UUID?
    @State private var loading = true
    @State private var stale = false
    @State private var revision = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.shared.promptNavigation).font(.headline)
                Spacer()
                Button(L10n.shared.conversationRefresh) { revision = UUID() }
            }
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let index, !index.turns.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(index.turns.reversed()) { turn in
                            Button {
                                guard let instanceId else { return }
                                if TerminalManager.shared.jumpToPrompt(turn, fingerprint: index.fingerprint, paneId: paneId, instanceId: instanceId) {
                                    dismiss()
                                } else { stale = true }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(turn.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                    if !turn.snippet.isEmpty { Text(turn.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                }
                                .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.045)))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else { Text(L10n.shared.promptNavigationEmpty).font(.caption).foregroundStyle(.secondary).frame(maxHeight: .infinity) }
            if stale { Text(L10n.shared.promptNavigationStale).font(.caption).foregroundStyle(.orange) }
        }
        .padding(12).frame(width: 450, height: 320)
        .task(id: revision) {
            loading = true
            stale = false
            index = nil
            guard let (data, rows, cursor, instance) = TerminalManager.shared.promptBuffer(for: paneId) else {
                loading = false
                return
            }
            let parsed = await Task.detached(priority: .utility) {
                TerminalPromptNavigation.scan(data, visibleRows: rows, cursorY: cursor)
            }.value
            guard !Task.isCancelled else { return }
            index = parsed
            instanceId = instance
            loading = false
        }
    }
}
