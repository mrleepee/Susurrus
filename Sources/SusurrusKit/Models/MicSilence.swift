import Foundation

/// Spotting a microphone that delivers digital silence. A working mic always
/// picks up some room noise (around -60 dBFS even in a quiet room), so audio
/// that stays below -80 dBFS for a second and a half means nothing is getting
/// through: a stuck macOS audio service, a muted or disconnected input, or a
/// revoked permission. Seen 2026-11-27: every dictation came back blank with
/// peak 0.000 until `coreaudiod` was restarted.
public enum MicSilence {
    /// -80 dBFS. Far below any real room's noise floor.
    public static let deadPeak: Float = 0.0001

    /// How much audio must be dead before the panel says so.
    public static let window: Double = 1.5

    public static func isDead(peak: Float) -> Bool { peak < deadPeak }

    /// Whether to warn, polled through one listening session. Only a mic
    /// that has delivered nothing since the session began is dead: pauses
    /// in speech also fall below -80 dBFS here (the checker fired 18 times
    /// in 5 of 7 normal sessions on 11-30), and a stuck `coreaudiod` never
    /// delivers a single sample above the floor.
    public struct SessionWatch: Sendable {
        public private(set) var heardSound = false

        public init() {}

        /// Feeds the latest window's peak; returns whether the warning
        /// should show. Once sound has been heard it never shows again.
        public mutating func shouldWarn(peak: Float) -> Bool {
            if !isDead(peak: peak) { heardSound = true }
            return !heardSound
        }
    }

    public static func peak<C: Collection>(of samples: C) -> Float where C.Element == Float {
        samples.reduce(Float(0)) { max($0, abs($1)) }
    }
}
