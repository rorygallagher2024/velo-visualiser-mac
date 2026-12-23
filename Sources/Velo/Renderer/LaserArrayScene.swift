import Foundation

/// "Laser Array" — fans of thin beams from the corners of the frame.
///
/// It used to be fourteen wide rainbow rays out of the centre, which over a
/// video of a DJ means out of the DJ's face. The projectors are now where a rig
/// puts them, just out of shot at the corners, firing across the picture
/// through haze. The beams dim as they travel and dim again over the middle.
///
/// The kick lights the beams and they fall away before the next. Every eight
/// beats the pattern changes: the whole fan, alternate beams, or a run across
/// it. The lower pair only joins when there is real weight in the track, so a
/// breakdown is two faint fans and a drop is four.
final class LaserArrayScene: VeloScene {

    let name = "Laser Array"

    private static let beams = 7

    private static let colours: [(SIMD3<Float>, SIMD3<Float>)] = [
        (SIMD3(0.10, 1.00, 0.55), SIMD3(0.10, 0.62, 1.00)),
        (SIMD3(0.16, 0.50, 1.00), SIMD3(0.86, 0.20, 1.00)),
        (SIMD3(0.08, 0.90, 1.00), SIMD3(0.20, 0.34, 1.00)),
        (SIMD3(1.00, 0.22, 0.46), SIMD3(1.00, 0.56, 0.16)),
    ]

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var clock: Float = 0
    private var sweep: Float = 0
    private var weight: Float = 0
    private var beat = 0
    private var top = [Float](repeating: 0, count: beams)
    private var bottom = [Float](repeating: 0, count: beams)
    private var colourA = colours[0].0
    private var colourB = colours[0].1

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        clock += dt
        // Integrated, never assigned: the fans must not rewind when the mix
        // thins out.
        sweep += dt * (0.16 + gate.level[2] * 0.22)
        if kicks.landed { beat += 1 }

        // Slow, so that it is the section that brings the lower pair in and not
        // a single note.
        let heavy = max(0, gate.level[0] - 0.35) / 0.65
        weight += (heavy - weight) * min(dt * (heavy > weight ? 0.9 : 0.6), 1)

        let pair = Self.colours[(beat / 32) % Self.colours.count]
        colourA += (pair.0 - colourA) * min(dt * 1.2, 1)
        colourB += (pair.1 - colourB) * min(dt * 1.2, 1)

        let flash = BeatBus.showBeatsOnVisuals ? kicks.value : 0.35
        let resting = gate.presence * (0.16 + gate.level[2] * 0.12)
        let pattern = (beat / 8) % 3
        for i in 0..<Self.beams {
            let on: Float
            switch pattern {
            case 0: on = 1
            case 1: on = (i + beat) % 2 == 0 ? 1 : 0.12
            default:
                // A run along the fan, once a beat.
                let at = min(kicks.since * 2.2, 1.4) * Float(Self.beams)
                on = 0.15 + 1.1 * exp(-pow(Float(i) - at, 2) * 0.7)
            }
            let lit = resting + flash * on * 0.80
            // Rises at once, falls over a few frames.
            top[i] += (lit - top[i]) * min(dt * (lit > top[i] ? 60 : 14), 1)
            let mirrored = (resting * 0.5 + flash * (pattern == 1 ? 1.12 - on : on) * 0.62) * weight
            bottom[i] += (mirrored - bottom[i]) * min(dt * (mirrored > bottom[i] ? 60 : 14), 1)
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: SIMD4<Float>.self, capacity: 3 + Self.beams)
        p[0] = SIMD4(clock, gate.presence, weight, 0)
        p[1] = SIMD4(colourA, 0)
        p[2] = SIMD4(colourB, 0)
        let topAt = -0.66 + sin(sweep * 0.9) * 0.16
        let topHalf = 0.40 + sin(sweep * 0.57 + 1) * 0.16
        let lowAt = 0.72 + sin(sweep * 0.74 + 2) * 0.15
        let lowHalf = 0.32 + sin(sweep * 0.49) * 0.13
        for i in 0..<Self.beams {
            let t = Float(i) / Float(Self.beams - 1) * 2 - 1
            p[3 + i] = SIMD4(topAt + t * topHalf, top[i], lowAt + t * lowHalf, bottom[i])
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(RigShaders.noise)
        \(OverlayShaders.common)

        constant int BEAMS = \(Self.beams);

        struct LaserData {
            float4 state;       // clock, presence, weight
            float4 colourA;
            float4 colourB;
            float4 beam[BEAMS]; // upper angle, upper level, lower angle, lower level
        };

        /// One beam: a hot thread a pixel or two wide, and the haze it lights.
        static inline float beamAt(float2 rel, float angle, float level, float px) {
            float2 dir = float2(cos(angle), sin(angle));
            float along = dot(rel, dir);
            if (along < 0.0) { return 0.0; }
            float off = abs(rel.x * dir.y - rel.y * dir.x);
            // It spreads very slightly with distance, as a real one does.
            float w = 0.0011 + along * 0.0011;
            // Never thinner than a pixel, and dimmer by as much as it had to be
            // widened, so a small canvas shows the same light.
            float drawn = max(w, px * 0.8);
            float core = exp(-off * off / (drawn * drawn)) * (w / drawn);
            float glow = exp(-off * 58.0) * 0.13;
            return (core + glow) * level * exp(-along * 0.95);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant LaserData &d [[buffer(1)]])
        {
            if (d.state.y < 0.002) { return float4(0.0, 0.0, 0.0, 1.0); }
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float px = 1.0 / u.resolution.y;
            float2 p = float2(in.position.x - 0.5 * u.resolution.x,
                              0.5 * u.resolution.y - in.position.y) * px;

            // The rig is symmetrical, so the right-hand pair is the left-hand
            // pair seen in a mirror.
            float2 upper = float2(-aspect * 0.5 - 0.02, 0.53);
            float2 lower = float2(-aspect * 0.5 - 0.02, -0.53);
            float2 m = float2(-p.x, p.y);
            float2 uA = p - upper, uB = m - upper, lA = p - lower, lB = m - lower;
            float hi = 0.0, lo = 0.0;
            for (int i = 0; i < BEAMS; i++) {
                float4 b = d.beam[i];
                hi += beamAt(uA, b.x, b.y, px) + beamAt(uB, b.x, b.y, px);
                if (b.w > 0.002) {
                    lo += beamAt(lA, b.z, b.w, px) + beamAt(lB, b.z, b.w, px);
                }
            }

            // Haze is uneven, and a beam is only as visible as the air it is in.
            float t = d.state.x;
            float air = vnoise(float3(p * 3.1 + float2(t * 0.07, -t * 0.03), t * 0.10)) * 0.65
                      + vnoise(float3(p * 8.3 + float2(-t * 0.11, t * 0.05), t * 0.17)) * 0.35;
            air = 0.35 + 1.15 * smoothstep(0.22, 0.78, air);

            float clear = mix(0.10, 1.0, clearOfMiddle(p, 0.16, 0.52));
            float3 col = (d.colourA.rgb * hi + d.colourB.rgb * lo) * air * clear * 1.5;
            return finishOverlay(col, in.position.xy, 0.80, u);
        }
        """
    }
}
