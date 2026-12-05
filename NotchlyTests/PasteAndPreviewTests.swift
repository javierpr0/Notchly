import XCTest
import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class PasteAndPreviewTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testPastePreservesWhitespaceUnicodeAndMultilineWithoutSubmitting() {
        let text = "  echo '€'\nnext\tline\n "
        XCTAssertEqual(TerminalPastePolicy.packet(for: text, bracketed: false), text)
        XCTAssertEqual(TerminalPastePolicy.packet(for: text, bracketed: true), "\u{1b}[200~" + text + "\u{1b}[201~")
    }

    func testPasteCannotInjectControlsOrCloseThePasteFrame() {
        let text = "a\u{1b}[201~\rb\u{0}\u{7}\u{8}\u{7f}\u{9b}\n\t"
        XCTAssertEqual(TerminalPastePolicy.packet(for: text, bracketed: false), "a[201~b\n\t")
        XCTAssertEqual(TerminalPastePolicy.packet(for: text, bracketed: true), "\u{1b}[200~a[201~b\n\t\u{1b}[201~")
    }

    func testEmptyOrControlOnlyPasteDoesNotSendFraming() {
        for bracketed in [false, true] {
            XCTAssertNil(TerminalPastePolicy.packet(for: "", bracketed: bracketed))
            XCTAssertNil(TerminalPastePolicy.packet(for: "\u{0}\r\u{1b}\u{9f}", bracketed: bracketed))
        }
    }

    func testEveryC0C1ControlIsRemovedExceptTabAndNewline() {
        let controls = String(String.UnicodeScalarView((0...159).compactMap(UnicodeScalar.init)))
        let expected = String(String.UnicodeScalarView((0...159).compactMap(UnicodeScalar.init).filter {
            $0.value == 9 || $0.value == 10 || (32...126).contains($0.value)
        }))
        XCTAssertEqual(TerminalPastePolicy.packet(for: controls, bracketed: false), expected)
    }

    func testRegularUTF8AndEmptyFileLoadInline() throws {
        let file = try temporary().appendingPathComponent("text")
        try Data("hello €\n".utf8).write(to: file)
        guard case .text(let text) = try PreviewFileLoader.load(file) else { return XCTFail("expected text") }
        XCTAssertEqual(text, "hello €\n")
        try Data().write(to: file)
        guard case .text(let empty) = try PreviewFileLoader.load(file) else { return XCTFail("expected empty text") }
        XCTAssertEqual(empty, "")
    }

    func testDirectoryFIFODevicesAndMissingPathsAreUnavailable() throws {
        let root = try temporary()
        let fifo = root.appendingPathComponent("fifo.txt")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        for file in [root, fifo, URL(fileURLWithPath: "/dev/zero"), URL(fileURLWithPath: "/dev/null"), root.appendingPathComponent("missing")] {
            guard case .unavailable = try PreviewFileLoader.load(file) else { XCTFail("unsafe file accepted: \(file)"); continue }
        }
    }

    func testSymlinksToRegularAndSpecialFilesAreRejected() throws {
        let root = try temporary()
        let file = root.appendingPathComponent("regular")
        try Data("text".utf8).write(to: file)
        for (index, destination) in [file, URL(fileURLWithPath: "/dev/zero")].enumerated() {
            let link = root.appendingPathComponent("link\(index)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
            guard case .unavailable = try PreviewFileLoader.load(link) else { return XCTFail("symlink accepted") }
        }
    }

    func testNonFileURLIsUnavailable() throws {
        guard case .unavailable = try PreviewFileLoader.load(URL(string: "https://example.com/file")!) else {
            return XCTFail("remote URL accepted")
        }
    }

    func testRegularOversizeAndBinaryHaveExternalFallback() throws {
        let file = try temporary().appendingPathComponent("regular")
        for data in [Data(repeating: 65, count: PreviewFileLoader.maxBytes + 1), Data([0xff, 0xfe])] {
            try data.write(to: file)
            guard case .external = try PreviewFileLoader.load(file) else { return XCTFail("expected fallback") }
        }
    }

    func testExactByteLimitLoadsWithoutTruncation() throws {
        let file = try temporary().appendingPathComponent("regular")
        try Data(repeating: 65, count: PreviewFileLoader.maxBytes).write(to: file)
        guard case .text(let text) = try PreviewFileLoader.load(file) else { return XCTFail("limit rejected") }
        XCTAssertEqual(text.utf8.count, PreviewFileLoader.maxBytes)
    }

    func testGrowthAfterStatCannotReturnTruncatedSuccess() throws {
        let file = try temporary().appendingPathComponent("growing")
        try Data("abc".utf8).write(to: file)
        var checks = 0
        XCTAssertThrowsError(try BoundedFileIO.read(at: file, maxBytes: 6, checkCancellation: {
            checks += 1
            if checks == 2 { try Data("abcdefg".utf8).write(to: file) }
        })) { error in
            guard case BoundedFileIO.Failure.tooLarge = error else { return XCTFail("unexpected error: \(error)") }
        }
    }

    func testCancellationDuringChunksStopsReading() throws {
        let file = try temporary().appendingPathComponent("regular")
        try Data(repeating: 65, count: 200_000).write(to: file)
        var checks = 0
        XCTAssertThrowsError(try BoundedFileIO.read(at: file, maxBytes: PreviewFileLoader.maxBytes, checkCancellation: {
            checks += 1
            if checks == 3 { throw CancellationError() }
        })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks, 3)
    }

    func testAlreadyCancelledWorkerDoesNotReadOrChooseFallback() async throws {
        let fifo = try temporary().appendingPathComponent("fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PreviewFileLoader.load(fifo)
        }
        do { _ = try await task.value; XCTFail("cancelled load published") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testImageDimensionsRejectOverflowZeroAndDecompressionBombs() {
        XCTAssertTrue(PreviewFileLoader.canDecodeImage(width: 4_000, height: 4_000))
        for dimensions in [(4_001, 4_000), (Int.max, Int.max), (1, Int.max), (0, 1), (1, 0), (-1, 100)] {
            XCTAssertFalse(PreviewFileLoader.canDecodeImage(width: dimensions.0, height: dimensions.1))
        }
    }

    func testParentCancellationPropagatesToDetachedLoader() async throws {
        let file = try temporary().appendingPathComponent("missing")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PreviewFileLoader.loadAsync(file)
        }
        guard case .failure(let error) = await task.value else { return XCTFail("worker escaped parent cancellation") }
        XCTAssertTrue(error is CancellationError)
    }

    func testImageWithLargeMetadataIsRejectedBeforeDecode() throws {
        let file = try temporary().appendingPathComponent("large.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 4_001, height: 4_000, bitsPerComponent: 8,
                                              bytesPerRow: 4_001 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertLessThan(encoded.length, PreviewFileLoader.maxBytes)
        try (encoded as Data).write(to: file)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 4_001)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 4_000)
        guard case .external = try PreviewFileLoader.load(file) else { return XCTFail("decompression bomb accepted") }
    }

    func testValidImageDecodesFromValidatedBytesAndBadImageFallsBack() throws {
        let file = try temporary().appendingPathComponent("fixture.PNG")
        let bytes = Data([255, 0, 0, 255, 0, 255, 0, 255])
        let provider = CGDataProvider(data: bytes as CFData)!
        let image = CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let encoded = NSMutableData()
        let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (encoded as Data).write(to: file)
        guard case .image(let decoded) = try PreviewFileLoader.load(file) else { return XCTFail("expected image") }
        XCTAssertEqual(decoded.width, 2)
        XCTAssertEqual(decoded.height, 1)
        try Data("invalid png".utf8).write(to: file)
        guard case .external = try PreviewFileLoader.load(file) else { return XCTFail("bad image must fall back") }
    }

    func testReplacedLoadCannotPublishOrTriggerFallbackEvenForSameURL() {
        var gate = PreviewLoadGate()
        let old = gate.begin()
        let new = gate.begin()
        XCTAssertFalse(gate.accepts(old, cancelled: false))
        XCTAssertTrue(gate.accepts(new, cancelled: false))
    }

    func testReopeningTheSameFileAndLineCreatesANewLoadIdentity() {
        let url = URL(fileURLWithPath: "/fixture")
        let old = FilePreviewRequest(url: url, line: 10)
        let reopened = FilePreviewRequest(url: url, line: 10)
        XCTAssertNotEqual(old, reopened)
        XCTAssertNotEqual(old.id, reopened.id)
        XCTAssertEqual(old.url, reopened.url)
        XCTAssertEqual(old.line, reopened.line)
        XCTAssertEqual(old, old)
    }

    func testDismissalAndCancellationRejectEveryResult() {
        var gate = PreviewLoadGate()
        let token = gate.begin()
        XCTAssertFalse(gate.accepts(token, cancelled: true))
        gate.invalidate()
        XCTAssertFalse(gate.accepts(token, cancelled: false))
        let reopened = gate.begin()
        XCTAssertFalse(gate.accepts(token, cancelled: false))
        XCTAssertTrue(gate.accepts(reopened, cancelled: false))
    }

    func testPathLineAndColumnPreserveLiteralFileNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.swift")
        try Data("fixture".utf8).write(to: file)
        let hit = try XCTUnwrap(PreviewPathResolver.resolve("source.swift:17:4", directory: root.path))
        XCTAssertEqual(hit.url, file)
        XCTAssertEqual(hit.line, 17)
        XCTAssertEqual(hit.column, 4)
        let literal = root.appendingPathComponent("source.swift:17:4")
        try Data("literal".utf8).write(to: literal)
        let literalHit = try XCTUnwrap(PreviewPathResolver.resolve("source.swift:17:4", directory: root.path))
        XCTAssertNil(literalHit.line)
        XCTAssertNil(literalHit.column)
        XCTAssertNil(PreviewPathResolver.resolve("javascript:alert(1)", directory: root.path))
        XCTAssertNil(TerminalLinkPolicy.localFileURL(from: "file:///tmp/a%0ab"))
    }

}
