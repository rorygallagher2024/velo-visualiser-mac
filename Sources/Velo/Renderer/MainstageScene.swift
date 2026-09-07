import Foundation
import Metal

/// "Mainstage" — a festival stage, from somewhere in the crowd.
///
/// A rig on a truss, an LED wall, speaker stacks, CO2 jets, and fourteen rows of
/// people between you and all of it. One fullscreen fragment shader, no
/// geometry buffers, no textures.
///
/// **What makes this different from ``BeamworkScene``.** That scene is light in
/// an empty room: every beam is additive and nothing can block anything, which
/// is fine for a laser rig hanging in the void but is exactly what stops it
/// reading as a *place*. Here the world is solid first. Every primary ray is
/// tested against the deck, the towers, the roof truss, the speaker stacks and
/// the wall, and the beam integral is then run only as far as the nearest hit.
/// Beams therefore stop at the things they land on, the towers cut black
/// notches out of the haze, and the wall lights the backs of the people in
/// front of it. Occlusion is the whole reason it looks like a photograph of a
/// stage rather than a screensaver of one.
///
/// **The crowd is the hard part, and it is not particles.** Thousands of point
/// sprites would alias into fizz and could not occlude anything. Instead the
/// crowd is fourteen *rows*, each a plane at constant z carrying a
/// one-dimensional silhouette function: given where the view ray crosses that
/// plane, a hash gives the person standing there their own height, their own
/// bob phase, and whether their hands are up, and the ray is blocked if it
/// passes below that silhouette. Rows are walked near to far, so the first
/// block is the nearest — real depth ordering, exact occlusion, and it costs
/// fourteen hashes per pixel with no marching. Near rows are large and hide the
/// far ones, which is what gives the sea of heads its depth.
///
/// Because the rows are solid, the crowd punches genuine black holes in the
/// haze and the beams behind it. That silhouette — a black jagged sea against
/// blazing light — *is* the festival photograph, and it only exists because
/// the crowd occludes rather than accumulates.
///
/// **It is a show, not a pattern.** A small state machine watches the energy and
/// runs the rig the way an operator would: searching and slow in a breakdown,
/// chasing through a build, everything at once on a drop, with the blinders
/// turned on the crowd and the jets fired. The look changes on the bar line,
/// never mid-phrase. Reactivity alone gives you something that twitches; a
/// structure is what makes it feel directed.
final class MainstageScene: VeloScene {

    let name = "Mainstage"

    /// 18 moving heads on the rig, plus 4 CO2 jets. A jet is a short, wide,
    /// white line light pointing straight up, which is close enough to a column
    /// of lit gas that it did not earn its own code path.
    private static let movers = 18
    private static let jets = 4
    /// Two scanner projectors, five beams apiece.
    ///
    /// A real scanner is one aperture and one mirror pair drawing a figure fast
    /// enough that the eye integrates it into a solid fan. Five static line
    /// lights sharing an apex is the same picture for a fraction of the cost,
    /// and because they are intermittent they are skipped outright by the
    /// beam loop's early-out on almost every frame they are not firing.
    private static let laserHeads = 2
    private static let laserFan = 5
    private static let lasers = laserHeads * laserFan
    private static let beams = movers + jets + lasers
    private static let laserStart = movers + jets
    private static let floatsPerBeam = 12
    private static let spectrumBins = 64
    private static let looks = 4

    private struct Beam {
        var ax: Float = 0, ay: Float = 0, az: Float = 0
        var dx: Float = 0, dy: Float = -1, dz: Float = 0
        var r: Float = 1, g: Float = 1, b: Float = 1
        var intensity: Float = 0
        var length: Float = 40
        var width: Float = 0.05
    }

    private var beam = [Beam](repeating: Beam(), count: beams)
    private var apex = [(x: Float, y: Float, z: Float)](
        repeating: (0, 0, 0), count: beams)

    /// Eased weights over the looks — the rig morphs between them rather than
    /// cutting, for the same reason Beamwork does: a cut reads as a slideshow.
    private var weight = [Float](repeating: 0, count: looks)
    private var wantLook = 0

    private var gate = BandGate()
    private var binFloor = SpectrumFloor(count: AudioEngine.binCount)

    /// Where the wall's spectrum starts, in analyser bins.
    ///
    /// `AudioEngine` lays its 128 bins out logarithmically from 20 Hz, but the
    /// FFT behind them is 1024 points — about 47 Hz per bin at 48 kHz. Every
    /// log bin below roughly 96 Hz therefore maps onto the *same* FFT bin, the
    /// one carrying the DC leakage: bins 0…28 are one duplicated, permanently
    /// hot value, and the first forty bins hold only three distinct numbers.
    ///
    /// Spread across a 64-column screen that put a fixed saturated block down
    /// the left of the wall whatever the room was doing. Skipping them costs
    /// nothing, because they were never independent data — and the low end is
    /// still driving the beams, the jets and the crowd through `BandGate`,
    /// which reads the third-octave bands rather than these bins.
    private static let firstBin = 29
    /// The wall's columns need ballistics of their own. `SpectrumFloor` learns
    /// the quiet level per bin but, unlike `BandGate`, does no output
    /// smoothing at all — so feeding it straight to the screen puts raw
    /// per-frame FFT magnitudes on it and the bars strobe. Fast up, slow down,
    /// which is what an analyser does and what stops the jumping.
    private var columns = ColumnBallistics(count: spectrumBins)
    /// Master gate for the screen, eased to zero in a silent room.
    private var wallLevel: Float = 0

    private var clock: Float = 0
    private var sweep: Float = 0
    private var pulse: Float = 0
    private var haze: Float = 0.45

    private var beatPhase: Float = 0
    private var beatPeriod: Float = 0.5
    private var bar = 0
    private var lastBeat = 0
    private var lastBeatAt: Float = 0

    // MARK: Show state

    /// Slow energy average — what the "operator" is reacting to, deliberately
    /// laggy so a single loud bar does not trip a drop.
    private var energy: Float = 0
    /// 0…1 how far into a drop we are. Drives strobes, blinders, jets, hands.
    private var dropness: Float = 0
    private var strobe: Float = 0
    private var handsUp: Float = 0
    private var co2: Float = 0
    private var wallMode: Float = 0
    private var wantWallMode = 0
    private var crowdBob: Float = 0
    /// 0…1 how hard the scanners are running. Bursts, not a constant presence:
    /// a laser that never stops is scenery, and stops being an event.
    private var laserFire: Float = 0
    private var laserHold: Float = 0
    private var laserScan: Float = 0
    private var laserPattern = 0

    private var camAngle: Float = 0
    private var camPos = (x: Float(0), y: Float(1.7), z: Float(7))
    private var camRight = (x: Float(1), y: Float(0), z: Float(0))
    private var camUp = (x: Float(0), y: Float(1), z: Float(0))
    private var camFwd = (x: Float(0), y: Float(0), z: Float(-1))

    private var rng = Rng(seed: 0x5A6E_0F17)

    init() {
        weight[0] = 1
        // Not `instantAttack`: an LED panel has no mass, but the *signal* does
        // not either, and stepping straight to each frame's magnitude is
        // exactly the jitter. Fast enough to feel immediate, slow enough down
        // that a bar falls rather than flickers.
        columns.attackRate = 50
        columns.releaseRate = 8
        // A screen is not an instrument: it should stay dark until something is
        // clearly playing and should keep climbing well past the point a meter
        // would peg. The shared defaults (3.4 dB of headroom, 32 dB to full)
        // are tuned for a readout and put the wall at full scale on almost
        // anything, which is what made it look permanently saturated.
        binFloor.headroom = 0.11        // ~8 dB above the learned floor
        binFloor.span = 0.60            // ~46 dB of travel before it pegs
        binFloor.floorFreeze = 0.12     // keeps learning under a sustained tone
        placeFixtures()
    }

