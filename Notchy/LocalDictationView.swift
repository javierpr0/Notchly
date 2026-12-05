import SwiftUI

struct LocalDictationView: View {
    let paneId: UUID
    let instanceId: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var controller = LocalDictationController()
    @State private var confirmRelease = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.shared.dictation).font(.headline)
            Text(L10n.shared.dictationHint).font(.caption).foregroundStyle(.secondary)
            if !controller.supported || (controller.loaded && controller.models.isEmpty) {
                Text(L10n.shared.dictationUnavailable).font(.caption).foregroundStyle(.secondary)
            } else if controller.models.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                Picker("", selection: $controller.selected) {
                    ForEach(controller.models) { model in Text(model.label).tag(model.id) }
                }.labelsHidden().disabled(controller.phase != .idle && controller.phase != .ready)
                if let model = controller.selectedModel {
                    HStack {
                        Text(model.installed ? L10n.shared.dictationInstalled : L10n.shared.dictationNotInstalled)
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !model.installed {
                            Button(L10n.shared.dictationDownload) { controller.install() }
                                .disabled(controller.phase != .idle && controller.phase != .ready)
                        }
                        if model.reserved {
                            Button(L10n.shared.dictationRelease) { confirmRelease = true }
                                .disabled(controller.phase != .idle && controller.phase != .ready)
                        }
                    }
                    if model.reserved { Text(L10n.shared.dictationReleaseHint).font(.caption2).foregroundStyle(.secondary) }
                }
                if controller.phase == .installing {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        if let progress = controller.progress { ProgressView(value: progress.fractionCompleted) }
                        else { ProgressView() }
                    }
                }
                HStack {
                    if controller.phase == .recording {
                        Circle().fill(.red).frame(width: 8, height: 8)
                        Text(L10n.shared.dictationRecording).font(.caption.weight(.medium)).foregroundStyle(.red)
                        Button(L10n.shared.dictationStop) { controller.stop() }
                    } else if controller.phase == .idle || controller.phase == .ready {
                        Button(L10n.shared.dictationRecord) { controller.start() }
                            .disabled(controller.selectedModel?.installed != true)
                    } else if controller.phase != .installing { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(L10n.shared.cancel) { controller.cancel() }
                        .disabled(controller.phase == .idle)
                }
                if controller.phase == .ready {
                    TextEditor(text: $controller.text).font(.system(size: 12)).frame(height: 105)
                    Button(L10n.shared.dictationInsert) {
                        if TerminalManager.shared.insertDictation(controller.text, paneId: paneId, instanceId: instanceId) {
                            controller.cancel()
                            dismiss()
                        } else { controller.error = true }
                    }.buttonStyle(.borderedProminent)
                        .disabled(DictationInsertionPolicy.packet(controller.text, bracketed: false) == nil)
                }
                if let processing = controller.processingSeconds {
                    Text(String(format: "%.1fs audio · %.2fs processing · %.1f MiB", controller.recordedSeconds,
                                processing, Double(controller.recordedBytes) / 1_048_576)).font(.caption2).foregroundStyle(.secondary)
                }
                if let installation = controller.installationSeconds {
                    Text(String(format: "%.1fs", installation)).font(.caption2).foregroundStyle(.secondary)
                    if let delta = controller.storageDelta {
                        Text(L10n.shared.dictationStorage + ": " + ByteCountFormatter.string(fromByteCount: delta, countStyle: .file))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if controller.error { Text(L10n.shared.dictationFailed).font(.caption2).foregroundStyle(.orange) }
            }
        }
        .padding(14).frame(width: 390)
        .task { await controller.load() }
        .onDisappear { controller.cancel() }
        .alert(L10n.shared.dictationRelease, isPresented: $confirmRelease) {
            Button(L10n.shared.dictationRelease, role: .destructive) { controller.release() }
            Button(L10n.shared.cancel, role: .cancel) {}
        } message: { Text(L10n.shared.dictationReleaseHint) }
    }
}
