import Foundation

/// "Night Rain" — rain on the lens, lit by the club.
///
/// An overlay for footage. Each drop is a small glass bead, so what it shows is
/// the room behind the camera upside down: five coloured lamps, one for each
/// part of the music. When a part gets louder its colour comes up in every drop
/// at once, which is the thing that makes it look like real light on real glass
/// and not like a pattern of dots.
///
/// Three kinds of water. Fine beads that land, sit a while and dry. Larger drops
/// that do the same. And runners, which stick, slip and hurry down the glass,
/// leaving a broken trail. A busier track brings more of all three.
///
/// Screened over video a drop can only add light, so there is no dark rim to
/// draw. The shape is carried by what glass does with light instead: bright at
/// the edge opposite the lamp, a pinpoint on the near side, clear between.
final class NightRainScene: VeloScene {

    let name = "Night Rain"

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var lamps = [Float](repeating: 0, count: 5)
    private var body: Float = 0
    private var wet: Float = 0
    private var fall: Float = 0
    private var clock: Float = 0

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        clock += dt
        body += (gate.presence - body) * min(dt * (gate.presence > body ? 2.2 : 0.9), 1)
        let busy = gate.presence * 0.45 + gate.level[0] * 0.55
        wet += (busy - wet) * min(dt * (busy > wet ? 0.7 : 0.35), 1)
        fall += dt * (0.55 + wet * 0.75)

        let kick = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
        let want: [Float] = [
            gate.level[0] * (0.25 + kick * 1.0),
            0.20 + gate.level[1] * 0.65,
            0.15 + gate.level[2] * 0.75,
            0.10 + gate.level[3] * 0.85,
            0.30 + gate.presence * 0.40,
        ]
        for i in 0..<5 {
            lamps[i] += (want[i] - lamps[i]) * min(dt * (want[i] > lamps[i] ? 12 : 4), 1)
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 9)
        p[0] = body
        p[1] = wet
        p[2] = fall
        p[3] = clock
        for i in 0..<5 { p[4 + i] = lamps[i] }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(OverlayShaders.common)

        struct Data { float body; float wet; float fall; float clock; float lamp[5]; };

