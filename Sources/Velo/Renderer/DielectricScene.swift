import Foundation
import Metal

/// "Dielectric" — a discharge that finds its own path.
///
/// The branching here is grown with space colonisation, the algorithm Runions
/// used for venation patterns: scatter charge through the field, and let the
/// channel advance toward whatever charge can currently see it, consuming the
/// charge as it passes. Nothing about the shape is authored. The forks happen
/// where a tip is pulled by two separated clumps at once and cannot satisfy
/// both, which is the same reason a real leaf vein forks, and the reason the
/// result looks like something that grew rather than something that was drawn.
///
/// A random walk with a branch probability — the usual way to fake lightning —
/// gets the jaggedness but not the structure. Its branches are uniformly likely
/// everywhere, so the tree has no sense of competing for space, and it reads as
/// a scribble. Here a branch is evidence about the charge distribution, and the
/// channel visibly avoids ground it has already stripped.
///
/// **Charge is scattered away from centre.** Over a camera feed the middle of
/// frame is the subject, so the field is seeded in a ring and the discharge
/// works the edges. It crosses the middle only when it has nowhere else to go.
///
/// **Growth never stops.** A channel that only fired on transients would show
/// nothing at all through a quiet passage — and would be judged blank by the
/// self-test, correctly. Presence drives a slow advance; a transient re-strikes,
/// which flashes the channel and reseeds the field.
final class DielectricScene: VeloScene {

    let name = "Dielectric"

    private static let maxNodes = 1000
    /// Points drawn along each node-to-parent segment.
    ///
    /// Set by arithmetic, not taste: the growth step is 0.028 world units, and
    /// with y spanning two units across 1080 lines that is roughly 15 pixels.
    /// Four sprites left them four pixels apart while the coldest were only two
    /// wide, so the channel rendered as a dotted line. Nine closes it.
    private static let perSegment = 9
    private static let points = maxNodes * perSegment
    private static let charges = 560

    /// How far a tip can feel charge, how close it must get to consume it, and
    /// how far it advances per growth step. The ratio between them is what sets
    /// the character: influence much larger than the step gives long smooth
    /// runs, close to it gives a tangle.
    private static let influence: Float = 0.52
    private static let killRadius: Float = 0.055
    private static let growthStep: Float = 0.028
    private static let halfWidth: Float = 1.9

    let draw = SceneDraw.points(DielectricScene.points)

    private var nx = [Float](repeating: 0, count: maxNodes)
    private var ny = [Float](repeating: 0, count: maxNodes)
    private var parent = [Int32](repeating: -1, count: maxNodes)
    private var born = [Float](repeating: 0, count: maxNodes)
    private var nodeCount = 0

    private var cx = [Float](repeating: 0, count: charges)
    private var cy = [Float](repeating: 0, count: charges)
    private var alive = [Bool](repeating: false, count: charges)

    /// Only tips are candidates for growth, which is what keeps the association
    /// pass affordable: charge is tested against the live front, not the
    /// thousand nodes already behind it.
    private var tips: [Int32] = []
    private var pull = [Float](repeating: 0, count: 256)
    private var pullY = [Float](repeating: 0, count: 256)
    private var pullN = [Float](repeating: 0, count: 256)

    private var gate = BandGate()
    private var clock: Float = 0
    private var growthDebt: Float = 0
    private var flash: Float = 0
    private var strikeAge: Float = 10
    private var lastBeat = 0
    private var rng = Rng(seed: 0x11C4_7E57)

    private var pointBuffer: MTLBuffer?
    var historyBuffer: MTLBuffer? { pointBuffer }

    init() { restrike() }

    func prepare(device: MTLDevice) {
        pointBuffer = device.makeBuffer(
            length: Self.points * 4 * MemoryLayout<Float>.stride,
            options: .storageModeShared)
    }

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt
        strikeAge += dt
        flash = max(0, flash - dt * 3.4)

