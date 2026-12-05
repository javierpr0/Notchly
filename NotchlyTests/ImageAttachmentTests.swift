import XCTest
import ImageIO

@MainActor
final class ImageAttachmentTests: XCTestCase {
    func testPasteOnlyVerifiedForegroundIdleProvider() {
        let claude = TerminalOwner.agent(.claude, .init(pid: 5, executable: "/bin/claude"))
        XCTAssertEqual(ImagePastePolicy.key(owner: claude, foregroundPID: 5, status: .idle), "\u{16}")
        XCTAssertNil(ImagePastePolicy.key(owner: claude, foregroundPID: 6, status: .idle))
        XCTAssertNil(ImagePastePolicy.key(owner: claude, foregroundPID: 5, status: .waitingForInput))
        XCTAssertNil(ImagePastePolicy.key(owner: .shell, foregroundPID: 5, status: .idle))
        XCTAssertNil(ImagePastePolicy.key(owner: .agent(.openCode, .init(pid: 5, executable: "/bin/opencode")), foregroundPID: 5, status: .idle))
    }

    func testTokenOnlyConfirmsUniqueNewImage() {
        let before = ImagePastePolicy.tokens(["old [Image #1]"])
        var receipt = ImageAttachment(instanceId: UUID(), beforeTokens: before)
        receipt.observe(["old [Image #1]"])
        XCTAssertNil(receipt.token)
        receipt.observe(["old [Image #1]", "[Image #2]"])
        XCTAssertEqual(receipt.token, "[Image #2]")
        var ambiguous = ImageAttachment(instanceId: UUID(), beforeTokens: before)
        ambiguous.observe(["[Image #2] [Image #3]"])
        XCTAssertNil(ambiguous.token)
        XCTAssertTrue(ambiguous.ambiguous)
    }

    func testThumbnailBoundedAndNoInvalidDecode() throws {
        XCTAssertNil(ImagePastePolicy.thumbnail(Data(repeating: 0, count: PreviewFileLoader.maxBytes + 1)))
        XCTAssertNil(ImagePastePolicy.thumbnail(Data("invalid".utf8)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let preview = try XCTUnwrap(ImagePastePolicy.thumbnail(data as Data))
        XCTAssertLessThanOrEqual(preview.width, 512)
        XCTAssertLessThanOrEqual(preview.height, 512)
    }
}
