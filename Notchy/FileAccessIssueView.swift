import SwiftUI

struct FileAccessIssueView: View {
    let issue: FileAccessIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.shared.fileAccessOperation(issue.operation)).font(.caption.bold())
            Text(issue.path).font(.caption).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            Text(issue.offersFullDiskAccess ? L10n.shared.fileAccessPrivacyHint : L10n.shared.fileAccessPermissionsHint)
                .font(.caption).foregroundStyle(.secondary)
            Button(L10n.shared.fileAccessHelp) { FileAccessHelp.showHelp(for: issue) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
