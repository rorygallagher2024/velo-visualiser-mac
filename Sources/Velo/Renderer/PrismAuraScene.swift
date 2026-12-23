import Foundation

/// "Prism Aura" — a glass prism held at the edge of the lens.
///
/// People who film sets do this for real: a prism or a crystal just inside the
/// frame throws soft bands of spectrum over the corners of the shot. The
/// earlier version drew a full ring at close to full white, brighter than the
/// footage under it. These are arcs of very large circles, centred well outside
/// the picture, so only a sweep of each is ever visible, and their light is
/// uneven along its length as refracted light is.
///
/// With them come a few aperture-shaped discs of blur, and one thin horizontal
/// streak that the kick lifts.
final class PrismAuraScene: VeloScene {

    let name = "Prism Aura"

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var drift: Float = 0
    private var twinkle: Float = 0
    private var body: Float = 0

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        drift += dt * (0.09 + gate.level[2] * 0.08)
        twinkle += dt * (0.5 + gate.level[3] * 0.7)
        let want = gate.presence * (0.6 + gate.level[2] * 0.4)
        body += (want - body) * min(dt * (want > body ? 2.5 : 1.2), 1)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 5)
        p[0] = drift
        p[1] = twinkle
        p[2] = body
        p[3] = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
        p[4] = gate.level[3]
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(RigShaders.noise)
        \(OverlayShaders.common)

        struct AuraData { float drift; float twinkle; float body; float swell; float treble; };

        static inline float bump(float x, float at, float w) {
            float d = (x - at) / w;
            return exp(-d * d);
        }

        /// Red to violet over 0...1, dark at both ends. The bands overlap, so
        /// the middle passes through yellow and cyan as a real spectrum does.
        static inline float3 spectrum(float x) {
            float3 c = float3(bump(x, 0.30, 0.21) + 0.34 * bump(x, 0.90, 0.13),
                              bump(x, 0.49, 0.20) * 0.86,
                              bump(x, 0.70, 0.20));
            // Never pure. Glass scatters, and a pure stripe of each colour looks
            // printed on.
            float fade = smoothstep(0.0, 0.34, x) * (1.0 - smoothstep(0.62, 1.0, x));
            return mix(c, float3(dot(c, float3(0.34))), 0.24) * fade;
        }

        static inline float3 band(float2 p, float2 centre, float radius, float width,
                                  float seed, float t)
        {
            float2 r = p - centre;
            float x = (length(r) - radius) / width + 0.5;
            if (x < 0.0 || x > 1.0) { return float3(0.0); }
            float along = atan2(r.y, r.x);
            // Bright and dim stretches along its length, and through them the
            // fine rays that come of an edge that is not quite true.
            float slow = vnoise(float3(along * 4.2 + seed, t * 0.45, seed));
            float rays = vnoise(float3(along * 34.0 + seed, x * 0.7, t * 0.5 + seed));
            float fine = vnoise(float3(along * 95.0 + seed, x * 0.5, t * 0.7 + seed));
            return spectrum(x) * smoothstep(0.18, 0.80, slow)
                 * (0.78 + 0.30 * rays + 0.14 * fine);
        }

        /// Distance from the centre of a hexagon, 1 on its edge.
        static inline float hexagon(float2 p, float turn) {
            float c = cos(turn), s = sin(turn);
            p = abs(float2(c * p.x - s * p.y, s * p.x + c * p.y));
            return max(p.x * 0.8660254 + p.y * 0.5, p.y);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant AuraData &s [[buffer(1)]])
        {
            if (s.body < 0.003) { return float4(0.0, 0.0, 0.0, 1.0); }
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 p = float2(in.position.x - 0.5 * u.resolution.x,
                              0.5 * u.resolution.y - in.position.y) / u.resolution.y;
            float edge = 0.5 * aspect;
            float t = s.drift;
            float open = clearOfMiddle(p, 0.24, 0.56);

            // The bands, one to each of two opposite corners with a fainter
            // second reflection inside it. The kick widens them slightly, as if
            // the glass had been tilted.
            float wide = 1.0 + s.swell * 0.16;
            float2 sway = float2(sin(t * 0.9) * 0.13, cos(t * 0.7) * 0.18);
            float3 col = float3(0.0);
            float2 cA = float2(-edge - 0.62, 0.82) + sway;
            float2 cB = float2( edge + 0.70, -0.78) - sway.yx;
            col += band(p, cA, 1.02, 0.30 * wide, 3.0, t);
            col += band(p, cA, 0.70, 0.20 * wide, 11.0, t) * 0.55;
            col += band(p, cB, 1.08, 0.33 * wide, 23.0, t);
            col += band(p, cB, 0.74, 0.21 * wide, 37.0, t) * 0.55;
            col *= 0.42 + s.swell * 0.34;

            // Out-of-focus points of light, shaped by the iris. Each colour is
            // a slightly different size, which puts the fringe on the rim.
            float3 discs = float3(0.0);
            for (int j = 0; j < 9; j++) {
                float fj = float(j);
                float h1 = hash2(float2(fj, 1.0)), h2 = hash2(float2(fj, 2.0));
                float h3 = hash2(float2(fj, 3.0));
                float2 at = float2((j % 2 == 0 ? -1.0 : 1.0) * edge * (0.52 + h1 * 0.46),
                                   (h2 - 0.5) * 0.95);
                at += float2(sin(t * 0.7 + fj * 2.1), cos(t * 0.5 + fj * 1.4)) * 0.07;
                float size = 0.028 + h3 * h3 * 0.060;
                float2 rel = p - at;
                if (dot(rel, rel) > size * size * 1.7) { continue; }
                float x = hexagon(rel, 0.26) / size;
                float3 xs = x * float3(0.95, 1.0, 1.06);
                float3 fill = 1.0 - smoothstep(0.86, 1.0, xs);
                float3 rim = fill * smoothstep(0.62, 0.95, xs);
                float glint = 0.5 + 0.5 * sin(s.twinkle * (0.6 + h1 * 0.8) + fj * 2.4);
                float3 tint = mix(float3(1.0, 0.70, 0.42), float3(0.50, 0.78, 1.0), h2);
                discs += tint * (fill * 0.32 + rim * 0.42) * glint * glint;
            }
            col += discs * (0.18 + s.treble * 0.34);

            // The streak.
            float y = -0.31 + sin(t * 0.6) * 0.035;
            float x0 = sin(t * 0.43 + 1.0) * edge * 0.55;
            float dy = abs(p.y - y), dx = abs(p.x - x0);
            float streak = exp(-dy * dy * 90000.0) * 0.8 + exp(-dy * 95.0) * 0.20;
            col += float3(0.36, 0.60, 1.0) * streak * exp(-dx * 2.6) * s.swell * 0.55;

            col *= open * s.body;
            return finishOverlay(col, in.position.xy, 0.66, u);
        }
        """
    }
}
