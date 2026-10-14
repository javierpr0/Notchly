import Foundation
import ImageIO

nonisolated struct FilePreviewRequest: Equatable, Sendable {
    let id = UUID()
    let url: URL
    let line: Int?
}

nonisolated enum PreviewFileLoader {
    enum Content: Sendable {
        case text(String)
        case image(CGImage)
        case external
        case unavailable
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

    static func load(_ url: URL) throws -> Content {
        try Task.checkCancellation()
        guard url.isFileURL else { return .unavailable }
        let data: Data
        do {
            data = try BoundedFileIO.read(at: url, maxBytes: maxBytes, checkCancellation: { try Task.checkCancellation() })
        } catch BoundedFileIO.Failure.tooLarge {
            try Task.checkCancellation()
            return .external
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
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
