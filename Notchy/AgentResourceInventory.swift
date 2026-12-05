import Foundation
import Darwin

nonisolated struct AgentResource: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case skill, plugin }
    enum State: String, Sendable { case available, shadowed, enabled, disabled, configured, unavailable }

    let id: String
    let name: String
    let description: String
    let origin: String
    let scope: String
    let kind: Kind
    let state: State
}

nonisolated struct AgentResourceReport: Sendable {
    let resources: [AgentResource]
    let partial: Bool
}

nonisolated enum AgentResourceScanner {
    static let supported: [AgentProvider] = [.claude, .codex, .openCode, .hermes]

    private struct Root {
        let path: URL
        let scope: String
        let boundary: URL
        let prefix: String?
    }

    private static func canonical(_ url: URL) -> URL { ExternalSessionRoots.canonical(url) }
    private static func inside(_ path: URL, _ root: URL) -> Bool {
        path.path == root.path || path.path.hasPrefix(root.path == "/" ? "/" : root.path + "/")
    }

    private static func regularDirectory(_ path: URL) -> Bool {
        var info = stat()
        return lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    static func scan(project: URL, home: URL, environment: [String: String], provider: AgentProvider,
                     includeSystemRoots: Bool = true) throws -> AgentResourceReport {
        guard supported.contains(provider) else { return AgentResourceReport(resources: [], partial: true) }
        let home = canonical(home), project = canonical(project)
        func configured(_ key: String, fallback: URL) -> URL {
            if let path = environment[key], path.hasPrefix("/") { return canonical(URL(fileURLWithPath: path)) }
            return canonical(fallback)
        }
        let claude = configured("CLAUDE_CONFIG_DIR", fallback: home.appendingPathComponent(".claude"))
        let codex = configured("CODEX_HOME", fallback: home.appendingPathComponent(".codex"))
        let hermes = configured("HERMES_HOME", fallback: home.appendingPathComponent(".hermes"))
        let xdg = configured("XDG_CONFIG_HOME", fallback: home.appendingPathComponent(".config"))
        let openCode = configured("OPENCODE_CONFIG_DIR", fallback: xdg.appendingPathComponent("opencode"))
        var ancestors: [URL] = [project]
        var current = project
        for _ in 0..<31 {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) { break }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            ancestors.append(parent)
            current = parent
        }
        if !FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) { ancestors = [project] }
        let projectRoot = ancestors.last ?? project
        var roots: [Root] = []
        func add(_ path: URL, _ scope: String, _ boundary: URL, prefix: String? = nil) {
            roots.append(Root(path: path, scope: scope, boundary: boundary, prefix: prefix))
        }

        for ancestor in ancestors { add(ancestor.appendingPathComponent(".agents/skills"), "project", projectRoot) }
        add(home.appendingPathComponent(".agents/skills"), "user", home)
        switch provider {
        case .claude:
            for ancestor in ancestors { add(ancestor.appendingPathComponent(".claude/skills"), "project", projectRoot) }
            add(claude.appendingPathComponent("skills"), "user", claude)
            if includeSystemRoots {
                let managed = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode")
                add(managed.appendingPathComponent(".claude/skills"), "managed", managed)
            }
        case .codex:
            for ancestor in ancestors { add(ancestor.appendingPathComponent(".codex/skills"), "project", projectRoot) }
            add(codex.appendingPathComponent("skills"), "user", codex)
            add(codex.appendingPathComponent("skills/.system"), "system", codex)
            if includeSystemRoots { add(URL(fileURLWithPath: "/etc/codex/skills"), "admin", URL(fileURLWithPath: "/etc/codex")) }
        case .openCode:
            for ancestor in ancestors { add(ancestor.appendingPathComponent(".opencode/skills"), "project", projectRoot) }
            add(home.appendingPathComponent(".opencode/skills"), "user", home)
            add(xdg.appendingPathComponent("opencode/skills"), "user", xdg)
            add(openCode.appendingPathComponent("skills"), "custom", openCode)
        case .hermes:
            // Project Hermes roots are trusted only by the CLI's own configuration.
            add(hermes.appendingPathComponent("skills"), "user", hermes)
        default: break
        }

        var partial = false
        var plugins: [AgentResource] = []
        switch provider {
        case .claude:
            let settings = [claude.appendingPathComponent("settings.json")] + ancestors.reversed().flatMap {
                [$0.appendingPathComponent(".claude/settings.json"), $0.appendingPathComponent(".claude/settings.local.json")]
            }
            var enabled: [String: Bool] = [:]
            for path in settings {
                guard path.path == settings.first?.path || inside(canonical(path), projectRoot) else { partial = true; continue }
                if let row = readJSON(path, partial: &partial)?["enabledPlugins"] as? [String: Bool] {
                    enabled.merge(row) { _, value in value }
                }
            }
            if includeSystemRoots,
               let row = readJSON(URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json"), partial: &partial)?["enabledPlugins"] as? [String: Bool] {
                enabled.merge(row) { _, value in value }
            }
            let installed = readJSON(claude.appendingPathComponent("plugins/installed_plugins.json"), partial: &partial)?["plugins"] as? [String: [[String: Any]]] ?? [:]
            for name in installed.keys.sorted().prefix(300) {
                try Task.checkCancellation()
                guard validPlugin(name), let entries = installed[name] else { continue }
                for entry in entries.prefix(10) {
                    if plugins.count >= 500 { partial = true; break }
                    let scope = entry["scope"] as? String ?? "user"
                    if scope == "project" || scope == "local" {
                        guard let path = entry["projectPath"] as? String, path.hasPrefix("/"),
                              inside(project, canonical(URL(fileURLWithPath: path))) else { continue }
                    }
                    guard let raw = entry["installPath"] as? String, raw.hasPrefix("/"), raw.utf8.count <= 4096 else { partial = true; continue }
                    let path = canonical(URL(fileURLWithPath: raw))
                    let allowed = inside(path, claude) || inside(path, home)
                    let exists = allowed && regularDirectory(path)
                    let state: AgentResource.State = exists ? (enabled[name].map { $0 ? .enabled : .disabled } ?? .configured) : .unavailable
                    let description = exists ? pluginDescription(path, provider: provider, partial: &partial) : ""
                    plugins.append(AgentResource(id: "plugin:" + name + ":" + path.path, name: name, description: description,
                                                 origin: path.path, scope: scope, kind: .plugin, state: state))
                    if exists && enabled[name] != false { add(path.appendingPathComponent("skills"), "plugin", path, prefix: name) }
                }
            }
            for (name, value) in enabled.sorted(by: { $0.key < $1.key }).prefix(300) where installed[name] == nil && validPlugin(name) {
                plugins.append(AgentResource(id: "configured:" + name, name: name, description: "", origin: "settings.json",
                                             scope: "configured", kind: .plugin, state: value ? .unavailable : .disabled))
            }
        case .codex:
            var configuredPlugins: [String: Bool] = [:]
            let configs = [codex.appendingPathComponent("config.toml")] + ancestors.reversed().map { $0.appendingPathComponent(".codex/config.toml") }
            for path in configs {
                guard let text = readText(path, max: 1024 * 1024, partial: &partial) else { continue }
                configuredPlugins.merge(codexPlugins(text)) { _, value in value }
            }
            for (name, enabled) in configuredPlugins.sorted(by: { $0.key < $1.key }).prefix(300) {
                try Task.checkCancellation()
                let parts = name.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ segment(String($0)) }) else { partial = true; continue }
                let base = codex.appendingPathComponent("plugins/cache").appendingPathComponent(String(parts[1])).appendingPathComponent(String(parts[0]))
                guard inside(canonical(base), codex) else { partial = true; continue }
                var version: URL?
                if let children = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) {
                    for (index, element) in children.enumerated() {
                        if index >= 500 { partial = true; break }
                        guard let item = element as? URL, regularDirectory(item), inside(canonical(item), codex),
                              segment(item.lastPathComponent) else { continue }
                        if version == nil || item.lastPathComponent.localizedStandardCompare(version?.lastPathComponent ?? "") == .orderedDescending {
                            version = item
                        }
                    }
                }
                let state: AgentResource.State = enabled ? (version == nil ? .unavailable : .enabled) : .disabled
                let description = version.map { pluginDescription($0, provider: provider, partial: &partial) } ?? ""
                plugins.append(AgentResource(id: "plugin:" + name, name: name, description: description,
                                             origin: version?.path ?? base.path, scope: "configured", kind: .plugin, state: state))
                if enabled, let version { add(version.appendingPathComponent("skills"), "plugin", version, prefix: name) }
            }
        case .openCode:
            var configs: [(URL, Bool)] = [
                (xdg.appendingPathComponent("opencode/opencode.json"), true),
                (xdg.appendingPathComponent("opencode/opencode.jsonc"), true),
                (openCode.appendingPathComponent("opencode.json"), true),
                (openCode.appendingPathComponent("opencode.jsonc"), true)
            ]
            if let file = environment["OPENCODE_CONFIG"], file.hasPrefix("/") { configs.append((URL(fileURLWithPath: file), true)) }
            configs += ancestors.reversed().flatMap {
                [($0.appendingPathComponent("opencode.json"), false), ($0.appendingPathComponent("opencode.jsonc"), false)]
            }
            var configuredNames: Set<String> = []
            for (path, user) in configs {
                guard user || inside(canonical(path), projectRoot) else { partial = true; continue }
                guard let config = readJSON(path, partial: &partial) else { continue }
                if let paths = (config["skills"] as? [String: Any])?["paths"] as? [String] {
                    for raw in paths.prefix(100) {
                        guard raw.utf8.count <= 4096, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { partial = true; continue }
                        let expanded = raw.hasPrefix("~/") ? home.appendingPathComponent(String(raw.dropFirst(2))) :
                            (raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : path.deletingLastPathComponent().appendingPathComponent(raw))
                        let path = canonical(expanded)
                        guard user || inside(path, projectRoot) else { partial = true; continue }
                        add(path, "custom", user ? path : projectRoot)
                    }
                }
                for raw in (config["plugin"] as? [String] ?? []).prefix(300) {
                    guard validPlugin(raw) else { partial = true; continue }
                    if plugins.count >= 500 { partial = true; break }
                    if configuredNames.insert(raw).inserted {
                        plugins.append(AgentResource(id: "plugin:" + raw, name: raw, description: "",
                                                     origin: path.lastPathComponent, scope: user ? "user" : "project",
                                                     kind: .plugin, state: .configured))
                    }
                }
            }
        default: break
        }

        var resources: [AgentResource] = []
        var seenRoots: Set<String> = []
        var seenFiles: Set<String> = []
        var names: Set<String> = []
        var visited = 0
        for root in roots {
            try Task.checkCancellation()
            let start = canonical(root.path)
            let boundary = canonical(root.boundary)
            guard inside(start, boundary) else { partial = true; continue }
            guard seenRoots.insert(start.path).inserted else { continue }
            var pending = [(start, 0)]
            var directories: Set<String> = []
            while let (directory, depth) = pending.popLast() {
                try Task.checkCancellation()
                guard directories.insert(directory.path).inserted, regularDirectory(directory) else { continue }
                let skillFile = ["SKILL.md", "skill.md"].map { directory.appendingPathComponent($0) }.first {
                    var info = stat()
                    return lstat($0.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                }
                if let file = skillFile {
                    guard seenFiles.insert(file.path).inserted else { continue }
                    do {
                        let bytes = try BoundedFileIO.read(at: file, maxBytes: 16 * 1024, allowPrefix: true)
                        let (name, description) = frontmatter(String(decoding: bytes, as: UTF8.self), fallback: directory.lastPathComponent)
                        if !name.isEmpty {
                            let title = root.prefix.map { $0 + ":" + name } ?? name
                            let preferred = names.insert(title).inserted
                            resources.append(AgentResource(id: file.path, name: title, description: description,
                                origin: file.path, scope: root.scope, kind: .skill, state: preferred ? .available : .shadowed))
                        }
                    } catch { partial = true }
                } else if depth < 6 {
                    guard let children = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { partial = true; continue }
                    var folders: [(URL, Int)] = []
                    for case let child as URL in children {
                        visited += 1
                        if visited > 5_000 { partial = true; break }
                        let resolved = canonical(child)
                        if !inside(resolved, boundary) { partial = true; continue }
                        if regularDirectory(resolved) { folders.append((resolved, depth + 1)) }
                    }
                    pending += folders.sorted { $0.0.path > $1.0.path }
                }
                if visited > 5_000 || resources.count >= 900 { partial = true; break }
            }
            if visited > 5_000 || resources.count >= 900 { break }
        }
        var uniquePlugins: [String: AgentResource] = [:]
        if plugins.count > 500 { partial = true }
        for plugin in plugins.prefix(500) { uniquePlugins[plugin.id] = plugin }
        resources += uniquePlugins.values.sorted { $0.name < $1.name }
        return AgentResourceReport(resources: resources, partial: partial)
    }

    private static func segment(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 128 &&
        value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 43].contains($0) }
    }

    private static func validPlugin(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.contains("://") &&
        value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 43, 64, 47].contains($0) }
    }

    static func codexPlugins(_ text: String) -> [String: Bool] {
        var result: [String: Bool] = [:]
        var selected: String?
        for line in text.components(separatedBy: .newlines) {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("[") {
                selected = nil
                if value.hasPrefix("[plugins.\""), let end = value.dropFirst(10).firstIndex(of: "\"") {
                    let key = String(value[value.index(value.startIndex, offsetBy: 10)..<end])
                    if validPlugin(key) { selected = key }
                } else if value.hasPrefix("[plugins.'"), let end = value.dropFirst(10).firstIndex(of: "'") {
                    let key = String(value[value.index(value.startIndex, offsetBy: 10)..<end])
                    if validPlugin(key) { selected = key }
                }
            } else if let selected, let split = value.firstIndex(of: "="),
                      value[..<split].trimmingCharacters(in: .whitespaces) == "enabled" {
                let flag = value[value.index(after: split)...].split(separator: "#", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
                if flag == "true" || flag == "false" { result[selected] = flag == "true" }
            }
        }
        return result
    }

    static func frontmatter(_ text: String, fallback: String) -> (String, String) {
        let lines = text.components(separatedBy: .newlines)
        var name = fallback.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "-" }.reduce(into: "") { $0.append($1) }
        var description = ""
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().prefix(200).firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            var collecting = false
            for raw in lines[1..<end] {
                if collecting && (raw.hasPrefix(" ") || raw.hasPrefix("\t")) {
                    description += " " + raw.trimmingCharacters(in: .whitespaces)
                    continue
                }
                collecting = false
                guard let colon = raw.firstIndex(of: ":") else { continue }
                let key = raw[..<colon]
                var value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if let first = value.first, (first == "\"" || first == "'"), value.last == first, value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                if key == "name", segment(value) { name = value }
                if key == "description" {
                    collecting = value.hasPrefix(">") || value.hasPrefix("|")
                    description = collecting ? "" : value
                }
            }
        }
        return (ShellSafety.sanitizeForDisplay(String(name.prefix(128))), ShellSafety.sanitizeForDisplay(String(description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))))
    }

    private static func pluginDescription(_ root: URL, provider: AgentProvider, partial: inout Bool) -> String {
        let directory = provider == .claude ? ".claude-plugin" : ".codex-plugin"
        let file = root.appendingPathComponent(directory + "/plugin.json")
        guard inside(canonical(file), canonical(root)) else { partial = true; return "" }
        return ShellSafety.sanitizeForDisplay(String((readJSON(file, partial: &partial)?["description"] as? String ?? "").prefix(400)))
    }

    private static func readText(_ path: URL, max: Int, partial: inout Bool) -> String? {
        do {
            guard let value = String(data: try BoundedFileIO.read(at: path, maxBytes: max), encoding: .utf8) else { partial = true; return nil }
            return value
        }
        catch {
            let e = error as NSError
            if e.domain != NSPOSIXErrorDomain || e.code != Int(ENOENT) { partial = true }
            return nil
        }
    }

    private static func readJSON(_ path: URL, partial: inout Bool) -> [String: Any]? {
        guard let text = readText(path, max: 1024 * 1024, partial: &partial) else { return nil }
        let data = Data(jsonWithoutComments(text).utf8)
        guard let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { partial = true; return nil }
        return row
    }

    static func jsonWithoutComments(_ text: String) -> String {
        let chars = Array(text)
        var result: [Character] = []
        var string = false, escape = false, i = 0
        while i < chars.count {
            let ch = chars[i]
            if string {
                result.append(ch)
                if escape { escape = false }
                else if ch == "\\" { escape = true }
                else if ch == "\"" { string = false }
                i += 1; continue
            }
            if ch == "\"" { string = true; result.append(ch); i += 1; continue }
            if ch == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if ch == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2); continue
            }
            if ch == "}" || ch == "]" {
                if let index = result.lastIndex(where: { !$0.isWhitespace }), result[index] == "," { result.remove(at: index) }
            }
            result.append(ch); i += 1
        }
        return String(result)
    }
}
