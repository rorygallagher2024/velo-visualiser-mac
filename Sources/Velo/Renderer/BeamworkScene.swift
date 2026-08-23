import Foundation
import Metal

/// "Beamwork" — a laser rig in a hazy room, integrated rather than drawn.
///
/// Sixteen fixtures on a truss, throwing beams that hang in the air, sweep the
/// floor and reflect off it. The whole thing is one fullscreen fragment shader:
/// there is no geometry, and the beams are not quads with a glow texture. They
/// are line lights, and what reaches the camera is the light scattered out of
/// them by the haze along the view ray.
///
/// **Why that is worth the trouble.** A laser is invisible until something is in
/// the air to scatter it, and how bright it looks depends on how much air the
/// view ray shares with the beam. Look along a beam and you see the length of it
/// at once and it blazes; look across the same beam and you see a thin line.
/// Billboards cannot do that — they are the same brightness from every angle,
/// which is why a faked beam always reads as a decal hanging in space. Here the
/// brightness falls out of the geometry, so the rig reads as light in a room.
///
/// **The integral is closed-form, not marched.** For a view ray and a beam line,
/// the squared distance between them is a quadratic in the ray parameter, so the
/// in-scattering integral is the integral of 1/(quadratic) — an arctangent. Each
/// beam therefore costs a fixed handful of arithmetic per pixel with no loop and
/// no step count to trade against banding, which is what makes sixteen of them
/// affordable at 4K.
///
/// **The floor is a real reflection.** Where the view ray meets the floor plane
/// it is mirrored and the same integral runs again down the reflected ray, so
/// what appears in the floor is the actual rig seen from the actual reflected
/// direction. Beams that sweep toward the camera sweep the other way in the
/// reflection, as they should.
final class BeamworkScene: VeloScene {

    let name = "Beamwork"

    private static let beams = 16
    /// Three float4s per beam: apex+intensity, direction+length, colour+width.
    private static let floatsPerBeam = 12
    private static let patterns = 4

    private struct Beam {
        var ax: Float = 0, ay: Float = 0, az: Float = 0
        var dx: Float = 0, dy: Float = -1, dz: Float = 0
        var r: Float = 0, g: Float = 1, b: Float = 0
        var intensity: Float = 0
        var length: Float = 14
        var width: Float = 0.05
    }

    private var beam = [Beam](repeating: Beam(), count: beams)
    /// Where each fixture is bolted, and which way it hangs.
    private var apex = [(x: Float, y: Float, z: Float)](
        repeating: (0, 0, 0), count: beams)

    /// Smoothed weights over the choreography, one per pattern.
    ///
    /// The rig does not cut between looks, it morphs: every fixture's aim is a
    /// weighted blend of what each pattern would ask for, and the weights ease.
    /// Cutting is what a cheap light show does, and it reads as a slideshow.
    private var weight = [Float](repeating: 0, count: patterns)
    private var wantPattern = 0

    private var gate = BandGate()
    private var clock: Float = 0
    private var sweep: Float = 0
    private var pulse: Float = 0
    private var haze: Float = 0.5

    private var beatPhase: Float = 0
    private var beatPeriod: Float = 0.5
    private var bar = 0
    private var lastBeat = 0
    private var lastBeatAt: Float = 0

    private var camAngle: Float = 0.4
    private var camPos = (x: Float(0), y: Float(0), z: Float(0))
    private var camRight = (x: Float(1), y: Float(0), z: Float(0))
    private var camUp = (x: Float(0), y: Float(1), z: Float(0))
    private var camFwd = (x: Float(0), y: Float(0), z: Float(1))

    private var rng = Rng(seed: 0xBEA_9700)

    init() {
        weight[0] = 1
        // A back truss and two side ladders, which is roughly how a small rig
        // actually gets hung.
        for i in 0..<Self.beams {
            if i < 8 {
                let t = Float(i) / 7 * 2 - 1
                apex[i] = (t * 5.4, 4.7, -6.2)
            } else if i < 12 {
                let t = Float(i - 8) / 3 * 2 - 1
                apex[i] = (-6.4, 4.2, t * 3.4)
            } else {
                let t = Float(i - 12) / 3 * 2 - 1
                apex[i] = (6.4, 4.2, t * 3.4)
            }
            beam[i].ax = apex[i].x
            beam[i].ay = apex[i].y
            beam[i].az = apex[i].z
        }
    }

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt
        advanceBeat(dt: dt)

