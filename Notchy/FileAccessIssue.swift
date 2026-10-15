import Foundation
import Darwin

extension Notification.Name {
    nonisolated static let notchlyHistoryImportChanged = Notification.Name("NotchlyHistoryImportChanged")
}

nonisolated struct FileAccessIssue: Equatable, Sendable {
    enum Kind: Sendable { case privacyRestriction, filePermissions }
    enum Operation: Sendable {
        case preview, history, zshImport, sessionStorage, checkpoint, worktree, dataDeletion, recoveryBackups
    }

    let operation: Operation
    let path: String
    let kind: Kind

    var offersFullDiskAccess: Bool { kind == .privacyRestriction }

    static func from(_ error: Error, operation: Operation, url: URL) -> FileAccessIssue? {
        guard url.isFileURL, !(error is CancellationError) else { return nil }
        var current = error as NSError
        var visited = Set<ObjectIdentifier>()
        var permissionError = false
        for _ in 0..<8 {
            guard visited.insert(ObjectIdentifier(current)).inserted else { break }
            if current.domain == NSURLErrorDomain, current.code == NSURLErrorCancelled { return nil }
            if current.domain == NSPOSIXErrorDomain {
                switch current.code {
                case Int(EPERM): return FileAccessIssue(operation: operation, path: url.path, kind: .privacyRestriction)
                case Int(EACCES): return FileAccessIssue(operation: operation, path: url.path, kind: .filePermissions)
                default: return nil
                }
            }
            if current.domain == NSCocoaErrorDomain {
                if current.code == NSUserCancelledError { return nil }
                permissionError = permissionError || current.code == NSFileReadNoPermissionError || current.code == NSFileWriteNoPermissionError
            }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? Error else { break }
            current = underlying as NSError
        }
        return permissionError ? FileAccessIssue(operation: operation, path: url.path, kind: .filePermissions) : nil
    }
}

nonisolated enum FileAccessSettings: CaseIterable {
    case filesAndFolders, fullDiskAccess

    var url: URL {
        let pane = self == .filesAndFolders ? "Privacy_FilesAndFolders" : "Privacy_AllFiles"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }

    static func options(for issue: FileAccessIssue?) -> [Self] {
        guard let issue else { return [.filesAndFolders] }
        return issue.offersFullDiskAccess ? [.filesAndFolders, .fullDiskAccess] : []
    }
}
