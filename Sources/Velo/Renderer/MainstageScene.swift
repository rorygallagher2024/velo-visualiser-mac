import Foundation
import Metal
import simd

/// "Mainstage" — a festival stage, from somewhere in the crowd.
///
/// This is the one visual that is allowed to be expensive. Everything else in
/// the catalogue is built to react first and look good second; this one is
/// built to look like a photograph of a place, and it spends several offscreen
/// passes getting there (see ``ScenePassGraph``, and `MainstageShaders.swift`
/// for what each pass does).
///
/// This file is the *show*: where everything is rigged, and the operator that
/// runs it. The picture is in the shader.
///
/// **It is rigged like a real stage.** Ground-supported roof on four towers,
/// three lighting trusses, moving heads hung under them and standing on the
/// deck, blinders between the heads, strobes across the back, a PA of two
/// flown line arrays, one a side, and a line of subs along the ground in front,
/// all to the proportions of real touring boxes. Beam origins sit exactly where
/// a fixture is drawn, because the eye reads structure from where the light
/// comes from.
///
/// **It is a show, not a pattern.** A small state machine watches the energy and
/// runs the rig the way an operator would: a few searching beams in a
/// breakdown, more of the rig brought in as it builds, everything at once on a
/// drop with the blinders on the crowd and the CO2 fired. Changes land on the
/// phrase, never in the middle of one.
///
/// **Two colours at a time.** A rig run through a rainbow reads as a
/// screensaver. A lighting designer picks a pair and commits, so the heads, the
/// screens, the pixel tubes and the glow on the steel all share one palette and
/// move to the next together.
final class MainstageScene: VeloScene {

    let name = "Mainstage"

    /// Focal length, in half picture heights. A normal lens, a little long.
    static let focal: Float = 1.963

    // MARK: Rig

    /// Four groups of eight: front truss, mid truss, deck, tower ladders.
    static let groupSize = 8
    static let movers = 32
    static let jets = 6
    /// Two scanner projectors. A real scanner is one aperture drawing a figure
    /// fast enough that the eye integrates it into a solid fan; a set of static
    /// line lights sharing an apex is the same picture for far less.
    static let laserHeads = 2
    static let laserFan = 8
    static let laserStart = movers + jets
    static let beams = movers + jets + laserHeads * laserFan
    static let floatsPerBeam = 16
    static let headerFloats = 48
    static let spectrumBins = 64
    private static let looks = 6
    private static let wallModes = 6

    let passes: [ScenePass] = [
        ScenePass(fragment: "msField", scale: 0.125),
        ScenePass(fragment: "msPeople", scale: 0.45, alternates: true),
        ScenePass(fragment: "msSurface"),
        ScenePass(fragment: "msVolume", scale: 0.5),
        ScenePass(fragment: "msComposite"),
        ScenePass(fragment: "msBloom0", scale: 0.25),
        ScenePass(fragment: "msBloom1", scale: 0.125),
        ScenePass(fragment: "msBloom2", scale: 0.0625),
        ScenePass(fragment: "msBloom3", scale: 0.03125),
        ScenePass(fragment: "msBloom4", scale: 0.015625),
    ]

    private struct Beam {
        var pivot = SIMD3<Float>.zero
        var dir = SIMD3<Float>(0, -1, 0)
        var colour = SIMD3<Float>(repeating: 1)
        var intensity: Float = 0
        var length: Float = 60
        /// Radius at the lens, and how fast the cone opens per metre.
        var radius: Float = 0.10
        var spread: Float = 0.03
        /// Gobo rotation. The pattern that breaks a beam into shafts.
        var gobo: Float = 0
    }

    private var beam = [Beam](repeating: Beam(), count: beams)

    // MARK: Audio

    private var gate = BandGate()
    private var binFloor = SpectrumFloor(count: AudioEngine.binCount)

