import AppKit

@MainActor
enum FileAccessHelp {
    static func showHelp(for issue: FileAccessIssue? = nil,
                         present: ((String, String, [String]) -> Int)? = nil,
                         open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        let options = FileAccessSettings.options(for: issue)
        let buttons = options.map {
            $0 == .filesAndFolders ? L10n.shared.fileAccessFolders : L10n.shared.fileAccessFullDiskOptional
        } + [L10n.shared.close]
        let message = issue.map { L10n.shared.fileAccessMessage($0) } ?? L10n.shared.fileAccessIntroduction
        let response: Int
        if let present { response = present(L10n.shared.fileAccessTitle, message, buttons) }
        else {
            SessionStore.shared.setDialogVisible(true, owner: "fileAccessHelp")
            defer { SessionStore.shared.setDialogVisible(false, owner: "fileAccessHelp") }
            let alert = NSAlert()
            alert.messageText = L10n.shared.fileAccessTitle
            alert.informativeText = message
            alert.alertStyle = .informational
            for title in buttons { alert.addButton(withTitle: title) }
            response = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        }
        guard options.indices.contains(response) else { return }
        _ = open(options[response].url)
    }
}
