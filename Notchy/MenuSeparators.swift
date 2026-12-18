/// Separator hygiene for dynamically built menus. Sections that turn out empty
/// (no sessions, no checkpoint-eligible projects) leave their separators
/// behind, producing doubled or dangling lines. Kept free of AppKit so
/// `NotchlyTests` can cover it.
enum MenuSeparators {
    /// For each entry, whether it should stay: separators are dropped when they
    /// lead the menu, trail it, or directly follow another separator.
    static func keepMask(isSeparator: [Bool]) -> [Bool] {
        guard let lastContent = isSeparator.lastIndex(of: false) else {
            return Array(repeating: false, count: isSeparator.count)
        }
        var sawContent = false
        var previousWasSeparator = false
        return isSeparator.enumerated().map { index, separator in
            guard separator else {
                sawContent = true
                previousWasSeparator = false
                return true
            }
            let keep = sawContent && !previousWasSeparator && index < lastContent
            previousWasSeparator = true
            return keep
        }
    }
}
