import SwiftUI

struct PrivacyControlsView: View {
    @Bindable var sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var values = PrivacyPreferences.shared.snapshot.values
    @State private var confirmHistoryDeletion = false
    @State private var confirmBackupDeletion = false
    @State private var isDeleting = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.shared.privacyTitle).font(.headline)
            Toggle(L10n.shared.privacyOutput, isOn: binding(.terminalOutput, keyPath: \.terminalOutput))
            Toggle(L10n.shared.privacyCommands, isOn: binding(.commands, keyPath: \.commands))
            Toggle(L10n.shared.privacyZsh, isOn: binding(.zshImport, keyPath: \.zshImport))
            Text(L10n.shared.privacyCaptureHint)
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Button(L10n.shared.privacyEraseHistory, role: .destructive) { confirmHistoryDeletion = true }
            Text(L10n.shared.privacyEraseHistoryHint)
                .font(.caption).foregroundStyle(.secondary)
            Button(L10n.shared.privacyEraseBackups, role: .destructive) { confirmBackupDeletion = true }
            Text(L10n.shared.privacyEraseBackupsHint)
                .font(.caption).foregroundStyle(.secondary)
            if isDeleting { ProgressView().controlSize(.small) }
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
        .onReceive(NotificationCenter.default.publisher(for: .notchlyPrivacyChanged)) { _ in
            values = PrivacyPreferences.shared.snapshot.values
            Task { await AutocompleteEngine.shared.clearCache() }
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
        })
    }

    private func erase(backups: Bool) {
        isDeleting = true
        status = ""
        Task {
            do {
                if backups { try await sessionStore.eraseRecoveryBackups() }
                else { try await PrivacyDataDeletion.eraseHistoryAndCommands() }
                status = backups ? L10n.shared.privacyBackupsErased : L10n.shared.privacyHistoryErased
            } catch {
                status = L10n.shared.privacyEraseFailed
            }
            values = PrivacyPreferences.shared.snapshot.values
            isDeleting = false
        }
    }
}