    /// Where the wall's spectrum starts, in analyser bins.
    ///
    /// `AudioEngine` lays its 128 bins out logarithmically from 20 Hz, but the
    /// FFT behind them is 1024 points — about 47 Hz per bin at 48 kHz. Every
    /// log bin below roughly 96 Hz therefore maps onto the *same* FFT bin, the
    /// one carrying the DC leakage: bins 0…28 are one duplicated, permanently
    /// hot value. Skipping them costs nothing, because they were never
    /// independent data — and the low end still drives the rig through
    /// `BandGate`, which reads the third-octave bands rather than these bins.
    private static let firstBin = 29
    /// Fast up, slow down. `SpectrumFloor` does no output smoothing at all, so
    /// feeding it straight to the screen would strobe.
    private var columns = ColumnBallistics(count: spectrumBins)
    /// Master gate for the screens, eased to zero in a silent room.
    private var wallLevel: Float = 0

    // MARK: Show state

    private var clock: Float = 0
    private var sweep: Float = 0
    private var pulse: Float = 0
    private var haze: Float = 0.6

    private var beatPhase: Float = 0
    private var beatPeriod: Float = 0.5
    private var lastBeat = 0
    private var lastBeatAt: Float = 0
    private var lastAdvanceAt: Float = 0
    /// Beats since the show began. Phrases are counted off this.
    private var beatIndex = 0
    /// True only on the frame a phrase begins.
    private var phraseEdge = false

    /// Slow energy average — what the "operator" is reacting to, deliberately
    /// laggy so a single loud bar does not trip a drop.
    private var energy: Float = 0
    /// 0…1 how far into a drop we are. Drives strobes, blinders, jets, hands.
    private var dropness: Float = 0
    private var dropArmed = true
    private var strobe: Float = 0
    private var blinder: Float = 0
    private var handsUp: Float = 0
    private var co2: Float = 0
    private var crowdBeat: Float = 0

    private var weight = [Float](repeating: 0, count: looks)
    private var wantLook = 0
    private var chase = 0

    private var wallFrom = 0
    private var wallTo = 0
    private var wallMix: Float = 1

    private var palette = 0
    private var colourA = palettes[0].0
    private var colourB = palettes[0].1

    /// 0…1 how hard the scanners are running. Bursts, not a constant presence:
    /// a laser that never stops is scenery, and stops being an event.
    private var laserFire: Float = 0
    private var laserHold: Float = 0
    private var laserScan: Float = 0
    private var laserPattern = 0

    private var camAngle: Float = 0
    private var camPos = SIMD3<Float>(0, 2.98, 9.6)
    private var camRight = SIMD3<Float>(1, 0, 0)
    private var camUp = SIMD3<Float>(0, 1, 0)
    private var camFwd = SIMD3<Float>(0, 0, -1)

    private var rng = Rng(seed: 0x5A6E_0F17)

    /// Pairs, in linear light. Deeply saturated on purpose: the haze and the
    /// tone curve both pull colour toward white, so a gel that already looks
    /// pastel here comes out grey.
    private static let palettes: [(SIMD3<Float>, SIMD3<Float>)] = [
        (SIMD3(0.07, 0.16, 1.00), SIMD3(1.00, 0.34, 0.05)),   // congo, amber
        (SIMD3(1.00, 0.05, 0.42), SIMD3(0.04, 0.62, 1.00)),   // magenta, cyan
        (SIMD3(0.03, 0.85, 0.60), SIMD3(0.38, 0.08, 1.00)),   // aqua, violet
        (SIMD3(1.00, 0.05, 0.03), SIMD3(1.00, 0.46, 0.18)),   // red, tungsten
        (SIMD3(0.10, 0.34, 1.00), SIMD3(0.62, 0.80, 1.00)),   // steel, ice
        (SIMD3(0.95, 0.10, 0.62), SIMD3(1.00, 0.30, 0.04)),   // pink, orange
    ]

