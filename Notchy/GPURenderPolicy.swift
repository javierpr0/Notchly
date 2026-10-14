import Foundation

/// Decides whether a terminal view should use SwiftTerm's Metal (GPU) renderer.
///
/// The GPU path rasterizes each glyph once into an offscreen, opaque texture
/// atlas and then composites it as a quad. That matters for text quality, not
/// just speed: the CoreGraphics path draws glyphs directly into the panel's
/// *translucent* backing store, where CoreGraphics cannot resolve the opaque
/// backdrop it needs and degrades to a thinner, washed-out antialiasing.
/// Rasterizing into an opaque atlas sidesteps that entirely and additionally
/// enables font subpixel positioning (see SwiftTerm's CoreTextGlyphRasterizer).
///
/// Kept free of AppKit and SwiftTerm so `NotchlyTests` can cover it.
enum GPURenderPolicy {
    /// UserDefaults key backing the user-facing toggle.
    static let defaultsKey = "terminalUseGPURenderer"

    /// GPU rendering is strictly opt-in. SwiftTerm documents its Metal path as
    /// experimental, and on a 1x display it produced three visible defects the
    /// CoreGraphics path does not have: the caret drifting right of the text
    /// (glyphs positioned by real advances, caret on the cell grid), ragged
    /// synthesized block glyphs, and misplaced first output. It also does
    /// nothing for terminal startup latency, which is dominated by the shell
    /// spawn. So a user who has never touched the setting gets the stable
    /// renderer; `stored` is the raw `UserDefaults.object(forKey:)` value so a
    /// never-set default stays distinguishable from an explicit choice.
    static func shouldUseGPU(stored: Any?) -> Bool {
        guard let flag = stored as? Bool else { return false }
        return flag
    }

    /// After `setUseMetal(true)` throws, the view silently stays on
    /// CoreGraphics. Retrying on every spawn would pay the (failing) Metal
    /// setup cost each time, so a failure latches the process onto the CPU
    /// path until relaunch.
    static func shouldAttempt(userEnabled: Bool, previouslyFailed: Bool) -> Bool {
        userEnabled && !previouslyFailed
    }
}
