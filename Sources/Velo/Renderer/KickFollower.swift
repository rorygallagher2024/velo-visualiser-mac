import Foundation

/// The kick as an event rather than a level.
///
/// `BandGate` cannot give this. Under a steady four-to-the-floor its bass sits
/// at full, which is right for a meter and useless for anything that should
/// move with the beat. A kick is the bass rising quickly past where it has
/// lately been, so that is what this watches for.
struct KickFollower {

    /// 1 as the kick lands, gone before the next.
    private(set) var value: Float = 0
    /// The same kick with its front edge rounded off. A hard flash laid over
    /// footage reads as a fault in the video; a swell reads as light.
    private(set) var swell: Float = 0
    /// True for the one frame a kick arrives on.
    private(set) var landed = false
    /// Seconds since the last one.
    private(set) var since: Float = 9

    private var average: Float = 0
    private var was: Float = 0

    /// `open` is whether there is any bass worth following: a gate's low band
    /// above its own floor.
    mutating func update(bands: [Float], open: Bool, dt: Float) {
        value *= exp(-dt * 6.5)
        landed = false
        if bands.count >= 8 {
            let bass = bands[0..<8].reduce(0, +) / 8
            let over = bass - average
            let before = value
            if bass > was, open {
                let t = min(max((over - 0.02) / 0.10, 0), 1)
                value = max(value, t * t * (3 - 2 * t))
            }
            since += dt
            landed = value > 0.6 && before < 0.55 && since > 0.25
            if landed { since = 0 }
            average += over * min(dt * (over > 0 ? 7 : 12), 1)
            was = bass
        }
        swell += (value - swell) * min(dt * (value > swell ? 22 : 5), 1)
    }
}