    /// Where the rig is hung. A back truss high over the deck, two front
    /// towers, and the jets along the downstage edge — roughly how a real
    /// mainstage is rigged, which matters because the beam origins are what
    /// the eye reads as structure.
    private func placeFixtures() {
        for i in 0..<Self.movers {
            if i < 10 {
                // Back truss, spanning the wall.
                let t = Float(i) / 9 * 2 - 1
                apex[i] = (t * 8.2, 12.2, -15.5)
            } else if i < 14 {
                // Stage-left tower ladder.
                let t = Float(i - 10) / 3
                apex[i] = (-9.6, 3.2 + t * 8.4, -11.4)
            } else {
                // Stage-right tower ladder.
                let t = Float(i - 14) / 3
                apex[i] = (9.6, 3.2 + t * 8.4, -11.4)
            }
            beam[i].ax = apex[i].x
            beam[i].ay = apex[i].y
            beam[i].az = apex[i].z
        }
        for j in 0..<Self.jets {
            let i = Self.movers + j
            let t = Float(j) / Float(Self.jets - 1) * 2 - 1
            apex[i] = (t * 7.0, 1.9, -10.2)
            beam[i] = Beam(
                ax: apex[i].x, ay: apex[i].y, az: apex[i].z,
                dx: 0, dy: 1, dz: 0,
                r: 0.86, g: 0.92, b: 1.0,
                intensity: 0, length: 7.5, width: 0.42)
        }
        // Scanners live outboard of the towers and high, so their fans open
        // across the pit rather than down onto the deck.
        for h in 0..<Self.laserHeads {
            let side: Float = h == 0 ? -1 : 1
            for k in 0..<Self.laserFan {
                let i = Self.laserStart + h * Self.laserFan + k
                apex[i] = (side * 8.6, 10.6, -11.0)
                beam[i].ax = apex[i].x
                beam[i].ay = apex[i].y
                beam[i].az = apex[i].z
                beam[i].length = 90
                beam[i].width = 0.010
            }
        }
    }

    // MARK: - Update

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        binFloor.update(bins: audio.currentBins(), dt: dt)
        // Averaged into columns rather than decimated: dropping every other bin
        // makes a narrow tone flicker on and off the wall as it drifts across a
        // bin boundary.
        columns.update(
            targets: ColumnBallistics.fold(
                Array(binFloor.value[Self.firstBin...]), into: Self.spectrumBins),
            dt: dt)

        // A silent room must leave the screen dark. Every mode below used to
        // carry a constant term — a cap highlight drawn at zero height, rings
        // on no audio gate at all — so the wall stayed lit with nothing
        // playing. One master gate off `presence`, which does reach zero.
        let wantWall = smoothstep(0.06, 0.34, gate.presence)
        let wallRate: Float = wantWall > wallLevel ? 6.0 : 1.3
        wallLevel += (wantWall - wallLevel) * min(wallRate * dt, 1)

        clock += dt
        advanceBeat(dt: dt)
        advanceShow(dt: dt)

        sweep += dt * (0.3 + gate.level[2] * 1.3 + dropness * 1.6)
        haze += (0.30 + gate.presence * 0.34 + co2 * 0.5 - haze) * min(dt * 1.4, 1)

        for l in 0..<Self.looks {
            let target: Float = l == wantLook ? 1 : 0
            weight[l] += (target - weight[l]) * min(dt * 3.0, 1)
        }

