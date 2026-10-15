import Foundation
import Darwin

nonisolated enum PrivacyDataDeletion {
    enum Scope { case history, commands, recoveryBackups }

    static func eraseHistoryAndCommands(privacy: PrivacyPreferences = .shared,
                                        history: SessionHistoryManager = .shared,
                                        commands: CommandStore = .shared,
                                        autocomplete: AutocompleteEngine = .shared) async throws {
        privacy.disableForErasure()
        defer { privacy.finishErasure() }
        var failure: Error?
        do { try await history.eraseStoredData() } catch { failure = error }
        do { try await commands.eraseStoredData() } catch { failure = error }
        await autocomplete.clearCache()
        if let failure { throw failure }
    }

    static func matches(_ name: String, scope: Scope) -> Bool {
        switch scope {
        case .history:
            return name.hasSuffix(".log") && UUID(uuidString: String(name.dropLast(4))) != nil
        case .commands:
            let stem = name.dropLast(5)
            return name.hasSuffix(".json") && stem.count == 64 && stem.allSatisfy { "0123456789abcdef".contains($0) }
        case .recoveryBackups:
            if name.hasPrefix("sessions.queue-recovery-"), name.hasSuffix(".json") {
                return UUID(uuidString: String(name.dropFirst("sessions.queue-recovery-".count).dropLast(5))) != nil
            }
            if name.hasPrefix("sessions.corrupt-"), name.hasSuffix(".json") {
                let stem = name.dropFirst("sessions.corrupt-".count).dropLast(5)
                return stem.count > 37 && UUID(uuidString: String(stem.suffix(36))) != nil
            }
            return false
        }
    }

    static func erase(in directory: URL, scope: Scope) throws {
        // Use the opened directory for both enumeration and unlink, even if its path is renamed.
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return }
        guard descriptor >= 0 else { throw BoundedFileIO.posixError(at: directory) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw BoundedFileIO.Failure.invalidFile
        }
        defer { closedir(stream) }
        var failure: Error?
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { failure = BoundedFileIO.posixError(at: directory) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard matches(name, scope: scope) else { continue }
            var item = stat()
            guard fstatat(descriptor, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                let code = errno
                if code != ENOENT { failure = BoundedFileIO.posixError(at: directory.appendingPathComponent(name), code: code) }
                continue
            }
            // Unlinking a symlink/FIFO removes only that entry. Never recursively remove directories.
            guard item.st_mode & S_IFMT != S_IFDIR else {
                failure = BoundedFileIO.Failure.invalidFile
                continue
            }
            if unlinkat(descriptor, name, 0) != 0 {
                let code = errno
                if code != ENOENT { failure = BoundedFileIO.posixError(at: directory.appendingPathComponent(name), code: code) }
            }
        }
        if let failure { throw failure }
    }
}
