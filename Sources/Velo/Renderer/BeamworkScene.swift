import Foundation
import Metal
import simd

/// "Beamwork" — a laser rig in an empty warehouse, and nobody there but you.
///
/// A long hall with a wet concrete floor. Six trusses cross it one behind
/// another, four moving heads on each, so every beam is repeated down the
/// perspective, and three scanners at the far end draw sheets, tunnels and fans
/// through the smoke toward the camera.
///
/// This file is the *show*: where everything hangs and what it is told to do.
/// The picture is in `BeamworkShaders.swift`.
///
/// **Depth is the instrument.** Mainstage's rig faces an audience, so its looks
/// run across it. This one is a corridor, so its looks run *along* it: chases
/// start at the back wall and arrive overhead on the beat.
///
/// **It answers quickly.** Mainstage behaves like an operator and changes on the
/// phrase. Here the kick is wired to the dimmers, looks last eight beats, and
/// only the lasers wait for a moment.
final class BeamworkScene: VeloScene {

    let name = "Beamwork"

    /// Focal length, in half picture heights. Wide, because it is a room.
    static let focal: Float = 1.42

    // MARK: Rig

    static let rows = 6
    static let lanes = 4
    static let heads = rows * lanes
    /// Distance between trusses, and between the columns they line up with.
    static let bay: Float = 4
    /// The truss nearest the camera.
    static let firstRow: Float = 5
    /// How far below the truss line a head's pivot hangs.
    static let headHeight: Float = 5.36
    /// Sheets and tunnels: one scanner drawing a figure fast enough that it
    /// stands in the smoke as a surface.
    static let figures = 4
    /// Separate lines from the outer two scanners.
    static let lines = 16
    static let headerFloats = 40
    private static let looks = 7

    let passes: [ScenePass] = [
        ScenePass(fragment: "bwSurface"),
        ScenePass(fragment: "bwAir", scale: 0.5),
        ScenePass(fragment: "bwMirror", scale: 0.34),
        ScenePass(fragment: "bwSmear", scale: 0.17),
        ScenePass(fragment: "bwComposite"),
        ScenePass(fragment: "bwBloom0", scale: 0.25),
        ScenePass(fragment: "bwBloom1", scale: 0.125),
        ScenePass(fragment: "bwBloom2", scale: 0.0625),
        ScenePass(fragment: "bwBloom3", scale: 0.03125),
    ]

    private struct Head {
        var pivot = SIMD3<Float>.zero
        var dir = SIMD3<Float>(0, -1, 0)
        var colour = SIMD3<Float>(repeating: 1)
        var intensity: Float = 0
        var spread: Float = 0.02
    }

    private struct Figure {
        var apex = SIMD3<Float>.zero
        var intensity: Float = 0
        /// Which way it is thrown.
        var dir = SIMD3<Float>(0, 0, 1)
        /// Half the angle it covers.
        var half: Float = 0.6
        /// Across the fan. Unused by a tunnel, which has no flat side.
        var side = SIMD3<Float>(1, 0, 0)
        /// Phase of the gaps that run round or along it.
        var roll: Float = 0
        var colour = SIMD3<Float>(repeating: 0)
        var isTunnel = false
    }

    private var head = [Head](repeating: Head(), count: heads)
    private var figure = [Figure](repeating: Figure(), count: figures)
    private var line = [SIMD4<Float>](repeating: .zero, count: lines)

    private static let scanners: [SIMD3<Float>] = [
        SIMD3(-5.2, 5.2, -20.6), SIMD3(5.2, 5.2, -20.6), SIMD3(0, 4.7, -20.8),
    ]

    // MARK: Show state

    private var gate = BandGate()
    /// The kick as an event rather than a level: 1 as it lands, gone before the
    /// next. `BandGate` cannot give this. Under a steady four-to-the-floor its
    /// bass sits at full, which is right for a meter and useless for a dimmer.
    private var kick: Float = 0
    private var bassAverage: Float = 0
    private var bassWas: Float = 0
    private var kickLanded = false
    private var sinceKick: Float = 9
    private var clock: Float = 0
    private var sweep: Float = 0
    private var pulse: Float = 0
    private var haze: Float = 0.6