        // Sweep advances on its own clock rather than on `time`, so tempo can
        // drive the speed without the phase jumping when it changes.
        sweep += dt * (0.35 + gate.level[2] * 1.5 + gate.presence * 0.5)
        haze += (0.34 + gate.presence * 0.5 - haze) * min(dt * 1.5, 1)

        for p in 0..<Self.patterns {
            let target: Float = p == wantPattern ? 1 : 0
            weight[p] += (target - weight[p]) * min(dt * 3.4, 1)
        }

        aimFixtures()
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
        pulse = max(0, pulse - dt * 3.6)
        beatPhase += dt / max(beatPeriod, 0.15)
        if beatPhase >= 1 { beatPhase -= 1; advanceBar() }
    }

    /// The rig changes look on the bar line, not on every beat.
    private func advanceBar() {
        bar = (bar + 1) % 4
        guard bar == 0 else { return }
        // Never repeat the current look: a rig that picks the same pattern twice
        // reads as having missed the change.
        var next = Int(rng.next() * Float(Self.patterns)) % Self.patterns
        if next == wantPattern { next = (next + 1) % Self.patterns }
        wantPattern = next
    }

    private func moveCamera(dt: Float) {
        camAngle += dt * (0.07 + gate.presence * 0.06)
        let radius = 13.5 - gate.presence * 1.8
        let height = 3.7 + sin(clock * 0.13) * 0.9 + gate.level[0] * 0.35
        camPos = (cos(camAngle) * radius, height, sin(camAngle) * radius)

        let target = (x: Float(0), y: Float(0.95), z: Float(0))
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

    /// Where fixture `i` would point under each pattern, blended by weight.
    private func aimFixtures() {
        let low = gate.level[0]
        let mid = gate.level[2]
        let high = gate.level[3]
        let energy = 0.2 + gate.presence * 0.8

        for i in 0..<Self.beams {
            let f = Float(i)
            let lane = f / Float(Self.beams - 1) * 2 - 1
            var dx: Float = 0, dy: Float = 0, dz: Float = 0

            // 0 — fan: a curtain hanging from the truss, swaying as one.
            if weight[0] > 0.001 {
                let a = lane * 0.55 + sin(sweep * 0.7) * 0.35
                let w = weight[0]
                dx += w * sin(a)
                dy += w * -1.0
                dz += w * (0.35 + cos(sweep * 0.5) * 0.25)
            }
            // 1 — crossing: every beam aimed through a moving point on the floor.
            if weight[1] > 0.001 {
                let fx = sin(sweep * 0.9) * 3.4
                let fz = cos(sweep * 0.62) * 3.0
                var vx = fx - apex[i].x, vy = -apex[i].y, vz = fz - apex[i].z
                let l = sqrt(vx * vx + vy * vy + vz * vz) + 1e-5
                vx /= l; vy /= l; vz /= l
                let w = weight[1]
                dx += w * vx; dy += w * vy; dz += w * vz
            }
            // 2 — searchlights: up and out, slow, for the breakdown.
            if weight[2] > 0.001 {
                let a = sweep * 0.45 + f * 0.39
                let w = weight[2]
                dx += w * cos(a) * 0.75
                dy += w * (0.55 + sin(sweep * 0.3 + f) * 0.2)
                dz += w * sin(a) * 0.75
            }
            // 3 — scan: a wave running along the truss, sweeping the floor.
            if weight[3] > 0.001 {
                let phase = sweep * 1.6 - f * 0.42
                let w = weight[3]
                dx += w * sin(phase) * 0.9
                dy += w * -1.0
                dz += w * (0.2 + cos(phase * 0.5) * 0.5)
            }

            // Treble puts a fine tremor through the aim, which is what makes a
            // rig look driven rather than programmed.
            let jitter = high * 0.05
            dx += sin(clock * 21 + f * 3.1) * jitter
            dz += cos(clock * 19 + f * 2.3) * jitter

            let l = sqrt(dx * dx + dy * dy + dz * dz) + 1e-5
            beam[i].dx = dx / l
            beam[i].dy = dy / l
            beam[i].dz = dz / l

            // Fixtures chase rather than firing together: a phase offset along
            // the truss is the difference between a rig and a floodlight.
            let chase = 0.55 + 0.45 * sin(beatPhase * 2 * .pi - f * 0.55)
            let strobe = pulse * (0.5 + 0.5 * sin(f * 2.7))
            beam[i].intensity = energy * (0.35 + low * 0.75) * chase
                + strobe * 0.8 * energy

            let hue = f / Float(Self.beams) + clock * 0.035 + Float(wantPattern) * 0.17
            let c = Self.laserColour(hue, warm: low, cold: mid + high)
            beam[i].r = c.0; beam[i].g = c.1; beam[i].b = c.2
            beam[i].length = 70
            beam[i].width = 0.030 + low * 0.028
        }
    }

    /// Laser colours, not a rainbow.
    ///
    /// Real diode lines cluster around a few wavelengths, and a smooth hue
    /// sweep through every colour is the giveaway that something is a shader
    /// rather than a rig. These are the ones a rig actually has.
    private static func laserColour(_ t: Float, warm: Float, cold: Float)
        -> (Float, Float, Float)
    {
        let palette: [(Float, Float, Float)] = [
            (0.15, 1.00, 0.30),   // 532 nm green, the brightest line there is
            (0.20, 0.75, 1.00),   // 445 nm blue
            (1.00, 0.18, 0.45),   // 638 nm red
            (0.85, 0.30, 1.00),   // violet
            (0.20, 1.00, 0.85),   // cyan
        ]
        let n = palette.count
        let f = (t - floor(t)) * Float(n)
        let i = Int(f) % n
        let j = (i + 1) % n
        // Quantised toward one line rather than blended evenly, so a beam is
        // mostly a colour rather than mostly between two.
        let k = f - floor(f)
        let mixK = k * k * (3 - 2 * k)
        var r = palette[i].0 + (palette[j].0 - palette[i].0) * mixK
        var g = palette[i].1 + (palette[j].1 - palette[i].1) * mixK
        var b = palette[i].2 + (palette[j].2 - palette[i].2) * mixK
        // Weight toward the warm lines on bass and the cold ones on top end.
        r = min(1, r * (1 + warm * 0.35))
        b = min(1, b * (1 + cold * 0.25))
        g = min(1, g)
        return (r, g, b)
    }

    // MARK: - Upload

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let f = pointer.bindMemory(
            to: Float.self, capacity: 32 + Self.beams * Self.floatsPerBeam)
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

        var o = 24
        for i in 0..<Self.beams {
            let b = beam[i]
            f[o] = b.ax; f[o + 1] = b.ay; f[o + 2] = b.az; f[o + 3] = b.intensity
            f[o + 4] = b.dx; f[o + 5] = b.dy; f[o + 6] = b.dz; f[o + 7] = b.length
            f[o + 8] = b.r; f[o + 9] = b.g; f[o + 10] = b.b; f[o + 11] = b.width
            o += 12
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)

        constant int BEAMS = \(Self.beams);

        struct Data {
            float4 camPos;
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float4 audio;      // presence, bass, mid, treble
            float4 timing;     // clock, pulse, haze, beatPhase
            float4 beam[BEAMS * 3];
        };

        /// Analytic in-scattering for one line light along a view ray.
        ///
        /// The squared distance from a point on the view ray to the beam's line
        /// is a quadratic in the ray parameter t:
        ///
        ///     d2(t) = a t^2 + b t + c
        ///
        /// so the light scattered toward the camera, which is the integral of
        /// 1/(d2 + r^2) over the segment of ray in front of the lens, is the
        /// integral of one over a quadratic — an arctangent, evaluated at the
        /// two ends. No marching, no step count, and no banding to trade
        /// against cost. It also gets the angle right for free: a ray running
        /// along a beam stays close to it for a long way and the integral is
        /// large, which is exactly why a laser aimed at you is blinding and the
        /// same laser seen side-on is a thin line.
        static inline float inScatter(float3 ro, float3 rd, float tMax,
                                      float3 apex, float3 dir,
                                      float len, float width,
                                      thread float &hitDist)
        {
            float3 w0 = ro - apex;
            float db = dot(rd, dir);
            float w0b = dot(w0, dir);
            float w0d = dot(w0, rd);

            // a goes to zero when the view ray is parallel to the beam. The
            // integral is genuinely unbounded there — an infinitely long look
            // straight down a beam — so it is clamped rather than special-cased.
            float a = max(1.0 - db * db, 2.0e-4);
            float b = 2.0 * (w0d - w0b * db);
            float c = dot(w0, w0) - w0b * w0b;

            float r2 = width * width;
            float disc = max(4.0 * a * (c + r2) - b * b, 1.0e-7);
            float sq = sqrt(disc);

            // Integrate only over the stretch of view ray that is actually
            // beside the beam.
            //
            // The beam exists for s in [0, len], and s runs linearly along the
            // view ray as s(t) = w0b + t*db, so that interval maps to an
            // interval in t. Restricting the limits is the correct way to give
            // a line light finite length, and the integral then falls to zero
            // on its own as the interval closes.
            //
            // Windowing the *result* by where the closest approach happened —
            // the obvious shortcut, and what this did first — is wrong in a way
            // that is very visible: the rays whose nearest point falls behind
            // the fixture form a cone, and a cone across the frame is a conic
            // section, so the picture came out with hard dark ellipses punched
            // through the haze around every fixture.
            float tLo = 0.0;
            float tHi = tMax;
            if (abs(db) > 1.0e-4) {
                float t0 = (0.0 - w0b) / db;
                float t1 = (len - w0b) / db;
                tLo = max(tLo, min(t0, t1));
                tHi = min(tHi, max(t0, t1));
            } else if (w0b < 0.0 || w0b > len) {
                // Ray runs across the beam's axis entirely outside its extent.
                hitDist = 0.0;
                return 0.0;
            }
            if (tHi <= tLo) { hitDist = 0.0; return 0.0; }

            float atLo = atan((2.0 * a * tLo + b) / sq);
            float atHi = atan((2.0 * a * tHi + b) / sq);
            float integral = 2.0 * (atHi - atLo) / sq;

            // How far down the beam this scattering happened, for the haze
            // attenuation — a real beam loses itself as it travels.
            float sMid = w0b + 0.5 * (tLo + tHi) * db;
            hitDist = sMid;
            float travel = exp(-max(sMid, 0.0) * 0.052);

            return max(integral, 0.0) * travel * width;
        }

        /// Where a beam meets the floor, and how hard.
        static inline float floorHit(float3 apex, float3 dir, float3 p, float width)
        {
            if (dir.y > -0.02) { return 0.0; }
            float t = -apex.y / dir.y;
            float3 h = apex + dir * t;
            float d = length(p.xz - h.xz);
            // Tight core with a wide wash: a beam landing on a floor makes a
            // hard dot inside a pool of bounced light, and only having one of
            // those reads as a sticker.
            float core = exp(-d * d / max(width * width * 26.0, 1e-5));
            float wash = exp(-d * d * 0.55) * 0.22;
            return core + wash;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y)
                        / u.resolution;
            float2 ndc = (uv - 0.5) * 2.0;

            float focal = 1.0 / tan(0.4712);   // ~54 degrees vertical
            float3 rd = normalize(d.camRight.xyz * (ndc.x * aspect)
                                + d.camUp.xyz * ndc.y
                                + d.camFwd.xyz * focal);
            float3 ro = d.camPos.xyz;

            float presence = d.audio.x;
            float bass = d.audio.y;
            float treble = d.audio.w;
            float haze = d.timing.z;

            // Floor plane at y = 0. Beams are integrated only as far as it, so
            // nothing glows through the ground.
            float tFloor = (rd.y < -1.0e-4) ? (-ro.y / rd.y) : 1.0e9;
            float tAir = min(tFloor, 60.0);

            float3 col = float3(0.0);

            for (int i = 0; i < BEAMS; ++i) {
                float4 p0 = d.beam[i * 3 + 0];
                float4 p1 = d.beam[i * 3 + 1];
                float4 p2 = d.beam[i * 3 + 2];
                if (p0.w < 0.004) { continue; }

                float sMid;
                float s = inScatter(ro, rd, tAir, p0.xyz, p1.xyz,
                                    p1.w, p2.w, sMid);
                // Haze banks, drifting along the beam.
                //
                // One dimension, not three. A proper 3D value noise here read
                // beautifully and cost 1.7 ms a frame at 1080p, because eight
                // hashed sines per beam is a hundred and twenty-eight of them
                // per pixel — which at 4K would have put the Syphon feed over
                // its frame budget. The variation that actually reads is along
                // the beam's length, and two sines deliver that.
                float x = max(sMid, 0.0) * 0.62 + float(i) * 1.71
                        + d.timing.x * 0.40;
                float bank = 0.70 + 0.30 * (sin(x) * 0.62 + sin(x * 2.17 + 1.1) * 0.38);
                col += p2.xyz * s * p0.w * bank;

                // The fixture itself, seen as a hot point on the truss.
                float3 toApex = p0.xyz - ro;
                float along = dot(toApex, rd);
                if (along > 0.0) {
                    float off = length(toApex - rd * along);
                    col += p2.xyz * p0.w * 0.55
                         * exp(-off * off * 42.0) / (1.0 + along * 0.16);
                }
            }
            col *= haze;

            if (tFloor < 60.0) {
                float3 p = ro + rd * tFloor;
                float dist = length(p.xz);
                float fade = exp(-dist * 0.085);

                // Mirror the view ray and integrate the same rig down it. This
                // is a real reflection, not a copy of the frame flipped over:
                // what shows in the floor is the rig seen from the reflected
                // direction, so a beam sweeping toward the camera sweeps the
                // other way in its own reflection.
                float3 rr = float3(rd.x, -rd.y, rd.z);
                float3 refl = float3(0.0);
                float3 pool = float3(0.0);
                // Far floor is faded to nothing anyway, and it is where most of
                // the floor pixels are; skipping it there is most of the cost of
                // the second pass for none of the picture.
                int reflBeams = (fade > 0.055) ? BEAMS : 0;
                for (int i = 0; i < reflBeams; ++i) {
                    float4 p0 = d.beam[i * 3 + 0];
                    float4 p1 = d.beam[i * 3 + 1];
                    float4 p2 = d.beam[i * 3 + 2];
                    if (p0.w < 0.004) { continue; }
                    float unused;
                    refl += p2.xyz * p0.w
                          * inScatter(p, rr, 60.0, p0.xyz, p1.xyz,
                                      p1.w, p2.w, unused);
                    pool += p2.xyz * p0.w * floorHit(p0.xyz, p1.xyz, p, p2.w);
                }

                // Grazing angles reflect more, which is what makes a floor read
                // as polished rather than as a mirror lying on the ground.
                float fresnel = 0.16 + 0.84 * pow(1.0 - max(-rd.y, 0.0), 4.0);
                col += refl * fresnel * 0.55 * haze * fade;
                col += pool * fade * (0.65 + bass * 0.7);

                // A faint lattice, so the floor has somewhere to be.
                float2 g = abs(fract(p.xz * 0.5) - 0.5);
                float line = 1.0 - smoothstep(0.0, 0.035, min(g.x, g.y));
                col += float3(0.10, 0.26, 0.42) * line * fade
                     * (0.25 + presence * 0.5);
            }

            // Airborne haze, lifted a little by the top end so the room breathes
            // with the track rather than sitting at one density.
            col += float3(0.030, 0.052, 0.105) * haze * (0.5 + treble * 0.8);

            // Tone map, or every beam crossing clips to a white blob and the
            // colours the rig was chosen for are lost exactly where it is
            // brightest.
            col = col / (1.0 + col * 0.55);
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
