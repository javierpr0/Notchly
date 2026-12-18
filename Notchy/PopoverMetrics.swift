import CoreGraphics

/// Sizing rules for the panel's popover menus. Kept free of AppKit so
/// `NotchlyTests` can cover it.
enum PopoverMetrics {
    /// Tallest the settings popover may be. The panel hangs below the notch and
    /// a popover is clamped to the screen, so on short displays the content is
    /// scrolled instead of letting its bottom rows (hotkey, updates) fall
    /// off-screen. There is deliberately no ceiling: on a tall display the whole
    /// list should be visible without scrolling.
    static func settingsMaxHeight(visibleScreenHeight: CGFloat) -> CGFloat {
        let reservedForPanelChrome: CGFloat = 80
        let floor: CGFloat = 240
        return max(floor, visibleScreenHeight - reservedForPanelChrome)
    }
}