        static inline float3 hash3(float2 p, float seed) {
            float3 q = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973) + seed * 0.137);
            q += dot(q, q.yxz + 33.33);
            return fract((q.xxy + q.yzz) * q.zyx);
        }

        /// The room, as a drop would see it in direction `v`.
        static inline float3 room(float2 v, constant Data &d) {
            const float2 at[5] = { float2(-0.62, 0.30), float2(0.70, 0.12), float2(0.20, 0.72),
                                   float2(-0.25, 0.55), float2(0.05, -0.60) };
            const float3 tone[5] = { float3(1.00, 0.44, 0.18), float3(0.72, 0.34, 0.80),
                                     float3(0.30, 0.58, 1.00), float3(0.62, 0.88, 1.00),
                                     float3(1.00, 0.74, 0.50) };
            float3 c = float3(0.0);
            for (int i = 0; i < 5; ++i) {
                float2 e = v - at[i];
                c += tone[i] * d.lamp[i] * exp(-dot(e, e) * 4.0) * 0.86;
            }
            return c;
        }

        /// One drop. `q` runs from -1 to 1 across it and `centre` is where it
        /// sits on the glass.
        static inline float3 drop(float2 q, float2 centre, float soft, float3 h,
                                  constant Data &d)
        {
            float r2 = dot(q, q);
            if (r2 > 1.3) { return float3(0.0); }
            float r = sqrt(r2);
            float inside = 1.0 - smoothstep(1.0 - soft, 1.0 + soft, r);
            // Glass bends hardest at its edge, and turns the picture over.
            float2 seen = -q * (0.55 + 0.75 * r2) + centre * float2(0.30, 0.22);
            float3 light = room(seen, d);
            float rim = smoothstep(0.30, 0.96, r);
            float3 c = light * (0.20 + rim * 0.80);
            // Lit from above, so the bright crescent is at the bottom.
            c += room(float2(centre.x * 0.4, 0.45), d) * smoothstep(0.45, 0.95, r)
               * smoothstep(0.1, -0.9, q.y) * 0.55;
            float2 g = q - float2(-0.30, 0.42);
            c += (light * 0.3 + float3(0.75, 0.85, 1.0) * (0.10 + d.lamp[3] * 0.50))
               * exp(-dot(g, g) * 46.0) * (0.35 + h.z * 0.65);
            return c * inside;
        }

        /// Drops that land, sit and dry, one to a cell at most.
        static inline float3 resting(float2 p, float cell, float share, float seed, float px,
                                     constant Data &d)
        {
            float3 sum = float3(0.0);
            float2 g = p / cell;
            float2 base = floor(g);
            for (int y = 0; y <= 1; ++y) {
                for (int x = 0; x <= 1; ++x) {
                    float2 id = base + float2(x, y) - step(fract(g), 0.5);
                    float3 k = hash3(id, seed);
                    float life = 9.0 + k.x * 11.0;
                    float age = d.clock / life + k.y;
                    float3 h = hash3(id + floor(age) * 17.3, seed + 3.1);
                    float t = fract(age);
                    float2 c = (id + 0.5 + (h.xy - 0.5) * 0.62) * cell;
                    // Whether it is there at all depends on how hard it rains.
                    float there = smoothstep(h.z - 0.10, h.z + 0.04, share);
                    float clear = clearOfMiddle(c, 0.25, 0.50);
                    float size = cell * (0.09 + 0.19 * k.z * k.z)
                               * smoothstep(0.0, 0.012, t) * (1.0 - 0.55 * smoothstep(0.55, 1.0, t));
                    float shown = there * clear * smoothstep(1.0, 0.86, t);
                    if (shown < 0.004 || size < px * 0.4) { continue; }
                    float2 q = (p - c) / size;
                    // No drop is a circle. A little lean and a little sag.
                    q.x += sin(q.y * 1.7 + h.x * 6.0) * 0.16;
                    q.y *= 0.88 + h.y * 0.2 - q.y * 0.05;
                    sum += drop(q, c, max(px / size, 0.06), h, d) * shown;
                }
            }
            return sum;
        }

        /// How far down its column a runner is, 0 to 1. It sticks and slips.
        static inline float slip(float t, float k) {
            float s = t * 6.2831853;
            return t + 0.034 * sin(s * 3.0 + k * 6.0) + 0.021 * sin(s * 7.0 + k * 19.0)
                 - 0.034 * sin(k * 6.0) - 0.021 * sin(k * 19.0);
        }

        static inline float3 runners(float2 p, float wide, float seed, float px,
                                     constant Data &d)
        {
            float3 sum = float3(0.0);
            float col0 = floor(p.x / wide);
            for (int i = -1; i <= 1; ++i) {
                float id = col0 + float(i);
                float3 k = hash3(float2(id, 7.0), seed);
                float age = d.fall * (0.055 + 0.055 * k.x) + k.y * 7.0;
                float3 h = hash3(float2(id, floor(age) + 31.0), seed + 5.7);
                float there = smoothstep(h.x - 0.06, h.x + 0.06, d.wet * 0.85);
                if (there < 0.004) { continue; }
                float t = fract(age);
                float y = 0.62 - slip(t, h.y) * 1.30;
                float x0 = (id + 0.5 + (h.z - 0.5) * 0.5) * wide;
                // The path wanders, and the trail stays on it.
                float wander = wide * 0.16;
                float xHead = x0 + sin(y * 9.0 + h.y * 6.0) * wander + sin(y * 23.0) * wander * 0.25;
                float size = 0.0085 + 0.0065 * h.y;
                float2 head = float2(xHead, y);
                float2 q = (p - head) / size;
                q.x *= 1.12 + clamp(q.y, -1.0, 1.0) * 0.20;
                q.y *= q.y > 0.0 ? 0.62 : 0.95;
                sum += drop(q, head, max(px / size, 0.06), h, d)
                     * clearOfMiddle(head, 0.25, 0.46) * there * 1.15;

                float up = p.y - y;
                if (up > size && up < 0.55) {
                    float x = x0 + sin(p.y * 9.0 + h.y * 6.0) * wander + sin(p.y * 23.0) * wander * 0.25;
                    float off = p.x - x;
                    float dry = exp(-up * 5.5) * clearOfMiddle(float2(x, p.y), 0.25, 0.46) * there;
                    // A wet streak you mostly do not see, and the beads it breaks into.
                    float w = max(size * 0.34, px);
                    sum += room(float2(off / size * 0.6, 0.45), d) * exp(-off * off / (w * w))
                         * dry * 0.16;
                    float cell = size * 2.3;
                    float n = floor(p.y / cell);
                    float3 b = hash3(float2(id, n), seed + 9.2);
                    float2 c = float2(x + (b.x - 0.5) * size * 0.8, (n + 0.5 + (b.y - 0.5) * 0.4) * cell);
                    float s = size * (0.26 + 0.40 * b.z) * (0.55 + 0.45 * exp(-up * 3.0));
                    if (b.y > 0.3) {
                        sum += drop((p - c) / s, c, max(px / s, 0.10), b, d) * dry * 0.95;
                    }
                }
            }
            return sum;
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]])
        {
            if (d.body < 0.003) { return float4(0.0, 0.0, 0.0, 1.0); }
            float px = 1.0 / u.resolution.y;
            float2 p = float2(in.position.x - u.resolution.x * 0.5,
                              u.resolution.y * 0.5 - in.position.y) * px;
            float3 col = float3(0.0);
            if (clearOfMiddle(p, 0.20, 0.24) > 0.0) {
                col += resting(p, 0.030, 0.12 + d.wet * 0.28, 1.0, px, d) * 0.75;
                col += resting(p, 0.092, 0.14 + d.wet * 0.42, 2.0, px, d);
                col += runners(p, 0.115, 4.0, px, d);
            }
            return finishOverlay(col * d.body * 1.25, in.position.xy, 0.85, u);
        }
        """
    }
}
