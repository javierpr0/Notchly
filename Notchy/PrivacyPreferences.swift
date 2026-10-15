import Foundation

extension Notification.Name {
    nonisolated static let notchlyPrivacyChanged = Notification.Name("NotchlyPrivacyChanged")
}

nonisolated final class PrivacyPreferences: @unchecked Sendable {
    static let shared = PrivacyPreferences(defaults: .standard)
    static let defaultsKey = "historyPrivacyPreferences"

    enum Control { case terminalOutput, commands, zshImport }

    struct Values: Codable, Equatable, Sendable {
        var terminalOutput = false
        var commands = false
        var zshImport = false
    }

    struct Snapshot: Sendable {
        var values: Values
        var isErasing = false
        var historyEpoch = UUID()
        var commandEpoch = UUID()
    }

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private var state: Snapshot
    private var initialized: Bool

    init(defaults: UserDefaults? = nil, initial: Values = Values()) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: Self.defaultsKey)
        let decoded = saved.flatMap { try? JSONDecoder().decode(Values.self, from: $0) }
        state = Snapshot(values: decoded ?? initial)
        // Malformed stored preferences fail closed instead of restoring legacy capture.
        initialized = defaults?.object(forKey: Self.defaultsKey) != nil || defaults == nil
    }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func initializeIfNeeded(at root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchly")) async {
        if lock.withLock({ initialized }) { return }
        let legacy = await Task.detached(priority: .utility) { [defaults] in
            defaults?.data(forKey: "persistedSessions") != nil ||
                ["sessions.json", "history", "commands"].contains {
                    FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
                }
        }.value
        let changed = lock.withLock {
            guard !initialized else { return false }
            replace(Values(terminalOutput: legacy, commands: legacy, zshImport: false))
            return true
        }
        if changed { notify() }
    }

    func set(_ enabled: Bool, for control: Control) {
        lock.withLock {
            guard !state.isErasing else { return }
            var next = state.values
            switch control {
            case .terminalOutput: next.terminalOutput = enabled
            case .commands: next.commands = enabled
            case .zshImport: next.zshImport = enabled
            }
            replace(next)
        }
        notify()
    }

    func disableForErasure() {
        lock.withLock {
            replace(Values())
            state.isErasing = true
            state.historyEpoch = UUID()
            state.commandEpoch = UUID()
        }
        notify()
    }

    func finishErasure() {
        lock.withLock {
            state.isErasing = false
            state.historyEpoch = UUID()
            state.commandEpoch = UUID()
        }
        notify()
    }

    private func replace(_ next: Values) {
        initialized = true
        if state.values.terminalOutput != next.terminalOutput { state.historyEpoch = UUID() }
        if state.values.commands != next.commands || state.values.zshImport != next.zshImport { state.commandEpoch = UUID() }
        state.values = next
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(state.values) { defaults?.set(data, forKey: Self.defaultsKey) }
    }

    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .notchlyPrivacyChanged, object: self) }
    }
}