        aimFixtures()
        driveJets()
        driveLasers(dt: dt)
        moveCamera(dt: dt)
    }

    private func advanceBeat(dt: Float) {
        let bus = BeatBus.current
        if BeatBus.showBeatsOnVisuals, bus.beatCount != lastBeat {
            let since = clock - lastBeatAt
            if since > 0.3, since < 1.5 { beatPeriod += (since - beatPeriod) * 0.25 }
            lastBeatAt = clock
            lastBeat = bus.beatCount
            beatPhase = 0
            advanceBar()
            pulse = 1
        }
        pulse = max(0, pulse - dt * 3.4)
        beatPhase += dt / max(beatPeriod, 0.15)
        if beatPhase >= 1 { beatPhase -= 1; advanceBar() }
    }

    private func advanceBar() {
        bar = (bar + 1) % 4
        guard bar == 0 else { return }
        var next = Int(rng.next() * Float(Self.looks)) % Self.looks
        if next == wantLook { next = (next + 1) % Self.looks }
        wantLook = next
        // The wall changes on the phrase too, but on its own schedule, so wall
        // and rig do not lock-step and read as one object.
        if rng.next() > 0.45 { wantWallMode = (wantWallMode + 1) % 4 }
    }

    /// The operator. Energy is deliberately slow; everything else keys off it.
    ///
    /// The asymmetry is the point: a drop arrives fast and leaves slowly, which
    /// is how a room actually feels. Symmetric smoothing gives you a shape that
    /// fades in as gradually as it fades out, and no drop has ever felt like
    /// that.
    private func advanceShow(dt: Float) {
        let raw = gate.presence * 0.6 + gate.level[0] * 0.4
        let rate: Float = raw > energy ? 1.6 : 0.45
        energy += (raw - energy) * min(rate * dt, 1)

        let wantDrop = smoothstep(0.40, 0.78, energy)
        let dropRate: Float = wantDrop > dropness ? 4.5 : 0.9
        dropness += (wantDrop - dropness) * min(dropRate * dt, 1)

        // Strobe only in the top of a drop, and gated to the beat grid so it
        // pulses with the track instead of buzzing at an unrelated rate.
        //
        // Short and restrained on purpose. A half-beat ramp at full amplitude
        // is ~250 ms of near-white per beat, which blew the entire frame out —
        // the wall, the structure and the haze all clipped together and the
        // picture became a white rectangle. It is also precisely the
        // full-screen flashing that a user reported as a photosensitivity
        // concern on the Android build. A blinder hit is a quarter-beat punch
        // on the crowd and the air, not a global white-out.
        let strobeGate = smoothstep(0.62, 0.92, dropness)
        let flash = beatPhase < 0.25 ? powf(1 - beatPhase * 4, 2) : 0
        strobe += (strobeGate * flash - strobe) * min(dt * 26, 1)

        handsUp += (smoothstep(0.30, 0.72, dropness) - handsUp) * min(dt * 1.1, 1)
        crowdBob += dt * (1.4 + energy * 2.2)

        // Jets fire on the bar line at the top of a drop, then vent.
        if bar == 0, beatPhase < dt * 4, dropness > 0.7 { co2 = 1 }
        co2 = max(0, co2 - dt * 0.85)

        wallMode += (Float(wantWallMode) - wallMode) * min(dt * 2.2, 1)

        // Scanners come in on a bar line, run for a couple of bars, then go
        // away for a while. `laserHold` counts the burst down in seconds so the
        // length of a burst does not depend on the frame rate.
        if laserHold > 0 {
            laserHold -= dt
        } else if bar == 0, beatPhase < dt * 4, dropness > 0.45, rng.next() > 0.55 {
            laserHold = 2.4 + rng.next() * 2.6
            laserPattern = Int(rng.next() * 3) % 3
        }
        let wantLaser: Float = laserHold > 0 ? 1 : 0
        let laserRate: Float = wantLaser > laserFire ? 9.0 : 2.4
        laserFire += (wantLaser - laserFire) * min(laserRate * dt, 1)
        laserScan += dt * (1.1 + gate.level[3] * 2.4)
    }

    private func moveCamera(dt: Float) {
        // In the crowd, not orbiting it: a slow drift across the pit at head
        // height, with a bob that rides the beat. A wide orbit would sell the
        // geometry but lose the one thing that matters, which is being *in* it.
        camAngle += dt * 0.055
        let x = sin(camAngle) * 5.2
        let z = 6.4 + cos(camAngle * 0.7) * 2.1
        let bobY = sin(crowdBob * 2.0) * 0.045 * (0.4 + dropness)
        camPos = (x, 1.72 + bobY + gate.level[0] * 0.05, z)

        // Aim at the middle of the wall, a little above the deck.
        let target = (x: x * 0.18, y: Float(5.4), z: Float(-16.0))
        var fx = target.x - camPos.x, fy = target.y - camPos.y, fz = target.z - camPos.z
        let fl = sqrt(fx * fx + fy * fy + fz * fz) + 1e-6
        fx /= fl; fy /= fl; fz /= fl
        camFwd = (fx, fy, fz)
        var rx = -fz, ry = Float(0), rz = fx
        let rl = sqrt(rx * rx + ry * ry + rz * rz) + 1e-6
        rx /= rl; ry /= rl; rz /= rl
        camRight = (rx, ry, rz)
        camUp = (ry * fz - rz * fy, rz * fx - rx * fz, rx * fy - ry * fx)
    }

    // MARK: - Choreography

    private func aimFixtures() {
        let low = gate.level[0]
        let mid = gate.level[2]
        let high = gate.level[3]

        for i in 0..<Self.movers {
            let f = Float(i)
            let lane = f / Float(Self.movers - 1) * 2 - 1
            var dx: Float = 0, dy: Float = 0, dz: Float = 0

            // 0 — curtain: straight down over the deck, swaying as one.
            if weight[0] > 0.001 {
                let a = lane * 0.5 + sin(sweep * 0.6) * 0.3
                let w = weight[0]
                dx += w * sin(a); dy += w * -1.0; dz += w * (0.5 + cos(sweep * 0.4) * 0.2)
            }
            // 1 — out over the crowd, the money look: beams past the barrier
            // and over everyone's heads.
            if weight[1] > 0.001 {
                let a = sweep * 0.5 + f * 0.31
                let w = weight[1]
                dx += w * cos(a) * 0.55
                dy += w * (-0.20 + sin(sweep * 0.37 + f) * 0.14)
                dz += w * (0.92 + sin(a * 0.5) * 0.1)
            }
            // 2 — crossing through one moving point above the pit.
            if weight[2] > 0.001 {
                let px = sin(sweep * 0.8) * 4.0
                let py = 2.4 + sin(sweep * 0.51) * 1.4
                let pz = -2.0 + cos(sweep * 0.6) * 4.0
                var vx = px - apex[i].x, vy = py - apex[i].y, vz = pz - apex[i].z
                let l = sqrt(vx * vx + vy * vy + vz * vz) + 1e-5
                let w = weight[2]
                dx += w * vx / l; dy += w * vy / l; dz += w * vz / l
            }
            // 3 — searchlights for the breakdown: slow, up, and apart.
            if weight[3] > 0.001 {
                let a = sweep * 0.3 + f * 0.44
                let w = weight[3]
                dx += w * cos(a) * 0.8; dy += w * (0.62 + sin(sweep * 0.22 + f) * 0.2)
                dz += w * sin(a) * 0.8
            }

            let jitter = high * 0.045
            dx += sin(clock * 19 + f * 3.3) * jitter
            dz += cos(clock * 17 + f * 2.1) * jitter

            let l = sqrt(dx * dx + dy * dy + dz * dz) + 1e-5
            beam[i].dx = dx / l; beam[i].dy = dy / l; beam[i].dz = dz / l

            let chase = 0.5 + 0.5 * sin(beatPhase * 2 * .pi - f * 0.6)
            beam[i].intensity = (0.10 + energy * 0.55)
                * (0.3 + low * 0.8) * chase
                + pulse * 0.5 * dropness
                + strobe * 0.30
            beam[i].length = 80
            beam[i].width = 0.032 + low * 0.030

            let hue = f / Float(Self.movers) + clock * 0.03 + Float(wantLook) * 0.21
            let c = Self.rigColour(hue, warm: low, cold: mid + high,
                                   white: strobe * 0.55)
            beam[i].r = c.0; beam[i].g = c.1; beam[i].b = c.2
        }
    }

    private func driveJets() {
        for j in 0..<Self.jets {
            let i = Self.movers + j
            // Each jet lags its neighbour slightly, so the bank fires as a
            // ripple across the stage rather than as one flat slab.
            let lag = Float(j) * 0.06
            let a = max(0, co2 - lag)
            beam[i].intensity = a * a * 2.6
            beam[i].length = 5.0 + a * 4.5
            beam[i].width = 0.34 + (1 - a) * 0.30
        }
    }

    /// Aims the two scanner fans.
    ///
    /// Three patterns, and all three keep the fan *low* — a scanner's whole
    /// point is that it rakes the crowd, and the audience is what the beams
    /// have to land on for the reflections to read.
    private func driveLasers(dt: Float) {
        for h in 0..<Self.laserHeads {
            let side: Float = h == 0 ? -1 : 1
            for k in 0..<Self.laserFan {
                let i = Self.laserStart + h * Self.laserFan + k
                let f = Float(k) / Float(Self.laserFan - 1) * 2 - 1   // -1…1
                var dx: Float, dy: Float, dz: Float

                switch laserPattern {
                case 0:
                    // Flat fan, sweeping across the crowd like a barcode.
                    let yaw = sin(laserScan * 0.7 + Float(h) * 1.7) * 0.5
                    dx = -side * 0.55 + f * 0.42 + yaw
                    dy = -0.34 - abs(f) * 0.05
                    dz = 0.95
                case 1:
                    // Cone: the fan rolls about its own axis, which is what
                    // makes a scanner read as drawing a tunnel in the haze.
                    let roll = laserScan * 1.5 + Float(h) * 3.1
                    let a = f * 0.55
                    dx = -side * 0.42 + sin(a) * cos(roll) * 0.5
                    dy = -0.30 + sin(a) * sin(roll) * 0.42
                    dz = 0.94
                default:
                    // Vertical rake: the fan stands on edge and combs down
                    // through the crowd.
                    let tilt = sin(laserScan * 0.9 + Float(h) * 2.2) * 0.22
                    dx = -side * 0.50 + f * 0.10
                    dy = -0.26 + tilt + f * 0.30
                    dz = 0.96
                }

                let l = sqrt(dx * dx + dy * dy + dz * dz) + 1e-5
                beam[i].dx = dx / l; beam[i].dy = dy / l; beam[i].dz = dz / l

                // Diode lines, not gel: saturated and narrow. Green is the
                // brightest line there is, so the fans lead on it.
                let c = Self.laserColour(Float(h) * 0.5 + Float(k) * 0.08
                                         + clock * 0.05)
                beam[i].r = c.0; beam[i].g = c.1; beam[i].b = c.2
                beam[i].intensity = laserFire * (0.55 + gate.level[3] * 0.6)
                    * (0.75 + 0.25 * sin(laserScan * 6 + Float(k) * 1.3))
                beam[i].width = 0.009 + gate.level[0] * 0.004
            }
        }
    }

    /// Real diode wavelengths. A smooth hue sweep is the giveaway that
    /// something is a shader rather than a laser.
    private static func laserColour(_ t: Float) -> (Float, Float, Float) {
        let palette: [(Float, Float, Float)] = [
            (0.15, 1.00, 0.30),   // 532 nm green
            (0.22, 0.70, 1.00),   // 445 nm blue
            (1.00, 0.16, 0.40),   // 638 nm red
            (0.25, 1.00, 0.88),   // cyan
        ]
        let n = palette.count
        let i = Int((t - floorf(t)) * Float(n)) % n
        return palette[i]
    }

    /// Rig colours. Moving heads are not lasers: they run through gel and read
    /// as broader, milkier colour, and they wash to white when the strobes hit.
    private static func rigColour(_ t: Float, warm: Float, cold: Float, white: Float)
        -> (Float, Float, Float)
    {
        let palette: [(Float, Float, Float)] = [
            (1.00, 0.28, 0.52),   // magenta
            (0.30, 0.62, 1.00),   // congo blue
            (0.20, 1.00, 0.72),   // aqua
            (1.00, 0.66, 0.24),   // amber
            (0.72, 0.36, 1.00),   // violet
        ]
        let n = palette.count
        let f = (t - floorf(t)) * Float(n)
        let i = Int(f) % n
        let j = (i + 1) % n
        let k = f - floorf(f)
        let mixK = k * k * (3 - 2 * k)
        var r = palette[i].0 + (palette[j].0 - palette[i].0) * mixK
        var g = palette[i].1 + (palette[j].1 - palette[i].1) * mixK
        var b = palette[i].2 + (palette[j].2 - palette[i].2) * mixK
        r = min(1, r * (1 + warm * 0.3))
        b = min(1, b * (1 + cold * 0.22))
        // Strobes are open white, so pull the gel out as they fire.
        r += (1 - r) * white; g += (1 - g) * white; b += (1 - b) * white
        return (min(1, r), min(1, g), min(1, b))
    }

    private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: - Upload

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let f = pointer.bindMemory(
            to: Float.self,
            capacity: 36 + Self.beams * Self.floatsPerBeam + Self.spectrumBins)
        f[0] = camPos.x;   f[1] = camPos.y;   f[2] = camPos.z;   f[3] = 0
        f[4] = camRight.x; f[5] = camRight.y; f[6] = camRight.z; f[7] = 0
        f[8] = camUp.x;    f[9] = camUp.y;    f[10] = camUp.z;   f[11] = 0
        f[12] = camFwd.x;  f[13] = camFwd.y;  f[14] = camFwd.z;  f[15] = 0
        f[16] = gate.presence
        f[17] = gate.level[0]
        f[18] = gate.level[2]
        f[19] = gate.level[3]
        f[20] = clock
        f[21] = pulse
        f[22] = haze
        f[23] = beatPhase
        f[24] = energy
        f[25] = dropness
        f[26] = strobe
        f[27] = handsUp
        f[28] = crowdBob
        f[29] = wallMode
        f[30] = co2
        f[31] = laserFire
        f[32] = wallLevel
        f[33] = 0; f[34] = 0; f[35] = 0

        var o = 36
        for i in 0..<Self.beams {
            let b = beam[i]
            f[o] = b.ax; f[o + 1] = b.ay; f[o + 2] = b.az; f[o + 3] = b.intensity
            f[o + 4] = b.dx; f[o + 5] = b.dy; f[o + 6] = b.dz; f[o + 7] = b.length
            f[o + 8] = b.r; f[o + 9] = b.g; f[o + 10] = b.b; f[o + 11] = b.width
            o += 12
        }
        for i in 0..<Self.spectrumBins { f[o + i] = columns.level[i] }
    }

    // MARK: - Shader

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)

        constant int BEAMS  = \(Self.beams);
        constant int MOVERS = \(Self.movers);
        constant int LASER0 = \(Self.laserStart);
        constant int ROWS   = 14;
        constant int CABS   = 10;

        struct Data {
            float4 camPos;
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float4 audio;      // presence, bass, mid, treble
            float4 timing;     // clock, pulse, haze, beatPhase
            float4 show;       // energy, dropness, strobe, handsUp
            float4 extra;      // crowdBob, wallMode, co2, laserFire
            float4 extra2;     // wallLevel, -, -, -
            float4 beam[BEAMS * 3];
            float4 spec[\(Self.spectrumBins / 4)];
        };

        static inline float hash11(float n) {
            return fract(sin(n) * 43758.5453123);
        }
        static inline float hash21(float2 p) {
            return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453123);
        }

        static inline float specAt(constant Data &d, float t) {
            int i = clamp(int(t * \(Self.spectrumBins).0), 0, \(Self.spectrumBins - 1));
            return d.spec[i >> 2][i & 3];
        }

        // ------------------------------------------------------------------
        // Solids
        // ------------------------------------------------------------------

        /// Slab test for an axis-aligned box. Returns the near hit distance, or
        /// a large number when the ray misses, and hands back the face normal
        /// so the surface can be shaded without a second pass.
        static inline float boxHit(float3 ro, float3 rd, float3 lo, float3 hi,
                                   thread float3 &nrm)
        {
            float3 inv = 1.0 / rd;
            float3 t0 = (lo - ro) * inv;
            float3 t1 = (hi - ro) * inv;
            float3 tn = min(t0, t1);
            float3 tf = max(t0, t1);
            float tNear = max(max(tn.x, tn.y), tn.z);
            float tFar  = min(min(tf.x, tf.y), tf.z);
            if (tFar < max(tNear, 0.0)) { return 1.0e9; }
            // The axis whose near plane was crossed last is the face that
            // was hit; comparing against tNear picks it without a branch tree.
            nrm = -sign(rd) * step(tn.yzx, tn.xyz) * step(tn.zxy, tn.xyz);
            return tNear > 0.0 ? tNear : tFar;
        }

        /// Ray against a capsule — a segment with a radius.
        ///
        /// Same quadratic as the beam integral: the squared distance from the
        /// ray to the segment's line is quadratic in t, so where that equals
        /// r^2 is a root solve, and the caps are handled by clamping the
        /// segment parameter. A moving head's barrel is a cylinder, so this is
        /// both the cheapest and the most honest primitive for it.
        static inline float capsuleHit(float3 ro, float3 rd, float3 a, float3 b,
                                       float r, thread float3 &nrm)
        {
            float3 ba = b - a;
            float3 oa = ro - a;
            float baba = dot(ba, ba);
            float bard = dot(ba, rd);
            float baoa = dot(ba, oa);
            float rdoa = dot(rd, oa);
            float oaoa = dot(oa, oa);

            float qa = baba - bard * bard;
            float qb = baba * rdoa - baoa * bard;
            float qc = baba * oaoa - baoa * baoa - r * r * baba;
            float h = qb * qb - qa * qc;
            if (h < 0.0) { return 1.0e9; }
            h = sqrt(h);
            float t = (-qb - h) / qa;
            float y = baoa + t * bard;
            if (y > 0.0 && y < baba) {          // barrel
                if (t < 0.0) { return 1.0e9; }
                nrm = normalize((oa + t * rd - ba * y / baba) / r);
                return t;
            }
            // Caps.
            float3 oc = (y <= 0.0) ? oa : ro - b;
            qb = dot(rd, oc);
            qc = dot(oc, oc) - r * r;
            h = qb * qb - qc;
            if (h <= 0.0) { return 1.0e9; }
            t = -qb - sqrt(h);
            if (t < 0.0) { return 1.0e9; }
            nrm = normalize(oc + t * rd);
            return t;
        }

        /// One flown line array.
        ///
        /// The thing that was wrong before: the cabinets were separated boxes.
        /// A real array is rigged *tight* — the boxes hinge at the front and
        /// splay at the back, so from the front they are a single continuous
        /// column with thin seams between them, not a stack of crates with
        /// daylight in the gaps. So the geometry here is three contiguous
        /// sections that share their faces, and every cabinet seam, the
        /// waveguide throat and the driver grilles are drawn on the face
        /// instead of modelled.
        ///
        /// That is also four box tests a side instead of thirteen, which is
        /// most of the reason this got cheaper rather than dearer.
        ///
        /// The three sections differ in down-angle: near-vertical at the top
        /// throwing to the back of the field, stepping forward and steepening
        /// toward the bottom to cover the pit. That progression is the J.
        static inline float lineArrayHit(float3 ro, float3 rd, float side,
                                         thread float3 &nrm, thread int &kind)
        {
            float x0 = side * 10.7, x1 = side * 11.85;
            float lo = min(x0, x1), hi = max(x0, x1);
            float3 n;

            // One bound around the array. Most pixels miss it outright.
            float bound = boxHit(ro, rd, float3(lo - 0.08, 3.3, -13.0),
                                 float3(hi + 0.08, 12.5, -10.9), n);
            if (bound > 1.0e8) { return 1.0e9; }

            float best = 1.0e9;

            // The bumper it all flies from. Every array has one and it reads.
            float t = boxHit(ro, rd, float3(lo - 0.07, 11.9, -12.6),
                             float3(hi + 0.07, 12.45, -11.6), n);
            if (t < best) { best = t; nrm = n; kind = 6; }

            // Upper section: hanging almost straight.
            t = boxHit(ro, rd, float3(lo, 8.75, -12.5), float3(hi, 11.9, -11.55), n);
            if (t < best) { best = t; nrm = n; kind = 4; }
            // Middle: stepping forward as the angle opens.
            t = boxHit(ro, rd, float3(lo, 6.15, -12.35), float3(hi, 8.75, -11.4), n);
            if (t < best) { best = t; nrm = n; kind = 4; }
            // Lower: furthest forward and steepest, covering the near field.
            t = boxHit(ro, rd, float3(lo + 0.015, 3.9, -12.1),
                       float3(hi - 0.015, 6.15, -11.2), n);
            if (t < best) { best = t; nrm = n; kind = 4; }

            return best;
        }

        /// The moving heads themselves: a base clamped to the truss, and a
        /// barrel that actually points where its beam goes.
        ///
        /// Gated on how near the ray passes the fixture, which rejects
        /// seventeen of the eighteen for almost every pixel — without that
        /// early-out this is eighteen capsule solves per pixel for a handful of
        /// pixels' worth of picture.
        static inline float fixtureHit(float3 ro, float3 rd, constant Data &d,
                                       thread float3 &nrm, thread int &kind)
        {
            float best = 1.0e9;
            float3 n;
            for (int i = 0; i < MOVERS; ++i) {
                float3 a = d.beam[i * 3 + 0].xyz;
                float3 dir = d.beam[i * 3 + 1].xyz;
                float3 toA = a - ro;
                float along = dot(toA, rd);
                if (along < 0.0) { continue; }
                float3 perp = toA - rd * along;
                // Squared, so eighteen square roots a pixel become none.
                if (dot(perp, perp) > 0.5625) { continue; }

                // Barrel, pointing down the beam. The lens face is the far cap,
                // which is where the light leaves.
                float t = capsuleHit(ro, rd, a + dir * 0.10, a + dir * 0.52,
                                     0.115, n);
                if (t < best) { best = t; nrm = n; kind = 7; }
                // Yoke and base block, on the truss behind it.
                t = capsuleHit(ro, rd, a - dir * 0.30, a - dir * 0.02, 0.135, n);
                if (t < best) { best = t; nrm = n; kind = 8; }
            }
            return best;
        }

        /// Everything solid on the stage, as one nearest-hit query.
        ///
        /// Boxes rather than an SDF march: these are all axis-aligned slabs, an
        /// analytic slab test is exact and costs about ten operations, and a
        /// sphere-traced version of the same shapes would cost thirty steps to
        /// arrive at a worse silhouette.
        static inline float stageHit(float3 ro, float3 rd,
                                     thread float3 &nrm, thread int &kind)
        {
            float best = 1.0e9;
            float3 n;
            kind = 0;

            // Deck.
            float t = boxHit(ro, rd, float3(-11.0, 0.0, -18.5), float3(11.0, 1.8, -10.0), n);
            if (t < best) { best = t; nrm = n; kind = 1; }

            // LED wall (a shallow box, so it has edges when seen off-axis).
            t = boxHit(ro, rd, float3(-9.0, 1.8, -17.4), float3(9.0, 11.2, -17.0), n);
            if (t < best) { best = t; nrm = n; kind = 2; }

            // Towers.
            t = boxHit(ro, rd, float3(-10.2, 0.0, -12.0), float3(-9.0, 13.4, -10.8), n);
            if (t < best) { best = t; nrm = n; kind = 3; }
            t = boxHit(ro, rd, float3(9.0, 0.0, -12.0), float3(10.2, 13.4, -10.8), n);
            if (t < best) { best = t; nrm = n; kind = 3; }

            // Roof truss.
            t = boxHit(ro, rd, float3(-10.2, 12.6, -17.2), float3(10.2, 13.4, -10.8), n);
            if (t < best) { best = t; nrm = n; kind = 3; }

            // Line arrays, flown either side of the proscenium.
            int k2 = 0;
            t = lineArrayHit(ro, rd, -1.0, n, k2);
            if (t < best) { best = t; nrm = n; kind = k2; }
            t = lineArrayHit(ro, rd, 1.0, n, k2);
            if (t < best) { best = t; nrm = n; kind = k2; }

            return best;
        }

        // ------------------------------------------------------------------
        // Crowd
        // ------------------------------------------------------------------

        /// The silhouette height of the person standing at `x` in row `row`.
        ///
        /// Shoulders are continuous — a packed crowd has no gaps at chest
        /// height — with a head bump riding on top and, when the room's hands
        /// are up, a thin arm spiking above that. Each person's height, phase
        /// and whether they are a hands-up type all come from one hash, so the
        /// crowd is stable frame to frame instead of boiling.
        /// Smooth union — blends two shapes instead of creasing them together.
        /// Used for the hips, where a hard `min` leaves a visible ledge.
        static inline float smin(float a, float b, float k)
        {
            float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
            return mix(b, a, h) - k * h * (1.0 - h);
        }

        /// Distance from a point to a fat line segment. The one primitive a
        /// body needs: limbs, torso and neck are all capsules.
        static inline float sdSeg(float2 p, float2 a, float2 b, float r)
        {
            float2 pa = p - a, ba = b - a;
            float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
            return length(pa - ba * h) - r;
        }

        /// Signed distance, in metres, to the body standing at `q` in this row.
        /// Negative inside.
        ///
        /// This replaced a height function, and the change is the whole reason
        /// the crowd stopped looking like nubs on a skyline. A `top(x)` can
        /// only ever describe a filled outline: there is no way to put a neck
        /// narrower than a head above shoulders, no way to leave daylight
        /// between a raised arm and the torso beside it, and no way to end an
        /// arm in anything but a cap, because everything under the curve is
        /// solid by construction. A distance field has no such constraint —
        /// torso, shoulder yoke, neck, head, upper arm, forearm and fist are
        /// seven capsules, and the gaps between them are real.
        ///
        /// It also gives the rim light something honest to work from: distance
        /// to the silhouette *edge*, anywhere on the body, rather than distance
        /// below its highest point.
        static inline float crowdDist(float2 q, float row, float bob, float hands)
        {
            float pitch = 0.62;
            // Rows are offset laterally by their own hash, or every row shares
            // one grid and the crowd recedes in tidy columns.
            float xr = q.x + hash11(row * 12.9898) * pitch;
            float n = floor(xr / pitch);
            float u = (fract(xr / pitch) - 0.5) * pitch;   // metres from centre

            float h1 = hash21(float2(n, row));
            float h2 = hash21(float2(n + 71.3, row - 13.7));

            float sh = 1.30 + h1 * 0.24
                     + sin(bob + h2 * 6.2831) * 0.045 * (0.5 + hands);
            bool armsUp = h2 < hands * 0.55;

            // Vertical bound before any body work. Most pixels in the frame are
            // above the crowd entirely, and this is what keeps fourteen rows of
            // seven-capsule bodies affordable.
            float ceiling = sh + (armsUp ? 0.95 : 0.30);
            if (q.y > ceiling) { return q.y - ceiling; }

            float2 lp = float2(u, q.y);

            // Torso, and below it the packed mass of the crowd.
            //
            // The lower capsule is wider than half the pitch, so neighbours
            // overlap and there is no floor visible between them. A festival
            // crowd is shoulder to shoulder and you cannot see the ground
            // through it; modelling everybody as an isolated column left hard
            // vertical slots of daylight down to the floor across the whole
            // front row. Joined with a smooth union so the hips taper into the
            // waist instead of stepping.
            float torso = sdSeg(lp, float2(0.0, 0.62), float2(0.0, sh - 0.10), 0.163);
            float packed = sdSeg(lp, float2(0.0, -0.5), float2(0.0, 0.72), 0.335);
            float d = smin(torso, packed, 0.16);
            // Shoulder yoke — what gives the silhouette its square top.
            d = min(d, sdSeg(lp, float2(-0.150, sh - 0.045),
                                 float2( 0.150, sh - 0.045), 0.072));
            // Neck, deliberately narrower than both the head and the shoulders.
            d = min(d, sdSeg(lp, float2(0.0, sh - 0.01),
                                 float2(0.0, sh + 0.055), 0.040));
            // Head.
            d = min(d, length(lp - float2(0.0, sh + 0.150)) - (0.098 + h1 * 0.015));

            if (armsUp) {
                float h3 = hash21(float2(n - 31.7, row + 5.1));
                float w = bob * 1.5 + h1 * 9.0;

                // Shoulder -> elbow -> fist. The elbow is what stops an arm
                // reading as a post: a real raised arm has a bend in it, and
                // the forearm and the upper arm do not point the same way.
                float2 s0 = float2(-0.145, sh - 0.045);
                float2 e0 = s0 + float2(-0.090 + 0.030 * sin(w), 0.215);
                float2 f0 = e0 + float2( 0.040 + 0.030 * sin(w * 1.3),
                                         0.275 + h1 * 0.07);
                d = min(d, sdSeg(lp, s0, e0, 0.045));
                d = min(d, sdSeg(lp, e0, f0, 0.038));
                // A fist is barely wider than the wrist. At nearly double the
                // forearm the hands read as lollipops on sticks.
                d = min(d, length(lp - f0) - 0.043);

                // Plenty of people put up one arm, not two.
                if (h3 > 0.35) {
                    float2 s1 = float2(0.145, sh - 0.045);
                    float2 e1 = s1 + float2(0.085 + 0.030 * sin(w + 2.1), 0.200);
                    float2 f1 = e1 + float2(-0.035 + 0.030 * sin(w * 1.1 + 1.0),
                                             0.255 + h3 * 0.08);
                    d = min(d, sdSeg(lp, s1, e1, 0.043));
                    d = min(d, sdSeg(lp, e1, f1, 0.036));
                    d = min(d, length(lp - f1) - 0.041);
                }
            } else {
                // Arms down, hanging against the body.
                d = min(d, sdSeg(lp, float2(-0.150, sh - 0.07),
                                     float2(-0.172, sh - 0.52), 0.046));
                d = min(d, sdSeg(lp, float2( 0.150, sh - 0.07),
                                     float2( 0.172, sh - 0.52), 0.046));
            }
            return d;
        }

        /// Nearest crowd row blocking this ray, walked near to far.
        ///
        /// Rows are planes at constant z, so the crossing is one divide each
        /// and there is nothing to march. Walking them in depth order means the
        /// first block found is the nearest, which is what makes near heads
        /// hide far ones instead of the crowd rendering as a transparent mush.
        ///
        /// `distOut` hands back the field value at the hit so the shading does
        /// not have to evaluate the body a second time for its rim.
        static inline float crowdHit(float3 ro, float3 rd, float tMax,
                                     float bob, float hands,
                                     thread float &rowOut, thread float &distOut)
        {
            if (rd.z > -1.0e-4) { return 1.0e9; }
            rowOut = 0.0;
            distOut = 0.0;
            for (int k = 0; k < ROWS; ++k) {
                // Nearest row three and a half metres out, not eighty
                // centimetres. The camera stands *in* the crowd, but it does
                // not stand with its nose against somebody's back, and at the
                // old spacing the front row filled half the frame.
                float z = 2.95 - float(k) * 0.96;
                float t = (z - ro.z) / rd.z;
                if (t <= 0.05 || t >= tMax) { continue; }
                float3 p = ro + rd * t;
                if (p.y < 0.0) { continue; }
                // Nothing in any row reaches this high. Rows further away are
                // crossed later, so on an upward ray they are higher still and
                // the whole remaining walk can be abandoned rather than tested.
                if (p.y > 2.85) { if (rd.y >= 0.0) { break; } continue; }
                float d = crowdDist(float2(p.x, p.y), float(k), bob, hands);
                if (d < 0.0) {
                    rowOut = float(k);
                    distOut = d;
                    return t;
                }
            }
            return 1.0e9;
        }

        // ------------------------------------------------------------------
        // Light
        // ------------------------------------------------------------------

        /// Analytic in-scattering for one line light along a view ray — the
        /// same closed-form arctangent Beamwork uses, and for the same reason:
        /// a fixed cost per beam with no step count to trade against banding.
        /// The integration limits are clamped to the beam's extent rather than
        /// the result being windowed, which is what keeps finite-length beams
        /// from punching conic holes in the haze.
        static inline float inScatter(float3 ro, float3 rd, float tMax,
                                      float3 apex, float3 dir,
                                      float len, float width,
                                      thread float &hitDist)
        {
            float3 w0 = ro - apex;
            float db = dot(rd, dir);
            float w0b = dot(w0, dir);
            float w0d = dot(w0, rd);

            float a = max(1.0 - db * db, 2.0e-4);
            float b = 2.0 * (w0d - w0b * db);
            float c = dot(w0, w0) - w0b * w0b;

            // Integration limits FIRST. A beam whose extent does not overlap
            // the visible stretch of ray contributes nothing, and finding that
            // out costs two divides — so it is done before the square root
            // rather than after it, which is where it used to sit.
            float tLo = 0.0;
            float tHi = tMax;
            if (abs(db) > 1.0e-4) {
                float t0 = (0.0 - w0b) / db;
                float t1 = (len - w0b) / db;
                tLo = max(tLo, min(t0, t1));
                tHi = min(tHi, max(t0, t1));
            } else if (w0b < 0.0 || w0b > len) {
                hitDist = 0.0;
                return 0.0;
            }
            if (tHi <= tLo) { hitDist = 0.0; return 0.0; }

            float r2 = width * width;
            float disc = max(4.0 * a * (c + r2) - b * b, 1.0e-7);
            float sq = sqrt(disc);

            // One arctangent, not two.
            //
            // atan(u) - atan(v) == atan((u-v) / (1+uv)), exactly, and the
            // branch covers the case the identity does not reach: when the
            // closest approach falls inside the segment the difference exceeds
            // pi/2 and lands outside atan's range, so pi is added back. This is
            // algebra, not an approximation — the result is bit-comparable and
            // it removes one transcendental from the innermost loop of the
            // scene, evaluated thirty-two times a pixel.
            float invSq = 1.0 / sq;
            float uHi = (2.0 * a * tHi + b) * invSq;
            float uLo = (2.0 * a * tLo + b) * invSq;
            float uv = uHi * uLo;
            float at = atan((uHi - uLo) / (1.0 + uv));
            float integral = 2.0 * ((uv > -1.0) ? at : at + M_PI_F) * invSq;

            float sMid = w0b + 0.5 * (tLo + tHi) * db;
            hitDist = sMid;
            return max(integral, 0.0) * exp(-max(sMid, 0.0) * 0.030) * width;
        }

        /// How much light beam `i` puts on a point — used to light the deck and
        /// the backs of the crowd, so the rig and the surfaces agree.
        static inline float spotOn(float3 apex, float3 dir, float3 p, float width)
        {
            float3 v = p - apex;
            float s = dot(v, dir);
            if (s < 0.0) { return 0.0; }
            float3 perp = v - dir * s;
            float off2 = dot(perp, perp);
            float cone = width * 0.9 + s * 0.055;
            float c2 = max(cone * cone, 1e-5);
            // exp(-9) is 1.2e-4; past that the exponential is not worth its
            // own cost. Squared throughout, so no square root either.
            if (off2 > c2 * 9.0) { return 0.0; }
            return exp(-off2 / c2) / (1.0 + s * 0.09);
        }

        /// A scanner's footprint on a surface.
        ///
        /// Separate from `spotOn` because the divergence is the whole
        /// difference between the two instruments. A moving head throws a cone
        /// that is metres across by the time it reaches the crowd; a diode
        /// barely diverges at all, so its spot is still a hand's width at
        /// twenty metres. Reusing the head's spread here flooded the whole
        /// crowd with colour and washed the silhouette out — the tightness is
        /// exactly what makes it read as a laser landing on somebody.
        static inline float laserSpot(float3 apex, float3 dir, float3 p, float width)
        {
            float3 v = p - apex;
            float s = dot(v, dir);
            if (s < 0.0) { return 0.0; }
            float3 perp = v - dir * s;
            float off2 = dot(perp, perp);
            float cone = width * 2.0 + s * 0.004;
            float c2 = max(cone * cone, 1.0e-6);
            if (off2 > c2 * 9.0) { return 0.0; }
            return exp(-off2 / c2) / (1.0 + s * 0.05);
        }

        // ------------------------------------------------------------------
        // LED wall
        // ------------------------------------------------------------------

        /// Content for the screen, in wall UV space (0…1 both axes).
        ///
        /// Four looks, crossfaded by `mode`. The pixel grid is applied after,
        /// not before: a real LED wall is a coarse array of emitters with dark
        /// gaps, and quantising the *content* to that grid is what stops it
        /// looking like a video texture pasted onto a rectangle.
        static inline float3 wallContent(float2 uv, float mode, float t,
                                         constant Data &d)
        {
            float bass = d.audio.y, treble = d.audio.w;
            float level = d.extra2.x;
            float3 col = float3(0.0);

            // 0 — spectrum bars, the festival default.
            {
                float w = max(1.0 - abs(mode - 0.0), 0.0);
                if (w > 0.001) {
                    float v = specAt(d, uv.x);
                    // A dead column has to be genuinely dead. Without this gate
                    // the cap highlight still draws its line at v = 0, which
                    // left a lit strip along the bottom of the screen in a
                    // silent room.
                    float alive = smoothstep(0.004, 0.030, v);
                    float bar = smoothstep(v + 0.01, v - 0.01, uv.y) * alive;
                    float cap = smoothstep(0.028, 0.0, abs(uv.y - v)) * alive;
                    float3 c = mix(float3(0.20, 0.55, 1.0),
                                   float3(1.0, 0.30, 0.62), uv.x);
                    col += w * (bar * c + cap * 1.4);
                }
            }
            // 1 — concentric pulse rings on the beat.
            {
                float w = max(1.0 - abs(mode - 1.0), 0.0);
                if (w > 0.001) {
                    float2 q = (uv - 0.5) * float2(1.9, 1.0);
                    float r = length(q);
                    float ring = sin(r * 26.0 - t * 5.0 - d.timing.w * 6.2831);
                    float m = smoothstep(0.55, 1.0, ring) * exp(-r * 1.4);
                    col += w * m * mix(float3(0.4, 0.9, 1.0),
                                       float3(1.0, 0.5, 0.15), bass);
                }
            }
            // 2 — a mirrored spectrum lane about the centre line.
            //
            // Mirrored rather than offset from the bottom: at v = 0 the two
            // halves collapse onto one flat centre line, which is what a lane
            // like this should show for silence. The old version put the line
            // a tenth of the way up the screen and left it there.
            {
                float w = max(1.0 - abs(mode - 2.0), 0.0);
                if (w > 0.001) {
                    float v = specAt(d, fract(uv.x + t * 0.05));
                    float lo = smoothstep(0.030, 0.0, abs(uv.y - (0.5 - v * 0.42)));
                    float hi = smoothstep(0.030, 0.0, abs(uv.y - (0.5 + v * 0.42)));
                    // Brightness rides the signal, not just the position. With
                    // a flat brightness the two halves collapse onto each other
                    // wherever v is zero and draw a hard white bar across the
                    // dead part of the lane, which is worse than drawing
                    // nothing there. A dim rail at rest, hot only on signal.
                    float alive = smoothstep(0.012, 0.070, v);
                    col += w * max(lo, hi) * float3(0.65, 1.0, 0.85)
                         * (0.06 + (0.34 + treble * 0.8) * alive);
                }
            }
            // 3 — full-field colour wash for the drop.
            {
                float w = max(1.0 - abs(mode - 3.0), 0.0);
                if (w > 0.001) {
                    float g = 0.5 + 0.5 * sin(uv.x * 5.0 + t * 1.6)
                                  * sin(uv.y * 3.0 - t * 1.1);
                    col += w * mix(float3(0.5, 0.1, 0.9),
                                   float3(1.0, 0.75, 0.2), g) * (0.06 + bass * 1.1);
                }
            }
            // Master gate. Each mode above is now zero-valued on no signal, but
            // this is what guarantees it: one multiply, and the screen is off
            // when the room is quiet.
            return col * level;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y)
                        / u.resolution;
            float2 ndc = (uv - 0.5) * 2.0;

            float focal = 1.0 / tan(0.4712);
            float3 rd = normalize(d.camRight.xyz * (ndc.x * aspect)
                                + d.camUp.xyz * ndc.y
                                + d.camFwd.xyz * focal);
            float3 ro = d.camPos.xyz;

            float presence = d.audio.x;
            float bass = d.audio.y;
            float treble = d.audio.w;
            float clock = d.timing.x;
            float haze = d.timing.z;
            float dropness = d.show.y;
            float strobe = d.show.z;
            float hands = d.show.w;
            float bob = d.extra.x;

            // --- solve visibility first -------------------------------------
            float3 nrm = float3(0.0, 1.0, 0.0);
            int kind = 0;
            float tSolid = stageHit(ro, rd, nrm, kind);
            {
                float3 fn; int fk = 0;
                float tf = fixtureHit(ro, rd, d, fn, fk);
                if (tf < tSolid) { tSolid = tf; nrm = fn; kind = fk; }
            }

            float tGround = (rd.y < -1.0e-4) ? (-ro.y / rd.y) : 1.0e9;
            if (tGround < tSolid) { tSolid = tGround; nrm = float3(0, 1, 0); kind = 5; }

            float row = 0.0, crowdD = 0.0;
            float tCrowd = crowdHit(ro, rd, tSolid, bob, hands, row, crowdD);
            float tHit = min(tSolid, tCrowd);
            bool hitCrowd = tCrowd < tSolid;
            float tAir = min(tHit, 90.0);

            float3 col = float3(0.0);

            // --- volumetric rig ---------------------------------------------
            // Integrated only as far as the nearest solid, so the towers, the
            // wall and the crowd all cut the haze instead of glowing through it.
            for (int i = 0; i < BEAMS; ++i) {
                float4 p0 = d.beam[i * 3 + 0];
                float4 p1 = d.beam[i * 3 + 1];
                float4 p2 = d.beam[i * 3 + 2];
                if (p0.w < 0.004) { continue; }

                float sMid;
                float s = inScatter(ro, rd, tAir, p0.xyz, p1.xyz, p1.w, p2.w, sMid);
                // The haze banks cost two sines per beam, which at thirty-two
                // beams is sixty-four sines a pixel spent modulating brightness
                // by under a third. Most beams contribute nothing to any given
                // pixel, so the modulation is only worth computing once the
                // beam is actually visible here.
                if (s > 1.0e-4) {
                    float x = max(sMid, 0.0) * 0.55 + float(i) * 1.71 + clock * 0.35;
                    float bank = 0.72 + 0.28 * (sin(x) * 0.62
                                              + sin(x * 2.17 + 1.1) * 0.38);
                    col += p2.xyz * s * p0.w * bank;
                }

                // The lens flare at the front of the barrel. The fixture is
                // real geometry now, so this is the light leaving its face
                // rather than a stand-in for the fixture itself — it is
                // therefore placed at the lens, not at the yoke.
                if (i < MOVERS) {
                    float3 lens = p0.xyz + p1.xyz * 0.52;
                    float3 toLens = lens - ro;
                    float along = dot(toLens, rd);
                    if (along > 0.0 && along < tHit + 0.6) {
                        float off = length(toLens - rd * along);
                        col += p2.xyz * p0.w * 0.75
                             * exp(-off * off * 150.0) / (1.0 + along * 0.14);
                    }
                }
            }
            col *= haze;

            // --- surfaces ----------------------------------------------------
            if (hitCrowd) {
                // A silhouette, lit only from behind. This is the whole look:
                // black heads against the rig. A rim appears where the head's
                // edge is thin against the light, plus whatever the movers are
                // actually putting on the back of that person.
                float3 p = ro + rd * tCrowd;
                float3 lit = float3(0.0);
                for (int i = 0; i < MOVERS; ++i) {
                    float4 p0 = d.beam[i * 3 + 0];
                    if (p0.w < 0.02) { continue; }
                    float4 p1 = d.beam[i * 3 + 1];
                    float4 p2 = d.beam[i * 3 + 2];
                    lit += p2.xyz * p0.w * spotOn(p0.xyz, p1.xyz, p, p2.w) * 0.55;
                }
                // Scanner reflections. This loop is separate from the movers
                // above because a laser landing on somebody is not a wash: it
                // is a small hard point of saturated colour, far brighter per
                // unit area than a gel'd head, and it is the thing that makes
                // the fans read as raking the crowd rather than passing over
                // it. Skipped entirely between bursts by the intensity test.
                for (int i = LASER0; i < BEAMS; ++i) {
                    float4 q0 = d.beam[i * 3 + 0];
                    if (q0.w < 0.02) { continue; }
                    float4 q1 = d.beam[i * 3 + 1];
                    float4 q2 = d.beam[i * 3 + 2];
                    lit += q2.xyz * q0.w
                         * laserSpot(q0.xyz, q1.xyz, p, q2.w) * 7.0;
                }
                // Edge rim: how close this pixel is to that person's outline.
                // Distance to the silhouette edge, handed back by the hit test
                // rather than recomputed. It rims the whole outline — heads,
                // shoulders, raised forearms — instead of only the top.
                // Tight. A limb is only about four centimetres thick, so a
                // wide rim band lights the whole arm rather than its edge and
                // the crowd turns into grey sausages.
                float rim = smoothstep(-0.022, 0.0, crowdD);

                // Everyone is backlit, so how lit a person is depends on how
                // close they are to the stage. Row 0 is at the camera and is
                // very nearly pure black; the barrier rows catch the wall. That
                // gradient is what gives the sea of heads its depth, and
                // lighting the whole crowd evenly is what made the first
                // version read as grey mush.
                float depth = row / float(ROWS - 1);
                float backlit = 0.08 + depth * depth * 1.6;

                col += lit * 0.26 * backlit
                     + rim * (0.26 + dropness * 0.42) * backlit
                       * float3(0.55, 0.72, 1.0)
                     + float3(0.008, 0.011, 0.022) * (0.4 + presence) * backlit;

                // Blinders: on a drop the front truss turns around on the
                // crowd. The barrier takes it hardest, being nearest.
                col += float3(1.0, 0.92, 0.78) * strobe * 0.40
                     * (0.12 + depth * depth);
            } else if (tSolid < 1.0e8) {
                float3 p = ro + rd * tSolid;
                float3 surf = float3(0.0);

                if (kind == 2 && nrm.z > 0.5) {
                    // The screen.
                    float2 wuv = float2((p.x + 9.0) / 18.0, (p.y - 1.8) / 9.4);
                    float3 content = wallContent(wuv, d.extra.y, clock, d);
                    // Emitter grid: 128 x 68 pixels with dark gaps, which is a
                    // realistic pitch for a wall this size and is what sells it
                    // as an array of LEDs rather than a projected image.
                    float2 cell = fract(wuv * float2(128.0, 68.0));
                    float grid = smoothstep(0.5, 0.34, length(cell - 0.5));
                    surf = content * grid * (1.6 + dropness * 1.2);
                } else {
                    // Structure and deck: dark, and visible almost entirely
                    // because the rig is putting light on it.
                    float3 lit = float3(0.0);
                    for (int i = 0; i < MOVERS; ++i) {
                        float4 p0 = d.beam[i * 3 + 0];
                        if (p0.w < 0.02) { continue; }
                        float4 p1 = d.beam[i * 3 + 1];
                        float4 p2 = d.beam[i * 3 + 2];
                        float lam = max(dot(nrm, -p1.xyz), 0.0);
                        lit += p2.xyz * p0.w * spotOn(p0.xyz, p1.xyz, p, p2.w)
                             * (0.25 + lam);
                    }
                    // Trussing, towers and speaker boxes are black powder-coated
                    // steel, and they must stay that way: the first pass lit
                    // them like plaster, and the roof truss's underside became
                    // a milky trapezoid across the top of the frame that
                    // out-shouted the wall. A rig reads as structure because it
                    // is a dark shape with light catching its edges, not
                    // because it is visible.
                    // Cabinets are grey-black composite and catch a little more
                    // than the truss; the rigging frame is bare steel; fixture
                    // bodies are gloss black and read almost entirely off their
                    // edge highlight.
                    float albedo = (kind == 5) ? 0.22
                                 : (kind == 4) ? 0.048
                                 : (kind == 6) ? 0.10
                                 : (kind == 7 || kind == 8) ? 0.060
                                 : 0.040;
                    surf = lit * albedo;

                    // Cabinet faces: a grille band across each box, which is
                    // most of what makes a line array legible as a stack of
                    // boxes rather than one tall slab.
                    if (kind == 4 && abs(nrm.z) > 0.5) {
                        // The face of a line array box, which is a specific and
                        // very familiar object: a horn throat down the middle
                        // with driver grilles either side, rigging ears at the
                        // edges, and a thin seam where it meets the next box.
                        float cx = (p.x > 0.0) ? 11.275 : -11.275;
                        float ax = clamp(abs(p.x - cx) / 0.575, 0.0, 1.0);

                        // Seam spacing compresses downward: the lower boxes are
                        // angled away from the camera, so equal cabinets
                        // foreshorten into thinner slices. That gradient is
                        // what makes the column read as curving rather than as
                        // one tall slab with stripes on it.
                        float f = clamp((11.9 - p.y) / 8.0, 0.0, 1.0);
                        float cab = pow(f, 0.76) * 13.0;
                        float inCab = fract(cab);
                        float seam = smoothstep(0.055, 0.0, min(inCab, 1.0 - inCab));

                        // Waveguide throat: smooth, and the one part of the
                        // face with any sheen to it.
                        float horn = smoothstep(0.32, 0.22, ax);
                        // Driver grilles outboard of it, perforated.
                        float mesh = 0.5 + 0.5 * sin(p.y * 210.0);
                        float grille = smoothstep(0.30, 0.40, ax)
                                     * smoothstep(0.94, 0.84, ax);

                        surf *= 0.34 + 0.55 * horn + 0.40 * grille * (0.75 + 0.25 * mesh);
                        surf *= 1.0 - 0.72 * seam;
                        // Rigging ears at the extreme edges catch the light.
                        surf += float3(0.24, 0.27, 0.34) * smoothstep(0.93, 1.0, ax)
                              * (1.0 - seam) * (0.10 + presence * 0.30);
                        // A dull specular down the throat, so it is plastic and
                        // not felt.
                        surf += float3(0.16, 0.18, 0.23) * horn
                              * pow(1.0 - abs(dot(nrm, rd)), 3.0) * 0.8;
                    }

                    // The wall spills onto what is in front of it — enough to
                    // separate the structure from the sky, not enough to fill it.
                    float toWall = exp(-max(p.z + 17.0, 0.0) * 0.055);
                    surf += float3(0.10, 0.14, 0.26) * toWall
                          * (0.25 + presence * 0.8) * albedo * 0.9;

                    // Grazing edge catch: the one place a black truss is bright.
                    float edge = pow(1.0 - abs(dot(nrm, rd)), 5.0);
                    surf += float3(0.30, 0.40, 0.62) * edge * (0.10 + presence * 0.35);

                    if (kind == 5) {
                        // Ground: a faint wet sheen so the pit is not a void.
                        float g = exp(-length(p.xz - float2(0.0, -8.0)) * 0.055);
                        surf += float3(0.05, 0.07, 0.13) * g * (0.3 + bass * 0.8);
                    }
                }
                col += surf;
            }

            // Airborne haze, and the sky glow above the rig.
            col += float3(0.020, 0.030, 0.062) * haze * (0.45 + treble * 0.7);
            if (tHit > 1.0e8) {
                col += float3(0.020, 0.026, 0.052) * max(rd.y, 0.0) * (0.4 + presence);
            }

            // Tone map: without it every beam crossing and the wall itself clip
            // to a white slab, which loses the colour exactly where the show is
            // brightest.
            col = col / (1.0 + col * 0.52);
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