    init() {
        weight[0] = 1
        columns.attackRate = 50
        columns.releaseRate = 8
        // A screen is not an instrument: it should stay dark until something is
        // clearly playing and keep climbing well past the point a meter pegs.
        binFloor.headroom = 0.11        // ~8 dB above the learned floor
        binFloor.span = 0.60            // ~46 dB of travel before it pegs
        binFloor.floorFreeze = 0.12     // keeps learning under a sustained tone
        placeFixtures()
    }

    /// Positions are shared with the shader's trusses and towers. Moving one
    /// means moving the other.
    private func placeFixtures() {
        for i in 0..<Self.movers {
            let j = i % Self.groupSize
            let lane = Float(j) / Float(Self.groupSize - 1) * 2 - 1
            let side: Float = j < 4 ? -1 : 1
            let rung = Float(j % 4)
            switch i / Self.groupSize {
            case 0: beam[i].pivot = SIMD3(lane * 8.4, 11.42, -10.6)
            case 1: beam[i].pivot = SIMD3(lane * 7.6, 11.82, -13.4)
            case 2: beam[i].pivot = SIMD3(side * (4.9 + rung * 1.15), 2.74, -15.6)
            default: beam[i].pivot = SIMD3(side * 9.74, 4.6 + rung * 1.95, -10.5)
            }
        }
        for j in 0..<Self.jets {
            let xs: [Float] = [-9.0, -6.4, -3.8, 3.8, 6.4, 9.0]
            beam[Self.movers + j] = Beam(
                pivot: SIMD3(xs[j], 2.25, -9.9),
                dir: simd_normalize(SIMD3(0, 1, 0.05)),
                length: 0, radius: 0.10, spread: 0.15)
        }
        for h in 0..<Self.laserHeads {
            let side: Float = h == 0 ? -1 : 1
            for k in 0..<Self.laserFan {
                let i = Self.laserStart + h * Self.laserFan + k
                beam[i].pivot = SIMD3(side * 5.9, 12.75, -10.2)
                beam[i].length = 90
            }
        }
    }

    // MARK: - Update

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        binFloor.update(bins: audio.currentBins(), dt: dt)
        columns.update(
            targets: ColumnBallistics.fold(
                Array(binFloor.value[Self.firstBin...]), into: Self.spectrumBins),
            dt: dt)

        // A silent room must leave the screens dark, so every mode is
        // multiplied by one gate that does reach zero.
        let wantWall = smoothstep(0.06, 0.34, gate.presence)
        wallLevel += (wantWall - wallLevel) * min((wantWall > wallLevel ? 6.0 : 1.3) * dt, 1)

        clock += dt
        advanceBeat(dt: dt)
        advanceShow(dt: dt)

        sweep += dt * (0.3 + gate.level[2] * 0.9 + dropness * 1.1)
        haze += (0.55 + gate.presence * 0.35 + co2 * 0.25 - haze) * min(dt * 1.4, 1)

        for l in 0..<Self.looks {
            weight[l] += ((l == wantLook ? 1 : 0) - weight[l]) * min(dt * 3.0, 1)
        }
        let pair = Self.palettes[palette]
        colourA += (pair.0 - colourA) * min(dt * 2.4, 1)
        colourB += (pair.1 - colourB) * min(dt * 2.4, 1)
        wallMix = min(1, wallMix + dt * 1.6)

