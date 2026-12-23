import Foundation
import Metal

/// "Event Horizon" — a black hole, swallowing the music.
///
/// The disc of fire round the hole is the track. Every fiftieth of a second the
/// spectrum is laid down as a new ring at the outer edge, bass on one side of
/// each arm and treble on the other, and falls inward over five seconds, winding
/// into a spiral as it goes. A kick is a bright ring you can follow all the way
/// down. What is at the inner edge is what was playing five seconds ago, about
/// to be lost.
///
/// So that it still answers on the beat, the kick also lights the innermost
/// orbit as it lands, and on a drop the hole throws jets from its poles that
/// carry each kick outward.
///
/// The shape is not drawn, it is what the light does. Every pixel's ray is bent
/// through the space round a non-rotating black hole, which is where the arch
/// over the top comes from: that is the far side of the disc, seen over the
/// hole. The thin ring hugging the shadow is light that went all the way round.
/// The side of the disc turning toward the camera is brighter and bluer, as it
/// would be.
///
/// It is the heaviest visual after Mainstage and is meant to be.
final class EventHorizonScene: VeloScene {

    let name = "Event Horizon"

    static let rows = 512
    static let columns = 64
    /// The spectrum, then kick and loudness.
    static let stride = columns + 2
    static let rowSeconds: Float = 1.0 / 50
    /// How long a ring takes to fall in, in rows.
    static let fallRows: Float = 250

    let passes: [ScenePass] = [
        ScenePass(fragment: "ehScene", tallest: 1200),
        ScenePass(fragment: "ehBloom0", scale: 0.25),
        ScenePass(fragment: "ehBloom1", scale: 0.125),
        ScenePass(fragment: "ehBloom2", scale: 0.0625),
        ScenePass(fragment: "ehBloom3", scale: 0.03125),
        ScenePass(fragment: "ehStreak0", scale: 0.125),
        ScenePass(fragment: "ehStreak1", scale: 0.125),
    ]

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var ceiling: Float = 0.6
    private var energy: Float = 0
    private var dropness: Float = 0
    private var ring: Float = 0
    private var clock: Float = 0
    private var orbit: Float = 0.6
    private var head = 0
    private var part: Float = 0
    private var history: MTLBuffer?
    var historyBuffer: MTLBuffer? { history }

    func prepare(device: MTLDevice) {
        history = device.makeBuffer(
            length: Self.rows * Self.stride * MemoryLayout<Float>.stride,
            options: .storageModeShared)
    }

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        clock += dt

        let raw = gate.presence * 0.55 + gate.level[0] * 0.45
        energy += (raw - energy) * min((raw > energy ? 2.6 : 0.8) * dt, 1)
        let t = min(max((energy - 0.45) / 0.35, 0), 1)
        let want = t * t * (3 - 2 * t)
        dropness += (want - dropness) * min((want > dropness ? 2.2 : 0.7) * dt, 1)
        orbit += dt * (0.018 + energy * 0.022)

        let kick = BeatBus.showBeatsOnVisuals ? kicks.value : 0
        ring += (kick - ring) * min(dt * (kick > ring ? 40 : 9), 1)
        record(audio.currentBins(), kick: kick, dt: dt)
    }

    /// Lay down as many rings as the time that has passed calls for.
    private func record(_ bins: [Float], kick: Float, dt: Float) {
        guard let history, bins.count == Self.columns * 2 else { return }
        let loudest = bins.max() ?? 0
        ceiling += (max(loudest, 0.45) - ceiling) * min(dt * (loudest > ceiling ? 6 : 0.35), 1)

        part += dt / Self.rowSeconds
        let store = history.contents().bindMemory(
            to: Float.self, capacity: Self.rows * Self.stride)
        while part >= 1 {
            part -= 1
            head = (head + 1) % Self.rows
            let row = store + head * Self.stride
            for c in 0..<Self.columns {
                // Measured down from the loudest part of the mix, so there is a
                // shape in the ring however hard the track is.
                let tilt = Float(c) / Float(Self.columns - 1) * 0.15
                let v = max(bins[c * 2], bins[c * 2 + 1])
                let x = min(max(1 - (ceiling - tilt - v) / 0.44, 0), 1)
                row[c] = x * x * gate.presence
            }
            row[Self.columns] = kick
            row[Self.columns + 1] = gate.presence
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: SIMD4<Float>.self, capacity: 7)
        // A slow orbit that rises over the disc and sinks nearly into it, never
        // quite level, and moves in on a drop.
        let tilt = 0.17 + 0.105 * sin(clock * 0.071 + 0.9) + 0.025 * sin(clock * 0.173)
        let far = 19.6 + 1.4 * sin(clock * 0.053) - dropness * 2.2 - ring * 0.10
        let at = SIMD3(cos(orbit) * cos(tilt), sin(tilt), sin(orbit) * cos(tilt)) * far
        let forward = -at / far
        let side = Self.unit(Self.cross(forward, SIMD3(0, 1, 0)))
        let above = Self.cross(side, forward)
        let roll = 0.20 * sin(clock * 0.047 + 0.5) - 0.10
        let right = side * cos(roll) + above * sin(roll)
        let up = above * cos(roll) - side * sin(roll)
        p[0] = SIMD4(at, clock)
        p[1] = SIMD4(right, Float(head) + part)
        p[2] = SIMD4(up, energy)
        p[3] = SIMD4(forward, dropness)
        p[4] = SIMD4(ring, gate.level[0], gate.level[2], gate.level[3])
        p[5] = SIMD4(gate.presence, kicks.since, 0, 0)
    }

    private static func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    private static func unit(_ v: SIMD3<Float>) -> SIMD3<Float> {
        v / max((v * v).sum().squareRoot(), 1e-6)
    }
}
