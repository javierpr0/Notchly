import AppKit
import Foundation
import CryptoKit
import os

private nonisolated let logger = Logger(subsystem: "com.emac.notchly", category: "ProjectConfig")

/// Per-project configuration loaded from `.notchy.json` in the project root.
///
/// Example `.notchy.json`:
/// ```json
/// {
///   "shell": "/bin/bash",
///   "command": "npm run dev",
///   "env": {
///     "NODE_ENV": "development",
///     "PORT": "3000"
///   }
/// }
/// ```
///
/// `.notchy.json` can launch arbitrary shells, set environment variables, and
/// run arbitrary commands. Cloning a repo with a malicious `.notchy.json` would
/// otherwise allow code execution as soon as Notchly opens the directory, so
/// each project must be explicitly trusted by the user before its config is
/// applied. Trust is persisted by canonical path and content fingerprint; defaults (no .notchy.json)
/// require no prompt.
nonisolated struct ProjectConfig: Codable, Equatable, Sendable {
    var shell: String?
    var command: String?
    var env: [String: String]?

    /// Reads the raw config without applying any trust check. Callers should
    /// only use this when they have already verified the project is trusted
    /// (e.g. via `ProjectTrustStore.loadTrustedConfig(from:)`).
    static func loadRaw(from directory: String) -> ProjectConfig? {
        inspect(from: directory)?.config
    }

    static func inspect(from directory: String) -> ProjectConfigSnapshot? {
        let canonical = URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath().path
        let file = URL(fileURLWithPath: canonical).appendingPathComponent(".notchy.json")
        guard let data = try? BoundedFileIO.read(at: file, maxBytes: 64 * 1024) else { return nil }
        do {
            let config = try JSONDecoder().decode(ProjectConfig.self, from: data)
            let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return ProjectConfigSnapshot(canonicalDirectory: canonical, fingerprint: fingerprint, config: config)
        } catch {
            logger.error("Failed to decode .notchy.json: \(error.localizedDescription)")
            return nil
        }
    }

}

nonisolated struct ProjectConfigSnapshot: Equatable, Sendable {
    let canonicalDirectory: String
    let fingerprint: String
    let config: ProjectConfig
}

nonisolated enum ProjectTrustDecision: Equatable { case trust, skip, dismiss }

enum ProjectTrustStore {
    static let trustedKey = "trustedProjectConfigFingerprints"
    static let dismissedKey = "dismissedProjectConfigFingerprints"
    private static var isPrompting = false

    @MainActor
    static func loadTrustedConfig(from directory: String, defaults: UserDefaults = .standard,
                                  prompt: (@MainActor (ProjectConfigSnapshot) async -> ProjectTrustDecision)? = nil,
                                  isCurrent: () -> Bool = { true }) async -> ProjectConfig? {
        guard !Task.isCancelled, isCurrent() else { return nil }
        let inspected = await Task.detached(priority: .userInitiated) { ProjectConfig.inspect(from: directory) }.value
        guard !Task.isCancelled, isCurrent(), let snapshot = inspected else { return nil }
        let canonical = snapshot.canonicalDirectory
        if fingerprints(in: defaults, key: trustedKey)[canonical] == snapshot.fingerprint { return snapshot.config }
        if fingerprints(in: defaults, key: dismissedKey)[canonical] == snapshot.fingerprint { return nil }
        guard !isPrompting else { return nil }
        isPrompting = true
        defer { isPrompting = false }

        let response: ProjectTrustDecision
        if let prompt { response = await prompt(snapshot) }
        else { response = showPrompt(for: snapshot) }
        guard !Task.isCancelled, isCurrent() else { return nil }
        let rechecked = await Task.detached(priority: .userInitiated) { ProjectConfig.inspect(from: directory) }.value
        guard !Task.isCancelled, isCurrent(), rechecked == snapshot else { return nil }

        var trusted = fingerprints(in: defaults, key: trustedKey)
        var dismissed = fingerprints(in: defaults, key: dismissedKey)
        switch response {
        case .trust:
            trusted[canonical] = snapshot.fingerprint
            dismissed.removeValue(forKey: canonical)
        case .dismiss:
            trusted.removeValue(forKey: canonical)
            dismissed[canonical] = snapshot.fingerprint
        case .skip:
            return nil
        }
        defaults.set(trusted, forKey: trustedKey)
        defaults.set(dismissed, forKey: dismissedKey)
        return response == .trust ? snapshot.config : nil
    }

    @MainActor
    static func revokeTrust(for directory: String, defaults: UserDefaults = .standard) async {
        let canonical = await Task.detached {
            URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath().path
        }.value
        var trusted = fingerprints(in: defaults, key: trustedKey)
        trusted.removeValue(forKey: canonical)
        defaults.set(trusted, forKey: trustedKey)
    }

    private static func fingerprints(in defaults: UserDefaults, key: String) -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private static func showPrompt(for snapshot: ProjectConfigSnapshot) -> ProjectTrustDecision {
        let alert = NSAlert()
        alert.messageText = "Trust this version of the project's launch config?"
        alert.informativeText = trustPromptBody(for: snapshot.canonicalDirectory, config: snapshot.config)
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Trust & Apply")
        alert.addButton(withTitle: "Open Without Config")
        alert.addButton(withTitle: "Don't Ask Again for This Version")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .trust
        case .alertThirdButtonReturn: return .dismiss
        default: return .skip
        }
    }

    private static func trustPromptBody(for directory: String, config: ProjectConfig) -> String {
        var lines = ["Project: \(directory)"]
        if let shell = config.shell { lines.append("Shell: \(shell)") }
        if let command = config.command { lines.append("Command: \(truncateForDisplay(command))") }
        if let env = config.env, !env.isEmpty {
            // Show full key=value pairs, not just key names: an env value is
            // where a hijack hides (e.g. a path pointing at a malicious rc
            // file). Showing only keys let a dangerous value stay invisible.
            lines.append("Env:")
            for key in env.keys.sorted() {
                lines.append("  \(key)=\(truncateForDisplay(env[key] ?? ""))")
            }
        }
        lines.append("")
        lines.append("Untrusted .notchy.json files can run arbitrary code. Only trust configurations you wrote or audited. Changes require approval again.")
        return lines.joined(separator: "\n")
    }

    /// Caps a single displayed field so a deliberately long value can't push
    /// the rest of the dialog (and the security warning) off-screen.
    private static func truncateForDisplay(_ s: String, limit: Int = 200) -> String {
        let flattened = s.replacingOccurrences(of: "\n", with: "⏎")
        guard flattened.count > limit else { return flattened }
        return flattened.prefix(limit) + "… (+\(flattened.count - limit) chars)"
    }
}