        aimFixtures(dt: dt)
        driveJets()
        driveLasers(dt: dt)
        moveCamera(dt: dt)
    }

    private func advanceBeat(dt: Float) {
        phraseEdge = false
        let bus = BeatBus.current
        if BeatBus.showBeatsOnVisuals, bus.beatCount != lastBeat {
            let since = clock - lastBeatAt
            if since > 0.3, since < 1.5 { beatPeriod += (since - beatPeriod) * 0.25 }
            lastBeatAt = clock
            lastBeat = bus.beatCount
            beatPhase = 0
            pulse = 1
            // The free-running phase below may have rolled over a moment before
            // the real beat arrived. Counting both would run the phrases fast.
            if clock - lastAdvanceAt > beatPeriod * 0.35 { countBeat() }
        }
        pulse = max(0, pulse - dt * 3.4)
        beatPhase += dt / max(beatPeriod, 0.15)
        if beatPhase >= 1 { beatPhase -= 1; countBeat() }
    }

    private func countBeat() {
        lastAdvanceAt = clock
        beatIndex += 1
        // Sixteen beats is a phrase: about eight seconds at house tempo, long
        // enough for a look to be a look.
        guard beatIndex % 16 == 0 else { return }
        phraseEdge = true
        wantLook = pick(Self.looks, not: wantLook)
        chase = pick(4, not: chase)
        // The screens change on the phrase too, but not on every one, so they
        // and the rig do not lock-step and read as a single object.
        if rng.next() > 0.35 {
            wallFrom = wallTo
            wallTo = pick(Self.wallModes, not: wallTo)
            wallMix = 0
        }
        if beatIndex % 64 == 0 { palette = pick(Self.palettes.count, not: palette) }
    }

    private func pick(_ count: Int, not current: Int) -> Int {
        (current + 1 + Int(rng.next() * Float(count - 1))) % count
    }

    /// The operator. Energy is deliberately slow; everything else keys off it.
    ///
    /// The asymmetry is the point: a drop arrives fast and leaves slowly, which
    /// is how a room actually feels.
    private func advanceShow(dt: Float) {
        let raw = gate.presence * 0.6 + gate.level[0] * 0.4
        energy += (raw - energy) * min((raw > energy ? 1.6 : 0.45) * dt, 1)

        let wantDrop = smoothstep(0.40, 0.78, energy)
        dropness += (wantDrop - dropness) * min((wantDrop > dropness ? 4.5 : 0.9) * dt, 1)

        // Strobes only in the top of a drop, on the beat grid, and short.
        //
        // These flash the *fixtures*, never the frame. Full-screen flashing is
        // what a user reported as a photosensitivity concern on the Android
        // build, so the light a strobe throws into the air is capped in the
        // shader and the whole effect obeys the beat-flash switch.
        let allowed: Float = BeatBus.showBeatsOnVisuals ? 1 : 0
        let gateLevel = smoothstep(0.62, 0.92, dropness) * allowed
        let flash = beatPhase < 0.25 ? powf(1 - beatPhase * 4, 2) : 0
        strobe += (gateLevel * flash - strobe) * min(dt * 26, 1)
        // Blinders are tungsten: they come up quickly and the filaments take
        // their time cooling, so they glow orange on the way down.
        let accent: Float = beatIndex % 4 == 0 ? 1 : 0
        let wantBlind = gateLevel * accent * (beatPhase < 0.4 ? 1 : 0)
        blinder += (wantBlind - blinder) * min(dt * (wantBlind > blinder ? 14 : 3.2), 1)

        handsUp += (smoothstep(0.30, 0.72, dropness) - handsUp) * min(dt * 1.1, 1)
        // The crowd's own count of the beat. It runs at the tempo and leans
        // toward the grid, because a detected beat arrives as a jump and a
        // field of people cannot.
        crowdBeat += dt / max(beatPeriod, 0.15)
        let behind = Float(beatIndex) + beatPhase - crowdBeat
        crowdBeat += (behind - behind.rounded()) * min(dt * 5, 1)
        if crowdBeat > 1024 { crowdBeat -= 1024 }

        // CO2 fires as a drop lands and on each phrase after it. Constant jets
        // are fog; the point is that they stop.
        if dropness > 0.7, dropArmed || phraseEdge { co2 = 1; dropArmed = false }
        if dropness < 0.35 { dropArmed = true }
        co2 = max(0, co2 - dt * 0.55)

        if laserHold > 0 {
            laserHold -= dt
        } else if phraseEdge, dropness > 0.45, rng.next() > 0.4 {
            laserHold = 4 + rng.next() * 4
            laserPattern = Int(rng.next() * 3) % 3
        }
        let wantLaser: Float = laserHold > 0 ? 1 : 0
        laserFire += (wantLaser - laserFire) * min((wantLaser > laserFire ? 9 : 2.4) * dt, 1)
        laserScan += dt * (1.1 + gate.level[3] * 2.4)
    }

    private func moveCamera(dt: Float) {
        // In the crowd, not orbiting it: a slow drift from up on somebody's
        // shoulders, near enough to the heads to be among them and high enough
        // to see over the front row to the subs along the foot of the stage.
        camAngle += dt * 0.055
        let x = sin(camAngle) * 4.4
        let z = 9.4 + cos(camAngle * 0.73) * 2.4
        let bob = sin(crowdBeat * .pi) * 0.030 * (0.4 + dropness)
        camPos = SIMD3(x, 2.98 + sin(camAngle * 0.51) * 0.24 + bob, z)
        let target = SIMD3<Float>(x * 0.25, 6.35, -14)
        camFwd = simd_normalize(target - camPos)
        camRight = simd_normalize(simd_cross(camFwd, SIMD3(0, 1, 0)))
        camUp = simd_cross(camRight, camFwd)
    }

    // MARK: - Choreography

    /// Where a fixture points in one look. Unnormalised.
    ///
    /// `lane` runs -1…1 across the stage, so anything odd in `lane` comes out
    /// mirrored about the centre line, which is how rigs are programmed.
    private func aim(look: Int, index i: Int, lane: Float, side: Float) -> SIMD3<Float> {
        let group = i / Self.groupSize
        let onDeck = group == 2
        let tower = group == 3
        let s = sweep
        switch look {
        case 0:   // curtain: the whole rig straight down, swaying as one
            if onDeck { return SIMD3(lane * 0.30, 1, 0.22) }
            if tower { return SIMD3(-side * 0.62, -0.30 + sin(s * 0.6) * 0.14, 0.75) }
            return SIMD3(lane * 0.34 + sin(s * 0.6) * 0.20, -1, 0.40 + cos(s * 0.4) * 0.16)
        case 1:   // out over the crowd: the money look
            let tilt = sin(s * 0.7 + lane * 2.2) * 0.17
            if onDeck { return SIMD3(lane * 0.95, 0.62 + tilt, 0.80) }
            return SIMD3(lane * 0.80 + sin(s * 0.5) * 0.28, -0.20 + tilt, 0.95)
        case 2:   // everything through one moving point above the pit
            let p = SIMD3<Float>(sin(s * 0.8) * 4, 5.2 + sin(s * 0.51) * 1.6,
                                 -3 + cos(s * 0.6) * 3)
            return simd_normalize(p - beam[i].pivot)
        case 3:   // searchlights for the breakdown: slow, wide and apart
            let a = s * 0.3 + Float(i) * 0.79
            if onDeck || tower { return SIMD3(cos(a) * 0.75, 0.70, 0.35 + sin(a) * 0.35) }
            return SIMD3(cos(a) * 0.9, -0.42 + sin(a * 0.7) * 0.25, 0.8)
        case 4:   // mirrored cross: the two halves of the rig cutting through
                  // each other
            let c = cos(s * 0.45)
            if onDeck { return SIMD3(-lane * 1.1 * c, 1, 0.30) }
            return SIMD3(-lane * 1.15 * c, -0.60 + sin(s * 0.3) * 0.18, 0.55)
        default:  // wave: tilt running along the truss
            let w = sin(s * 1.3 + lane * .pi)
            if onDeck { return SIMD3(lane * 0.35, 0.9, 0.25 + w * 0.45) }
            return SIMD3(lane * 0.22, -0.52 + w * 0.42, 0.80)
        }
    }

    /// 0…1, which heads are lit right now.
    private func chaseLevel(index i: Int, lane: Float) -> Float {
        let j = i % Self.groupSize
        switch chase {
        case 0:  return 0.72 + 0.28 * sin(clock * 1.7 + lane * 2)
        case 1:  return (j + beatIndex) % 2 == 0 ? 1 : 0.10
        case 2:  // a comet running the length of the truss, one trip per beat
            let d = beatPhase * 2.4 - 1.2 - lane
            return 0.12 + 0.88 * exp(-d * d * 5)
        default: // out from the centre and back
            let d = abs(lane) - beatPhase * 1.2
            return 0.18 + 0.82 * exp(-d * d * 7)
        }
    }

    private func aimFixtures(dt: Float) {
        let low = gate.level[0]
        let high = gate.level[3]
        // How much of the rig is in use. A breakdown runs on the mid truss
        // alone; the rest is brought in as the track builds.
        let groupGain: [Float] = [
            smoothstep(0.16, 0.42, energy), 1,
            smoothstep(0.24, 0.50, energy), smoothstep(0.34, 0.62, energy),
        ]

        for i in 0..<Self.movers {
            let j = i % Self.groupSize
            let group = i / Self.groupSize
            let lane = Float(j) / Float(Self.groupSize - 1) * 2 - 1
            let side: Float = j < 4 ? -1 : 1

            var want = SIMD3<Float>.zero
            for l in 0..<Self.looks where weight[l] > 0.001 {
                want += weight[l] * aim(look: l, index: i, lane: lane, side: side)
            }
            // Motors have a top speed. Easing toward the target rather than
            // snapping to it is most of what makes a head look like it has
            // mass.
            let d = beam[i].dir + (simd_normalize(want + 1e-4) - beam[i].dir) * min(dt * 6, 1)
            beam[i].dir = simd_normalize(d + 1e-5)

            let level = chaseLevel(index: i, lane: lane)
            beam[i].intensity = groupGain[group]
                * ((0.08 + energy * 0.72) * (0.45 + low * 0.65) * level
                   + pulse * 0.35 * dropness)
                + strobe * 0.12
            // Tight for the aerial looks, opened up for the curtain.
            beam[i].spread = 0.020 + weight[0] * 0.022 + weight[3] * 0.010 + low * 0.006
            beam[i].gobo += dt * (0.25 + high * 0.8) * side

            let second = group == 1 || (group == 2 && j % 2 == 0)
            var c = second ? colourB : colourA
            // Strobes run open white, so pull the gel out as they fire.
            c += (SIMD3(0.9, 0.95, 1.0) - c) * min(strobe * 0.5, 1)
            beam[i].colour = c
        }
    }

    private func driveJets() {
        for j in 0..<Self.jets {
            // Outside in, each pair a beat of a moment after the last, so the
            // bank ripples rather than firing as one slab.
            let lag = Float(min(j, Self.jets - 1 - j)) * 0.07
            let a = min(max(co2 - lag, 0) / (1 - lag), 1)
            let i = Self.movers + j
            beam[i].intensity = smoothstep(0, 0.45, a)
            // Gas leaves fast and stalls: full height almost at once, then it
            // hangs and thins.
            beam[i].length = 7.5 * (1 - powf(a, 6)) * (0.55 + 0.45 * smoothstep(0, 0.5, a)) + 0.01
        }
    }

    /// Aims the two scanner fans. All three patterns stay low, because raking
    /// the crowd is what a scanner is for.
    private func driveLasers(dt: Float) {
        for h in 0..<Self.laserHeads {
            let side: Float = h == 0 ? -1 : 1
            for k in 0..<Self.laserFan {
                let i = Self.laserStart + h * Self.laserFan + k
                let f = Float(k) / Float(Self.laserFan - 1) * 2 - 1
                let d: SIMD3<Float>
                switch laserPattern {
                case 0:   // flat fan, sweeping the crowd like a barcode
                    let yaw = sin(laserScan * 0.7 + Float(h) * .pi) * 0.4
                    d = SIMD3(-side * 0.30 + f * 0.62 + yaw, -0.30 - abs(f) * 0.05, 0.95)
                case 1:   // cone: the fan rolls about its axis and draws a tunnel
                    let a = f * .pi + laserScan * 0.9 * side
                    d = SIMD3(-side * 0.30 + cos(a) * 0.34, -0.20 + sin(a) * 0.26, 0.94)
                default:  // on edge, combing down through the crowd
                    let tilt = sin(laserScan * 0.9 + Float(h) * 2.2) * 0.16
                    d = SIMD3(-side * (0.42 + 0.12 * f), -0.20 + tilt + f * 0.24, 0.96)
                }
                beam[i].dir = simd_normalize(d)
                // Diode lines. A smooth hue sweep is the giveaway that something
                // is a shader rather than a laser, so each head runs one colour.
                beam[i].colour = Self.diodes[(palette + h) % Self.diodes.count]
                beam[i].intensity = laserFire * (0.55 + gate.level[3] * 0.6)
            }
        }
    }

    private static let diodes: [SIMD3<Float>] = [
        SIMD3(0.03, 1.00, 0.10),   // 520 nm green
        SIMD3(0.05, 0.22, 1.00),   // 450 nm blue
        SIMD3(1.00, 0.03, 0.05),   // 638 nm red
    ]

    /// How much light the wall throws into the room, and what colour.
    ///
    /// The shader treats the screen as an area light. Averaging the image it is
    /// showing would need another pass, and an estimate per mode is close
    /// enough that nobody can tell.
    private var wallGlow: SIMD3<Float> {
        let bass = gate.level[0]
        let mean = columns.level.reduce(0, +) / Float(Self.spectrumBins)
        func amount(_ mode: Int) -> Float {
            switch mode {
            case 0: return mean * 0.75
            case 1: return 0.20 + bass * 0.30
            case 2: return 0.12 + mean * 0.35
            case 3: return 0.18 + bass * 0.50
            case 4: return 0.16 + bass * 0.30
            default: return 0.40 * (1 - beatPhase * 0.6)
            }
        }
        let a = amount(wallFrom) * (1 - wallMix) + amount(wallTo) * wallMix
        return (colourA * 0.55 + colourB * 0.45) * a * wallLevel
    }

    private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Where a point lands on screen, in units of half the picture's height.
    private func onScreen(_ p: SIMD3<Float>) -> SIMD2<Float> {
        let rel = p - camPos
        let depth = simd_dot(rel, camFwd)
        guard depth > 0.5 else { return Self.offScreen }
        return SIMD2(simd_dot(rel, camRight), simd_dot(rel, camUp)) * (Self.focal / depth)
    }
    private static let offScreen = SIMD2<Float>(repeating: 99)

    // MARK: - Upload

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let total = Self.headerFloats + Self.beams * Self.floatsPerBeam + Self.spectrumBins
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
        put(SIMD3(gate.presence, gate.level[0], gate.level[2]), gate.level[3])
        put(SIMD3(pulse, haze, beatPhase), Float(beatIndex % 4096))
        put(SIMD3(energy, dropness, strobe), blinder)
        put(SIMD3(handsUp, crowdBeat, co2), laserFire)
        put(SIMD3(Float(wallFrom), Float(wallTo), wallMix), wallLevel)
        put(colourA, 0)
        put(colourB, 0)
        put(wallGlow, 0)
        for (i, b) in beam.enumerated() {
            put(b.pivot, b.intensity)
            put(b.dir, b.spread)
            put(b.colour, b.radius)
            let lens = i < Self.movers ? onScreen(b.pivot + b.dir * 0.26) : Self.offScreen
            put(SIMD3(b.length, b.gobo, lens.x), lens.y)
        }
        for i in 0..<Self.spectrumBins { f[o + i] = columns.level[i] }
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
