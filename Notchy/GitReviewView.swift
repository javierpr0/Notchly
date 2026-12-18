import SwiftUI

struct GitReviewView: View {
    let directory: String
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: GitReviewSnapshot?
    @State private var selected: GitReviewChange?
    @State private var staged = false
    @State private var patch = ""
    @State private var query = ""
    @State private var loading = false
    @State private var failed = false
    @State private var revision = UUID()

    private struct Selection: Equatable {
        let path: String?
        let staged: Bool
        let revision: UUID
    }

    private var selection: Selection { Selection(path: selected?.path, staged: staged, revision: revision) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.shared.gitReview).font(.headline)
                Spacer()
                Button(L10n.shared.conversationRefresh) { revision = UUID() }
            }
            Text(L10n.shared.gitReviewHint).font(.caption).foregroundStyle(.secondary)
            if let snapshot {
                HStack {
                    Text(ShellSafety.sanitizeForDisplay(snapshot.root)).font(.caption).lineLimit(1)
                    Spacer()
                    Text("\(snapshot.changes.count) " + L10n.shared.gitReviewFiles).font(.caption.monospacedDigit())
                }
                TextField(L10n.shared.gitReviewSearch, text: $query).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(snapshot.changes.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }) { item in
                            Button {
                                selected = item
                                staged = item.staged && !item.unstaged
                            } label: {
                                HStack {
                                    Text(item.status).font(.system(.caption, design: .monospaced)).foregroundStyle(tint(item.tone))
                                    Text(ShellSafety.sanitizeForDisplay(item.path)).lineLimit(1)
                                    Spacer()
                                }.padding(4).frame(maxWidth: .infinity)
                                    .background(selected?.id == item.id ? DS.Color.accent.opacity(0.15) : .clear)
                            }.buttonStyle(DSMenuRowStyle())
                        }
                    }
                }.frame(height: 170)
                if snapshot.limited { Text(L10n.shared.conversationLimited).font(.caption2).foregroundStyle(.orange) }
                if let selected {
                    Picker("", selection: $staged) {
                        if selected.unstaged { Text(L10n.shared.gitReviewUnstaged).tag(false) }
                        if selected.staged { Text(L10n.shared.gitReviewStaged).tag(true) }
                    }.pickerStyle(.segmented).labelsHidden()
                    if !patch.isEmpty { TextFileView(text: patch, highlightLine: nil, highlightColumn: nil) }
                    else { Spacer() }
                } else if snapshot.changes.isEmpty {
                    Text(L10n.shared.gitReviewEmpty).foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else {
                    Text(L10n.shared.gitReviewChoose).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else { Spacer() }
            if loading { ProgressView().controlSize(.small) }
            if failed { Text(L10n.shared.gitReviewUnavailable).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(L10n.shared.privacyClose) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(14).frame(width: 650, height: 560)
        .task(id: revision) {
            loading = true
            failed = false
            selected = nil
            patch = ""
            let worker = Task.detached(priority: .utility) { try GitReviewReader.snapshot(directory: directory) }
            let result = await withTaskCancellationHandler(operation: { await worker.result }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            loading = false
            switch result {
            case .success(let value): snapshot = value
            case .failure: snapshot = nil; failed = true
            }
        }
        .task(id: selection) {
            patch = ""
            guard let snapshot, let selected else { return }
            loading = true
            failed = false
            let isStaged = staged
            let worker = Task.detached(priority: .utility) { try GitReviewReader.patch(snapshot: snapshot, change: selected, staged: isStaged) }
            let result = await withTaskCancellationHandler(operation: { await worker.result }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            loading = false
            switch result {
            case .success(let value): patch = value
            case .failure: failed = true
            }
        }
    }

    private func tint(_ tone: GitReviewChange.Tone) -> Color {
        switch tone {
        case .added: return DS.Color.statusDone
        case .modified: return DS.Color.statusWorking
        case .deleted: return .red
        }
    }
}