    private var beatPhase: Float = 0
    private var beatPeriod: Float = 0.5
    private var lastBeat = 0
    private var lastBeatAt: Float = 0
    private var offGrid = 0
    private var beatIndex = 0

    private var energy: Float = 0
    private var dropness: Float = 0
    private var strobe: Float = 0

    private var weight = [Float](repeating: 0, count: looks)
    private var wantLook = 0
    private var chase = 0
    private var palette = 0
    private var colourA = palettes[0].0
    private var colourB = palettes[0].1

    /// One level per laser look: liquid sky, crossed sheets, tunnel, fans.
    private var laserLevel = [Float](repeating: 0, count: 4)
    private var laserLook = -1
    private var laserScan: Float = 0

    private var camAngle: Float = 0.6
    private var camPos = SIMD3<Float>(0, 1.6, 10)
    private var camRight = SIMD3<Float>(1, 0, 0)
    private var camUp = SIMD3<Float>(0, 1, 0)
    private var camFwd = SIMD3<Float>(0, 0, -1)

    private var rng = Rng(seed: 0xBEA_9700)

    /// Pairs, in linear light and deeply saturated: haze and the tone curve both
    /// pull colour toward white.
    private static let palettes: [(SIMD3<Float>, SIMD3<Float>)] = [
        (SIMD3(0.04, 0.42, 1.00), SIMD3(1.00, 0.05, 0.30)),   // azure, rose
        (SIMD3(1.00, 0.30, 0.04), SIMD3(0.03, 0.52, 0.86)),   // sodium, teal
        (SIMD3(0.36, 0.07, 1.00), SIMD3(0.03, 0.88, 0.66)),   // violet, aqua
        (SIMD3(1.00, 0.04, 0.03), SIMD3(0.86, 0.90, 1.00)),   // red, white
        (SIMD3(0.05, 0.16, 1.00), SIMD3(0.10, 0.80, 1.00)),   // blue, cyan
    ]

    /// Diode lines. A smooth hue sweep is the giveaway that something is a
    /// shader rather than a laser.
    private static let diodes: [SIMD3<Float>] = [
        SIMD3(0.03, 1.00, 0.12),   // 520 nm green
        SIMD3(0.04, 0.26, 1.00),   // 450 nm blue
        SIMD3(1.00, 0.03, 0.05),   // 638 nm red
        SIMD3(0.03, 0.85, 0.95),   // green and blue together
    ]

    init() {
        weight[0] = 1
        for i in 0..<Self.heads {
            head[i].pivot = SIMD3(
                Self.lane(i) * 5.4, Self.headHeight,
                Self.firstRow - Float(i / Self.lanes) * Self.bay)
        }
    }

    /// -1…1 across the hall.
    private static func lane(_ i: Int) -> Float {
        Float(i % lanes) / Float(lanes - 1) * 2 - 1
    }

    // MARK: - Update

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        followKick(bands: bands, dt: dt)
        clock += dt
        advanceBeat(dt: dt)

        let raw = gate.presence * 0.6 + gate.level[0] * 0.4
        energy += (raw - energy) * min((raw > energy ? 2.6 : 0.7) * dt, 1)
        let wantDrop = smoothstep(0.42, 0.78, energy)
        dropness += (wantDrop - dropness) * min((wantDrop > dropness ? 5 : 1.2) * dt, 1)

        // Flashes the heads, never the frame, and obeys the beat-flash switch.
        let allowed: Float = BeatBus.showBeatsOnVisuals ? 1 : 0
        let flash = beatPhase < 0.25 ? powf(1 - beatPhase * 4, 2) : 0
        let want = smoothstep(0.6, 0.95, dropness) * allowed * flash
        strobe += (want - strobe) * min(dt * 26, 1)

        // On its own clock rather than on time, so the music can change the
        // speed without the phase jumping.
        sweep += dt * (0.32 + gate.level[2] * 1.0 + dropness * 0.8)
        haze += (0.62 + gate.presence * 0.38 - haze) * min(dt * 1.5, 1)

        for l in 0..<Self.looks {
            weight[l] += ((l == wantLook ? 1 : 0) - weight[l]) * min(dt * 4, 1)
        }
        let pair = Self.palettes[palette]
        colourA += (pair.0 - colourA) * min(dt * 3, 1)
        colourB += (pair.1 - colourB) * min(dt * 3, 1)

