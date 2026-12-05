import Foundation
import ImageIO

nonisolated enum ImagePastePolicy {
    static func key(owner: TerminalOwner, foregroundPID: Int32, status: TerminalStatus) -> String? {
        guard case .agent(let provider, let identity) = owner, identity.pid == foregroundPID,
              [.claude, .codex].contains(provider), status == .idle else { return nil }
        return "\u{16}"
    }

    static func tokens(_ rows: [String]) -> Set<String> {
        let pattern = try? NSRegularExpression(pattern: #"\[Image #[0-9]+\]"#)
        return Set(rows.flatMap { row in
            pattern?.matches(in: row, range: NSRange(row.startIndex..., in: row)).compactMap {
                Range($0.range, in: row).map { String(row[$0]) }
            } ?? []
        })
    }

    static func newToken(before: Set<String>, after: Set<String>) -> String? {
        let added = after.subtracting(before)
        return added.count == 1 ? added.first : nil
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= PreviewFileLoader.maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              PreviewFileLoader.canDecodeImage(width: width, height: height) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

nonisolated struct ImageAttachment: Sendable {
    let id = UUID()
    let instanceId: UUID
    let beforeTokens: Set<String>
    let expiresAt = Date().addingTimeInterval(8)
    var thumbnail: CGImage?
    var token: String?
    var ambiguous = false

    mutating func observe(_ rows: [String], at now: Date = Date()) {
        guard token == nil, !ambiguous, now <= expiresAt else { return }
        let after = ImagePastePolicy.tokens(rows)
        if after.subtracting(beforeTokens).count > 1 { ambiguous = true; return }
        token = ImagePastePolicy.newToken(before: beforeTokens, after: after)
    }
}
