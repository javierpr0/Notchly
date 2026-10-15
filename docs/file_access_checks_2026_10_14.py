#!/usr/bin/env python3
"""Exercise the real permission-help presenter with injected actions and private preferences."""
from pathlib import Path
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
helper = (ROOT / 'Notchy/FileAccessHelp.swift').read_text()
app = (ROOT / 'Notchy/AppDelegate.swift').read_text()
assert 'FullDiskAccessChecker' not in app and 'FileAccessHelp' not in app
for forbidden in ['TCC.db', 'Library/Mail', 'Safari/Bookmarks.plist', 'didBecomeActiveNotification',
                  'FileHandle', 'FileManager', 'Process(', 'Task(', 'relaunchApp', 'promptIfNeeded']:
    assert forbidden not in helper, forbidden

with tempfile.TemporaryDirectory(prefix='notchly-file-access-') as temporary:
    folder = Path(temporary)
    suite = 'NotchlyFileAccessFixture.' + uuid.uuid4().hex
    localization = (ROOT / 'Notchy/Localization.swift').read_text().replace(
        'UserDefaults.standard', 'UserDefaults(suiteName: "' + suite + '")!')
    (folder / 'Localization.swift').write_text(localization)
    (folder / 'main.swift').write_text(r'''
import Foundation
import AppKit
import Darwin

@MainActor final class SessionStore {
    static let shared = SessionStore()
    func setDialogVisible(_ visible: Bool, owner: String) { preconditionFailure("real modal path executed") }
}

await MainActor.run {
    let url = URL(fileURLWithPath: "/fixture/private/data.txt")
    let privacy = FileAccessIssue.from(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)), operation: .preview, url: url)!
    let permissions = FileAccessIssue.from(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)), operation: .preview, url: url)!
    for language in AppLanguage.allCases {
        L10n.shared.language = language
        var opened: [URL] = []
        let opener: (URL) -> Bool = { opened.append($0); return true }
        FileAccessHelp.showHelp(present: { _, _, buttons in
            precondition(buttons == [L10n.shared.fileAccessFolders, L10n.shared.close])
            return 1
        }, open: opener)
        precondition(opened.isEmpty)
        FileAccessHelp.showHelp(for: permissions, present: { _, text, buttons in
            precondition(text.contains(url.path) && text.contains(L10n.shared.fileAccessPermissionsHint))
            precondition(buttons == [L10n.shared.close])
            return 0
        }, open: opener)
        precondition(opened.isEmpty)
        for selected in [-1, 0, 1, 2, 999] {
            opened = []
            FileAccessHelp.showHelp(for: privacy, present: { _, text, buttons in
                precondition(text.contains(url.path) && text.contains(L10n.shared.fileAccessOperation(.preview)))
                precondition(buttons == [L10n.shared.fileAccessFolders, L10n.shared.fileAccessFullDiskOptional, L10n.shared.close])
                return selected
            }, open: opener)
            let expected = selected == 0 ? [FileAccessSettings.filesAndFolders.url] : selected == 1 ? [FileAccessSettings.fullDiskAccess.url] : []
            precondition(opened == expected)
        }
        var failedOpenAttempts = 0
        FileAccessHelp.showHelp(for: privacy, present: { _, _, _ in 1 }, open: { _ in
            failedOpenAttempts += 1
            return false
        })
        precondition(failedOpenAttempts == 1)
    }
}
print("NO_LAUNCH_OR_GLOBAL_PROBES=pass")
print("CONTEXTUAL_PERMISSION_HELP_EN_ES=pass")
print("SETTINGS_ONLY_AFTER_EXPLICIT_ACTION=pass")
print("NO_AUTOMATIC_RETRY_OR_RESTART=pass")
'''+ '\nUserDefaults(suiteName: "' + suite + '")!.removePersistentDomain(forName: "' + suite + '")\n')
    executable = folder / 'probe'
    subprocess.run(['xcrun', 'swiftc', str(ROOT / 'Notchy/FileAccessIssue.swift'),
                    str(ROOT / 'Notchy/FileAccessHelp.swift'), str(folder / 'Localization.swift'),
                    str(folder / 'main.swift'), '-o', str(executable)],
                   check=True, capture_output=True, text=True, timeout=90)
    print(subprocess.check_output([str(executable)], text=True, timeout=15).strip())