        let bus = BeatBus.current
        let transient = BeatBus.showBeatsOnVisuals
            && bus.beatCount != lastBeat
            && gate.level[0] > 0.2
        lastBeat = bus.beatCount
        if transient && strikeAge > 0.22 { restrike() }

        // Steps per second, not per frame, so the channel advances at the same
        // rate whatever the display is doing.
        let rate = 30 + gate.presence * 210 + gate.level[3] * 70
        growthDebt += rate * dt
        var budget = 0
        while growthDebt >= 1 && budget < 40 {
            growthDebt -= 1
            budget += 1
            if !grow() { restrike(); break }
        }
        publish()
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let f = pointer.bindMemory(to: Float.self, capacity: 4)
        f[0] = gate.presence
        f[1] = gate.level[3]
        f[2] = clock
        f[3] = flash
    }

    /// Reseed the charge field and start a new channel from an edge.
    private func restrike() {
        nodeCount = 0
        tips.removeAll(keepingCapacity: true)
        flash = 1
        strikeAge = 0

        // Charge in a ring: dense at the edges, thinning toward the middle, so
        // the channel has a reason to work the borders of the frame.
        for i in 0..<Self.charges {
            let angle = rng.next() * 2 * .pi
            let radial = 0.42 + powf(rng.next(), 0.55) * 0.62
            cx[i] = cos(angle) * radial * Self.halfWidth
            cy[i] = sin(angle) * radial
            alive[i] = true
        }

        // Anchor on a random edge, pointing inward.
        let side = Int(rng.next() * 4)
        var x: Float = 0, y: Float = 0
        switch side {
        case 0: x = -Self.halfWidth; y = rng.next() * 2 - 1
        case 1: x = Self.halfWidth; y = rng.next() * 2 - 1
        case 2: x = (rng.next() * 2 - 1) * Self.halfWidth; y = -1
        default: x = (rng.next() * 2 - 1) * Self.halfWidth; y = 1
        }
        addNode(x: x, y: y, parentIndex: -1)
    }

    private func addNode(x: Float, y: Float, parentIndex: Int32) {
        guard nodeCount < Self.maxNodes else { return }
        let i = nodeCount
        nx[i] = x
        ny[i] = y
        parent[i] = parentIndex
        born[i] = clock
        nodeCount += 1
        if tips.count < pull.count { tips.append(Int32(i)) }
    }

    /// One growth step. Returns false when the channel can advance no further,
    /// which is the signal to strike somewhere new.
    private func grow() -> Bool {
        guard nodeCount < Self.maxNodes, !tips.isEmpty else { return false }

        for t in tips.indices { pull[t] = 0; pullY[t] = 0; pullN[t] = 0 }

        // Associate each live charge with its nearest tip, if any is in range.
        // Nearest-only is what makes tips compete: a charge pulls on exactly one
        // of them, so two tips are never dragged toward the same place.
        let inf2 = Self.influence * Self.influence
        let kill2 = Self.killRadius * Self.killRadius
        var anyCharge = false

        for c in 0..<Self.charges where alive[c] {
            anyCharge = true
            var best = -1
            var bestD2 = inf2
            for (t, node) in tips.enumerated() {
                let i = Int(node)
                let dx = cx[c] - nx[i]
                let dy = cy[c] - ny[i]
                let d2 = dx * dx + dy * dy
                if d2 < kill2 { alive[c] = false; best = -1; break }
                if d2 < bestD2 { bestD2 = d2; best = t }
            }
            guard best >= 0 else { continue }
            let i = Int(tips[best])
            let dx = cx[c] - nx[i]
            let dy = cy[c] - ny[i]
            let inv = 1 / (sqrt(dx * dx + dy * dy) + 1e-6)
            pull[best] += dx * inv
            pullY[best] += dy * inv
            pullN[best] += 1
        }

        guard anyCharge else { return false }

        var next: [Int32] = []
        var advanced = false
        for (t, node) in tips.enumerated() {
            guard pullN[t] > 0 else { continue }
            let i = Int(node)
            var dx = pull[t] / pullN[t]
            var dy = pullY[t] / pullN[t]
            // A little noise on the heading, or straight runs look extruded.
            dx += (rng.next() - 0.5) * 0.35
            dy += (rng.next() - 0.5) * 0.35
            let inv = 1 / (sqrt(dx * dx + dy * dy) + 1e-6)
            let x = nx[i] + dx * inv * Self.growthStep
            let y = ny[i] + dy * inv * Self.growthStep
            guard nodeCount < Self.maxNodes else { break }
            let child = Int32(nodeCount)
            addNode(x: x, y: y, parentIndex: Int32(i))
            if next.count < pull.count { next.append(child) }
            advanced = true
        }

        guard advanced else { return false }
        tips = next
        return true
    }

    /// Pack every segment into the point list the vertex shader walks.
    private func publish() {
        guard let pointBuffer else { return }
        let p = pointBuffer.contents().bindMemory(
            to: Float.self, capacity: Self.points * 4)
        let presence = gate.presence
        // The channel is bright where it is young: a strike lights the whole
        // path, then the tail cools while the tip is still advancing.
        let base = 0.16 + presence * 0.94

        for i in 0..<Self.maxNodes {
            let o = i * Self.perSegment * 4
            guard i < nodeCount else {
                for s in 0..<Self.perSegment { p[o + s * 4 + 2] = 0 }
                continue
            }
            let age = clock - born[i]
            let heat = expf(-age * 0.95)
            let bright = base * (0.30 + heat * 0.70) * (0.66 + flash * 0.62)
            let pi = Int(parent[i])
            let sx = pi >= 0 ? nx[pi] : nx[i]
            let sy = pi >= 0 ? ny[pi] : ny[i]
            for s in 0..<Self.perSegment {
                let f = Float(s) / Float(Self.perSegment)
                let q = o + s * 4
                p[q] = sx + (nx[i] - sx) * f
                p[q + 1] = sy + (ny[i] - sy) * f
                p[q + 2] = bright
                p[q + 3] = heat
            }
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)

        struct Data { float presence; float treble; float clock; float flash; };

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float  bright;
            float  heat;
        };

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant Data &d [[buffer(1)]],
                                device const float4 *pts [[buffer(2)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float dpi = max(u.resolution.y / 1080.0, 1.0);
            float4 p = pts[vid];

            VSOut out;
            if (p.z <= 0.003) {
                out.position = float4(1e6, 1e6, 0.0, 1.0);
                out.size = 0.0;
                out.bright = 0.0;
                out.heat = 0.0;
                return out;
            }
            out.position = float4(p.x / aspect, p.y, 0.0, 1.0);
            // Hot sections are fatter, which is what gives the leader a visible
            // head rather than a uniform wire.
            out.size = mix(3.4, 8.5, p.w) * dpi;
            out.bright = p.z;
            out.heat = p.w;
            return out;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     float2 pc [[point_coord]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]])
        {
            float2 c = pc * 2.0 - 1.0;
            float r2 = dot(c, c);
            if (r2 > 1.0) { discard_fragment(); }

            // Two lobes: a tight core that reads as the channel itself, and a
            // wide soft one that reads as the air around it glowing. A single
            // gaussian gives you one or the other, never both.
            float core = exp(-r2 * 14.0);
            float halo = exp(-r2 * 2.2) * 0.30;

            float3 hot = float3(0.82, 0.92, 1.00);
            float3 cool = float3(0.24, 0.42, 1.00);
            float3 col = mix(cool, hot, vs.heat);
            col += float3(0.35, 0.55, 1.0) * halo * (0.4 + d.treble * 0.8);
            col *= vs.bright * (core + halo) * (1.0 + vs.heat * 2.4);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}

/// Deterministic, so the self-test's signal and silence renders differ only
/// because of the audio.
private struct Rng {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 24)
    }
}
