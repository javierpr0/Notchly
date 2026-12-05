import AppKit

class GhostTextView: NSView {
    var ghostText: String = "" {
        didSet {
            isHidden = ghostText.isEmpty
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    var font: NSFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) {
        didSet { needsDisplay = true }
    }

    private let ghostColor = NSColor.white.withAlphaComponent(0.35)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override var intrinsicContentSize: NSSize {
        guard !ghostText.isEmpty else { return .zero }
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let size = (ghostText as NSString).size(withAttributes: attrs)
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !ghostText.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: ghostColor,
        ]
        let drawPoint = NSPoint(x: 0, y: 0)
        (ghostText as NSString).draw(at: drawPoint, withAttributes: attrs)
    }
}

final class SuggestionListView: NSView {
    var commands: [String] = [] { didSet { needsDisplay = true; isHidden = commands.isEmpty } }
    var selected = 0 { didSet { needsDisplay = true } }
    var font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let rowHeight: CGFloat = 20

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !commands.isEmpty else { return }
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        for (index, command) in commands.enumerated() {
            let row = NSRect(x: 4, y: bounds.height - CGFloat(index + 1) * rowHeight,
                             width: bounds.width - 8, height: rowHeight)
            if index == selected {
                NSColor.selectedControlColor.setFill()
                NSBezierPath(roundedRect: row, xRadius: 3, yRadius: 3).fill()
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            (command as NSString).draw(in: row.insetBy(dx: 5, dy: 2), withAttributes: [
                .font: font, .foregroundColor: index == selected ? NSColor.selectedControlTextColor : NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
        }
    }
}
