import Foundation

/// Easing for the notch pill's expand and collapse. Kept free of AppKit so
/// `NotchlyTests` can cover it.
enum NotchEasing {
    /// Spring that overshoots slightly and settles, or, with the system's
    /// "Reduce motion" on, a monotonic ease-out that never leaves the 0...1 range.
    static func ease(_ t: Double, reduceMotion: Bool) -> Double {
        if reduceMotion { return 1.0 - pow(1.0 - min(max(t, 0), 1), 3) }
        let omega = 14.0  // frequency
        let zeta = 0.55   // damping
        return 1.0 - exp(-zeta * omega * t) * cos(sqrt(1.0 - zeta * zeta) * omega * t)
    }
}
