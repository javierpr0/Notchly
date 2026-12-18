/// What the command palette shows when there is nothing to list. Kept free of
/// AppKit so `NotchlyTests` can cover it.
enum PaletteEmptyState: Equatable {
    case none, noSavedCommands, noMatches

    static func of(totalCommands: Int, visibleCommands: Int) -> PaletteEmptyState {
        if visibleCommands > 0 { return .none }
        return totalCommands == 0 ? .noSavedCommands : .noMatches
    }
}
