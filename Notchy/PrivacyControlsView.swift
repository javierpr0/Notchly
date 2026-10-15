import SwiftUI

struct PrivacyControlsView: View {
    @Bindable var sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var values = PrivacyPreferences.shared.snapshot.values
    @State private var confirmHistoryDeletion = false
    @State private var confirmBackupDeletion = false
    @State private var isDeleting = false
    @State private var status = ""
    @State private var accessIssue: FileAccessIssue?
    @State private var importIssue: FileAccessIssue?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.shared.privacyTitle).font(.headline)
            Toggle(L10n.shared.privacyOutput, isOn: binding(.terminalOutput, keyPath: \.terminalOutput))
            Toggle(L10n.shared.privacyCommands, isOn: binding(.commands, keyPath: \.commands))
            Toggle(L10n.shared.privacyZsh, isOn: binding(.zshImport, keyPath: \.zshImport))
            Text(L10n.shared.privacyCaptureHint)
                .font(.caption).foregroundStyle(.secondary)
            if let importIssue, values.zshImport {
                FileAccessIssueView(issue: importIssue)
                Button(L10n.shared.fileAccessRetry) { retryImport() }
            }
            Divider()
            Button(L10n.shared.privacyEraseHistory, role: .destructive) { confirmHistoryDeletion = true }
            Text(L10n.shared.privacyEraseHistoryHint)
                .font(.caption).foregroundStyle(.secondary)
            Button(L10n.shared.privacyEraseBackups, role: .destructive) { confirmBackupDeletion = true }
            Text(L10n.shared.privacyEraseBackupsHint)
                .font(.caption).foregroundStyle(.secondary)
            if isDeleting { ProgressView().controlSize(.small) }
            if let accessIssue { FileAccessIssueView(issue: accessIssue) }
            if !status.isEmpty { Text(status).font(.caption).accessibilityLabel(status) }
            HStack {
                Spacer()
                Button(L10n.shared.privacyClose) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(isDeleting)
        .interactiveDismissDisabled(isDeleting)
        .task { await refreshImportIssue() }
        .onReceive(NotificationCenter.default.publisher(for: .notchlyHistoryImportChanged, object: CommandStore.shared)) { _ in
            Task { await refreshImportIssue() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .notchlyPrivacyChanged)) { _ in
            values = PrivacyPreferences.shared.snapshot.values
            importIssue = nil
            Task {
                await refreshImportIssue()
                await AutocompleteEngine.shared.clearCache()
            }
        }
        .alert(L10n.shared.privacyEraseHistory, isPresented: $confirmHistoryDeletion) {
            Button(L10n.shared.privacyDelete, role: .destructive) { erase(backups: false) }
            Button(L10n.shared.cancel, role: .cancel) {}
        } message: { Text(L10n.shared.privacyEraseHistoryHint) }
        .alert(L10n.shared.privacyEraseBackups, isPresented: $confirmBackupDeletion) {
            Button(L10n.shared.privacyDelete, role: .destructive) { erase(backups: true) }
            Button(L10n.shared.cancel, role: .cancel) {}
        } message: { Text(L10n.shared.privacyEraseBackupsConfirmation) }
    }

    private func binding(_ control: PrivacyPreferences.Control, keyPath: WritableKeyPath<PrivacyPreferences.Values, Bool>) -> Binding<Bool> {
        Binding(get: { values[keyPath: keyPath] }, set: { enabled in
            PrivacyPreferences.shared.set(enabled, for: control)
            values = PrivacyPreferences.shared.snapshot.values
            status = ""
            if control == .zshImport, enabled { retryImport() }
        })
    }

    private func refreshImportIssue() async {
        let epoch = PrivacyPreferences.shared.snapshot.commandEpoch
        let issue = await CommandStore.shared.importIssue()
        guard !Task.isCancelled, PrivacyPreferences.shared.snapshot.commandEpoch == epoch else { return }
        importIssue = issue
    }

    private func retryImport() {
        guard values.zshImport else { return }
        let session = sessionStore.activeSession
        let directory = session?.projectPath ?? session?.workingDirectory ?? NSHomeDirectory()
        CommandStore.shared.importHistoryIfNeeded(for: directory, retry: true)
    }

    private func erase(backups: Bool) {
        isDeleting = true
        status = ""
        accessIssue = nil
        Task {
            do {
                if backups { try await sessionStore.eraseRecoveryBackups() }
                else { try await PrivacyDataDeletion.eraseHistoryAndCommands() }
                status = backups ? L10n.shared.privacyBackupsErased : L10n.shared.privacyHistoryErased
            } catch {
                status = L10n.shared.privacyEraseFailed
                let path = (error as NSError).userInfo[NSFilePathErrorKey] as? String
                let url = path.map { URL(fileURLWithPath: $0) } ?? SessionPersistence.fileURL.deletingLastPathComponent()
                accessIssue = FileAccessIssue.from(error, operation: backups ? .recoveryBackups : .dataDeletion, url: url)
            }
            values = PrivacyPreferences.shared.snapshot.values
            isDeleting = false
        }
    }
}
