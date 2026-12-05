import Foundation
import ImageIO

nonisolated struct FilePreviewRequest: Equatable, Sendable {
    let id = UUID()
    let url: URL
    let line: Int?
    let column: Int?

    init(url: URL, line: Int?, column: Int? = nil) {
        self.url = url
        self.line = line
        self.column = column
    }
}

nonisolated enum PreviewFileLoader {
    enum Content: Sendable {
        case text(String)
        case image(CGImage)
        case external
        case unavailable
        case accessDenied(FileAccessIssue)
    }

    static let maxBytes = 5 * 1024 * 1024
    static let maxImagePixels = 16_000_000
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "icns"
    ]

    static func loadAsync(_ url: URL) async -> Result<Content, Error> {
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        let worker = Task.detached(priority: .userInitiated) { try load(url) }
        let result = await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        return Task.isCancelled ? .failure(CancellationError()) : result
    }

    static func load(_ url: URL, reader: (URL) throws -> Data = {
        try BoundedFileIO.read(at: $0, maxBytes: maxBytes, checkCancellation: { try Task.checkCancellation() })
    }) throws -> Content {
        try Task.checkCancellation()
        guard url.isFileURL else { return .unavailable }
        let data: Data
        do {
            data = try reader(url)
        } catch BoundedFileIO.Failure.tooLarge {
            try Task.checkCancellation()
            return .external
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let issue = FileAccessIssue.from(error, operation: .preview, url: url) { return .accessDenied(issue) }
            return .unavailable
        }
        try Task.checkCancellation()
        if imageExtensions.contains(url.pathExtension.lowercased()) {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  canDecodeImage(width: width, height: height) else { return .external }
            try Task.checkCancellation()
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                          kCGImageSourceCreateThumbnailWithTransform: true,
                                          kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                                          kCGImageSourceShouldCacheImmediately: true]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  canDecodeImage(width: image.width, height: image.height) else { return .external }
            try Task.checkCancellation()
            return .image(image)
        }
        guard let text = String(data: data, encoding: .utf8) else { return .external }
        try Task.checkCancellation()
        return .text(text)
    }

    static func canDecodeImage(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxImagePixels / height
    }
}

nonisolated struct PreviewLoadGate {
    private var current: UUID?

    mutating func begin() -> UUID {
        let token = UUID()
        current = token
        return token
    }

    mutating func invalidate() { current = nil }

    func accepts(_ token: UUID, cancelled: Bool) -> Bool {
        !cancelled && current == token
    }
}

nonisolated enum PreviewPathResolver {
    struct Hit: Sendable {
        let url: URL
        let line: Int?
        var column: Int? = nil
        let isDirectory: Bool
    }

    private static let lineSuffix = try? NSRegularExpression(pattern: "^(.+?):([0-9]+)(?::([0-9]+))?$")

    static func resolve(_ token: String, directory: String?, inspect: (URL) throws -> Bool = {
        try FileManager.default.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType == .typeDirectory
    }) -> Hit? {
        guard let literal = candidate(token, directory: directory) else { return nil }
        let literalResult = Result { try inspect(literal) }
        if case .success(let isDirectory) = literalResult { return Hit(url: literal, line: nil, isDirectory: isDirectory) }
        let range = NSRange(token.startIndex..., in: token)
        if let match = lineSuffix?.firstMatch(in: token, range: range),
           let pathRange = Range(match.range(at: 1), in: token), let lineRange = Range(match.range(at: 2), in: token),
           let url = candidate(String(token[pathRange]), directory: directory) {
            let line = Int(token[lineRange]).flatMap { $0 > 0 ? $0 : nil }
            let column = Range(match.range(at: 3), in: token).flatMap { Int(token[$0]) }.flatMap { $0 > 0 ? $0 : nil }
            do { return Hit(url: url, line: line, column: column, isDirectory: try inspect(url)) }
            catch {
                if FileAccessIssue.from(error, operation: .preview, url: url) != nil {
                    return Hit(url: url, line: line, column: column, isDirectory: false)
                }
            }
        }
        if case .failure(let error) = literalResult, FileAccessIssue.from(error, operation: .preview, url: literal) != nil {
            // Let the actual preview read report the denial; metadata is not an FDA probe.
            return Hit(url: literal, line: nil, isDirectory: false)
        }
        return nil
    }

    private static func candidate(_ raw: String, directory: String?) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, "\"'([".contains(first) { text.removeFirst() }
        while let last = text.last, "\"')],:;.".contains(last) { text.removeLast() }
        guard !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if text.lowercased().hasPrefix("file://") { return TerminalLinkPolicy.localFileURL(from: text) }
        if text.contains("://") || ["javascript:", "data:", "mailto:"].contains(where: { text.lowercased().hasPrefix($0) }) { return nil }
        let expanded = (text as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        guard let directory else { return nil }
        return URL(fileURLWithPath: directory).appendingPathComponent(expanded)
    }
}