        aimHeads(dt: dt)
        driveLasers(dt: dt)
        moveCamera(dt: dt)
    }

    /// A kick is the bass rising quickly past where it has lately been.
    private func followKick(bands: [Float], dt: Float) {
        kick *= exp(-dt * 6.5)
        guard bands.count >= 8 else { return }
        let bass = bands[0..<8].reduce(0, +) / 8
        let rising = bass - bassWas > 0
        let over = bass - bassAverage
        let was = kick
        if rising, gate.level[0] > 0.05 { kick = max(kick, smoothstep(0.02, 0.12, over)) }
        sinceKick += dt
        kickLanded = kick > 0.6 && was < 0.55 && sinceKick > 0.25
        if kickLanded { sinceKick = 0 }
        bassAverage += over * min(dt * (over > 0 ? 7 : 12), 1)
        bassWas = bass
    }

    private func advanceBeat(dt: Float) {
        let bus = BeatBus.current
        beatPhase += dt / max(beatPeriod, 0.15)
        let detected = BeatBus.showBeatsOnVisuals && bus.beatCount != lastBeat
        lastBeat = bus.beatCount
        if detected { pulse = 1 }
        // A chase has to arrive with the kick, so where there is a kick the
        // grid is set by that. The detector covers music without one.
        if kickLanded || (detected && sinceKick > 2) {
            // Either can be fooled by something off the beat, and moving the
            // grid to it would send every chase back to the start halfway down
            // the hall. A few in a row, though, and it is the grid that is
            // wrong.
            let near = beatPhase > 0.72 || beatPhase < 0.22
            offGrid = near ? 0 : offGrid + 1
            if near || offGrid > 3 {
                offGrid = 0
                let since = clock - lastBeatAt
                if since > 0.3, since < 1.1 { beatPeriod += (since - beatPeriod) * 0.25 }
                lastBeatAt = clock
                if beatPhase > 0.5 { countBeat() }
                beatPhase = 0
            }
        }
        pulse = max(0, pulse - dt * 4)
        if beatPhase >= 1 { beatPhase -= 1; countBeat() }
    }

    private func countBeat() {
        beatIndex += 1
        guard beatIndex % 8 == 0 else { return }
        wantLook = pick(Self.looks, not: wantLook)
        chase = pick(4, not: chase)
        // The lasers sit some phrases out. A laser that never stops is scenery.
        if beatIndex % 16 == 8 {
            laserLook = energy < 0.10 || rng.next() < 0.2 ? -1 : pick(4, not: max(laserLook, 0))
        }
        if beatIndex % 32 == 0 { palette = pick(Self.palettes.count, not: palette) }
    }

    private func pick(_ count: Int, not current: Int) -> Int {
        (current + 1 + Int(rng.next() * Float(count - 1))) % count
    }

    private func moveCamera(dt: Float) {
        // Walking pace, down the middle of the hall and back, at eye height.
        camAngle += dt * 0.06
        let x = sin(camAngle) * 1.9
        camPos = SIMD3(x, 1.62 + sin(camAngle * 0.7) * 0.28,
                       10.4 + cos(camAngle * 0.53) * 1.8 - kick * 0.05)
        let target = SIMD3<Float>(-x * 0.35, 2.75 + sin(camAngle * 0.41) * 0.25, -14)
        camFwd = simd_normalize(target - camPos)
        camRight = simd_normalize(simd_cross(camFwd, SIMD3(0, 1, 0)))
        camUp = simd_cross(camRight, camFwd)
    }

    // MARK: - Heads

    /// Where a head points in one look. Unnormalised.
    ///
    /// Odd in `lane` means mirrored about the centre of the hall; a phase in
    /// `row` means it travels along it.
    private func aim(look: Int, lane: Float, row: Float, pivot: SIMD3<Float>) -> SIMD3<Float> {
        let s = sweep
        switch look {
        case 0:   // columns: straight down, a slow wave leaning through them
            return SIMD3(sin(s * 0.8 - row * 0.7) * 0.32, -1, 0.10)
        case 1:   // a row of tents: every truss crossing at the middle
            return SIMD3(-lane * (0.95 + sin(s * 0.5) * 0.35), -1, 0.05)
        case 2:   // cathedral: up and out to the walls
            let open = 0.55 + 0.30 * sin(s * 0.45 - row * 0.45)
            return SIMD3(lane * 1.1, abs(lane) < 0.5 ? -0.9 : open - 0.35, 0.12)
        case 3:   // everything at the camera, combing up and down
            let tilt = sin(s * 0.9 - row * 0.55) * 0.20
            return SIMD3(lane * 0.42 + sin(s * 0.4) * 0.22, -0.30 + tilt, 1)
        case 4:   // one point, wandering down the hall
            let p = SIMD3<Float>(sin(s * 0.7) * 3.2, 1.2 + sin(s * 0.43) * 1.1,
                                 -5 + cos(s * 0.5) * 6)
            return simd_normalize(p - pivot)
        case 5:   // scissors: neighbours swing opposite ways
            let sign: Float = Int(row) % 2 == 0 ? 1 : -1
            return SIMD3(sin(s * 0.9) * sign * 0.95, -1, 0.18)
        default:  // searchlights, each on its own
            let a = s * 0.45 + row * 1.7 + lane * 2.3
            return SIMD3(cos(a) * 0.8, -0.75 + sin(a * 0.6) * 0.3, 0.25 + sin(a) * 0.6)
        }
    }

    /// 0…1, which heads are lit right now. Row 0 is nearest the camera.
    private func chaseLevel(lane: Float, row: Float, index: Int) -> Float {
        switch chase {
        case 0:   // from the back wall to overhead, once a beat
            let d = (1 - beatPhase) * Float(Self.rows + 1) - 1 - row
            return 0.14 + 0.86 * exp(-d * d * 0.55)
        case 1:   // alternate trusses
            return (Int(row) + beatIndex) % 2 == 0 ? 1 : 0.08
        case 2:   // out from the centre line
            let d = abs(lane) - beatPhase * 1.3
            return 0.20 + 0.80 * exp(-d * d * 7)
        default:  // all of them, breathing down the hall
            return 0.66 + 0.34 * sin(clock * 2.1 + row * 0.9)
        }
    }

    private func aimHeads(dt: Float) {
        // The kick opens the dimmers and lets them fall. Between kicks the rig
        // idles at a fraction, or there would be nothing left to open.
        for i in 0..<Self.heads {
            let lane = Self.lane(i)
            let row = Float(i / Self.lanes)
            var want = SIMD3<Float>.zero
            for l in 0..<Self.looks where weight[l] > 0.001 {
                want += weight[l] * aim(look: l, lane: lane, row: row, pivot: head[i].pivot)
            }
            // Motors have a top speed, and that is what gives a head its mass.
            let d = head[i].dir + (simd_normalize(want + 1e-4) - head[i].dir) * min(dt * 8, 1)
            head[i].dir = simd_normalize(d + 1e-5)

            // A few heads carry a quiet passage; the rest come in with level.
            let inner = i % Self.lanes == 1 || i % Self.lanes == 2
            let part = inner ? smoothstep(0.02, 0.20, energy) : smoothstep(0.18, 0.45, energy)
            let level = chaseLevel(lane: lane, row: row, index: i)
            head[i].intensity = part * ((0.12 + energy * 0.22 + kick * 0.95) * level
                                        + kick * 0.18 * dropness) + strobe * 0.25
            head[i].spread = 0.013 + weight[0] * 0.014 + weight[6] * 0.012 + kick * 0.004

            var c = Int(row) % 2 == 0 ? colourA : colourB
            c += (SIMD3(0.9, 0.95, 1.0) - c) * min(strobe * 0.4, 1)
            head[i].colour = c
        }
    }

    // MARK: - Lasers

    private func driveLasers(dt: Float) {
        laserScan += dt * (0.7 + gate.level[3] * 1.6 + dropness * 0.5)
        for l in 0..<4 {
            let want: Float = l == laserLook ? smoothstep(0.05, 0.25, energy) : 0
            laserLevel[l] += (want - laserLevel[l]) * min((want > laserLevel[l] ? 7 : 3) * dt, 1)
        }
        let drive = 0.55 + gate.level[3] * 0.25 + kick * 0.55
        let first = Self.diodes[palette % Self.diodes.count]
        let second = Self.diodes[(palette + 1) % Self.diodes.count]

        // Liquid sky: one flat sheet over your head, tilting like water.
        let sway = sin(laserScan * 0.5) * 0.10
        let droop = -0.052 + sin(laserScan * 0.37) * 0.035
        figure[0] = Figure(
            apex: Self.scanners[2], intensity: laserLevel[0] * drive,
            dir: simd_normalize(SIMD3(0, droop, 1)), half: 0.62,
            side: simd_normalize(SIMD3(1, sway, 0)), roll: laserScan,
            colour: first)

        // Two sheets on edge, scissoring through each other.
        for h in 0..<2 {
            let s: Float = h == 0 ? -1 : 1
            let lean = sin(laserScan * 0.8) * 0.9
            let dir = simd_normalize(SIMD3(-s * (0.24 + 0.10 * sin(laserScan * 0.43)), -0.13, 1))
            let across = simd_normalize(SIMD3(cos(lean) * s, sin(lean), 0))
            figure[1 + h] = Figure(
                apex: Self.scanners[h], intensity: laserLevel[1] * drive,
                dir: dir, half: 0.40, side: across, roll: laserScan * s,
                colour: h == 0 ? first : second)
        }

        // The tunnel, wandering so that the camera passes through its wall.
        let wander = SIMD3<Float>(sin(laserScan * 0.31) * 0.05, -0.085 + cos(laserScan * 0.23) * 0.03, 1)
        figure[3] = Figure(
            apex: Self.scanners[2], intensity: laserLevel[2] * drive,
            dir: simd_normalize(wander),
            half: 0.17 + 0.05 * sin(laserScan * 0.6) + kick * 0.018,
            roll: laserScan * 0.8, colour: first, isTunnel: true)

        // Fans, raking the hall from both corners.
        let perHead = Self.lines / 2
        for k in 0..<Self.lines {
            let h = k / perHead
            let s: Float = h == 0 ? -1 : 1
            let f = Float(k % perHead) / Float(perHead - 1) * 2 - 1
            let open = 0.36 + 0.16 * sin(laserScan * 0.9)
            let tilt = -0.16 + sin(laserScan * 0.7 + Float(h) * .pi) * 0.12
            let d = SIMD3(-s * 0.22 + f * open, tilt + f * f * 0.05, 1)
            line[k] = SIMD4(simd_normalize(d), laserLevel[3] * drive)
        }
        lineColour = (first, second)
    }
    private var lineColour = (SIMD3<Float>.zero, SIMD3<Float>.zero)

    private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Where a point lands on screen, in units of half the picture's height.
    private func onScreen(_ p: SIMD3<Float>) -> SIMD2<Float> {
        let rel = p - camPos
        let depth = simd_dot(rel, camFwd)
        guard depth > 0.5 else { return SIMD2(repeating: 99) }
        return SIMD2(simd_dot(rel, camRight), simd_dot(rel, camUp)) * (Self.focal / depth)
    }

    // MARK: - Upload

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let total = Self.headerFloats + Self.heads * 16 + Self.figures * 16 + Self.lines * 4
        assert(total * 4 <= SceneCatalog.sceneBufferBytes)
        let f = pointer.bindMemory(to: Float.self, capacity: total)
        var o = 0
        func put(_ v: SIMD3<Float>, _ w: Float) {
            f[o] = v.x; f[o + 1] = v.y; f[o + 2] = v.z; f[o + 3] = w
            o += 4
        }
        put(camPos, clock)
        put(camRight, 0)
        put(camUp, 0)
        put(camFwd, 0)
        put(SIMD3(gate.presence, kick, gate.level[2]), gate.level[3])
        put(SIMD3(pulse, haze, beatPhase), Float(beatIndex % 4096))
        put(SIMD3(energy, dropness, strobe), laserLevel[3])
        put(colourA, 0)
        put(colourB, 0)
        put(lineColour.0, 0)
        for h in head {
            put(h.pivot, h.intensity)
            put(h.dir, h.spread)
            let lens = onScreen(h.pivot + h.dir * 0.26)
            put(h.colour, lens.x)
            put(SIMD3(lens.y, 0, 0), 0)
        }
        for g in figure {
            put(g.apex, g.intensity)
            put(g.dir, g.half)
            put(g.side, g.roll)
            put(g.colour, g.isTunnel ? 1 : 0)
        }
        for l in line { put(SIMD3(l.x, l.y, l.z), l.w) }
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
