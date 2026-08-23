import Foundation

/// Learns what each analyser bin reads when nothing is playing.
///
/// `AudioEngine.currentBins()` is dB-normalised — -88 dBFS maps to 0 and -12
/// dBFS to 1 — so a silent room does not read zero, it reads somewhere around
/// 0.3. Any scene that draws a bar proportional to a bin therefore draws a
/// third of a bar in silence and can never go dark, which is exactly what the
/// Edge Equaliser was doing.
///
/// `BandGate` solves this for the 31 third-octave bands and is the right tool
/// there; it cannot be pointed at the 128 bins, because it is built around
/// named ranges over `bandCount`. This is the same idea at bin resolution: per
/// bin, learn the quiet level, and report how far above it the bin currently
/// sits.
///
/// The two behaviours that matter are the same ones `BandGate` documents. The
/// floor is nearly frozen while a bin is loud, or a sustained note teaches the
/// floor its own level and erases itself. And the output follower is
/// asymmetric, or every transient reads as a fade in and out.
struct SpectrumFloor {

    /// Per second, so behaviour is identical at 60 and 240 fps.
    var floorUpPerSec: Float = 0.10
    var floorDownPerSec: Float = 0.6
    /// How much of the rise rate survives while a bin is clearly above floor.
    var floorFreeze: Float = 0.04
    var headroom: Float = 0.045
    /// Range above floor+headroom that counts as full, in bin units.
    var span: Float = 0.42

    private(set) var value: [Float]
    private var floors: [Float]
    private let count: Int

    init(count: Int, floorSeed: Float = 0.32) {
        self.count = count
        value = [Float](repeating: 0, count: count)
        floors = [Float](repeating: floorSeed, count: count)
    }

    mutating func update(bins: [Float], dt: Float) {
        guard bins.count == count else { return }
        let up = min(floorUpPerSec * dt, 1)
        let down = min(floorDownPerSec * dt, 1)

        for i in 0..<count {
            let raw = bins[i]
            let loud = raw > floors[i] + headroom
            let rate = loud ? up * floorFreeze : (raw > floors[i] ? up : down)
            floors[i] += (raw - floors[i]) * rate
            value[i] = min(max((raw - floors[i] - headroom) / span, 0), 1)
        }
    }
}
