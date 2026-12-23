import Foundation

/// "Cyber Horizon" — a grid of light running away under the shot.
///
/// The horizon sits a third of the way up the frame, below the hands and the
/// decks in most framings, and everything above it is left alone. It used to be
/// a thick bright bar through the middle of the picture. It is a hairline now,
/// and it dies away before it reaches the sides.
///
/// Each kick sets off a pulse at the viewer's feet that runs out to the horizon,
/// so the beat is something that travels rather than the whole grid blinking.
final class CyberHorizonScene: VeloScene {

    let name = "Cyber Horizon"

    private static let pulses = 4
    /// Seconds a pulse takes to reach the horizon.
    private static let life: Float = 1.3

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var scroll: Float = 0
    private var body: Float = 0
    private var age = [Float](repeating: 9, count: pulses)
    private var next = 0

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        scroll += dt * (0.30 + gate.level[1] * 0.35)
        // Wrapped at a whole number of cells, so the grid never loses precision
        // in a long set and never jumps.
        if scroll > 512 { scroll -= 512 }
        let want = gate.presence * (0.55 + gate.level[1] * 0.45)
        body += (want - body) * min(dt * (want > body ? 3 : 1.5), 1)

        for i in 0..<Self.pulses { age[i] += dt / Self.life }
        if kicks.landed, BeatBus.showBeatsOnVisuals {
            age[next] = 0
            next = (next + 1) % Self.pulses
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: SIMD4<Float>.self, capacity: 2)
        p[0] = SIMD4(scroll, body, kicks.swell, gate.level[3])
        p[1] = SIMD4(age[0], age[1], age[2], age[3])
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(OverlayShaders.common)

        struct HorizonData { float4 state; float4 age; };   // scroll, body, swell, treble

        /// How much of this pixel a grid line covers, given how many cells the
        /// pixel spans. Where the lines are closer than pixels it settles to
        /// their average instead of shimmering.
        static inline float2 gridLine(float x, float span) {
            float d = abs(fract(x - 0.5) - 0.5);
            float w = 0.012;
            float line = clamp((w + span * 0.75 - d) / max(span, 1e-5), 0.0, 1.0)
                       * min(1.0, 2.0 * w / max(span, 1e-5) + 0.35);
            line = mix(line, 2.0 * w, smoothstep(0.25, 0.7, span));
            float halo = exp(-d * 15.0) * (1.0 - smoothstep(0.12, 0.45, span));
            return float2(line, halo);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant HorizonData &d [[buffer(1)]])
        {
            constexpr float HORIZON = -0.17;
            constexpr float EYE = 0.23;      // height of the eye, in cells

            float body = d.state.y;
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float px = 1.0 / u.resolution.y;
            float2 p = float2(in.position.x - 0.5 * u.resolution.x,
                              0.5 * u.resolution.y - in.position.y) * px;
            float up = p.y - HORIZON;
            if (body < 0.003 || up > 0.16) { return float4(0.0, 0.0, 0.0, 1.0); }

            float across = p.x / (0.5 * aspect);
            float ends = exp(-across * across * 2.6);
            float3 cyan = float3(0.16, 0.78, 1.00);
            float3 violet = float3(0.72, 0.30, 1.00);
            float3 col = float3(0.0);

            // The horizon: a hairline with a little light above it.
            float hair = max(0.0010, px * 0.8);
            float glow = exp(-up * up / (hair * hair)) * 0.55
                       + exp(-abs(up) * (up > 0.0 ? 34.0 : 60.0)) * 0.13;
            col += mix(violet, cyan, 0.25 + 0.35 * d.state.w) * glow * ends
                 * (0.75 + d.state.z * 0.60);

            if (up < 0.0) {
                float dy = -up;
                float depth = EYE / max(dy, 1e-4);
                float2 cell = float2(p.x * depth / EYE * 0.85 + 0.5, depth + d.state.x);
                float2 span = float2(px * depth / EYE * 0.85, px * depth / dy);
                float2 along = gridLine(cell.x, span.x);
                float2 rungs = gridLine(cell.y, span.y);
                float line = max(along.x, rungs.x);
                float halo = max(along.y, rungs.y);

                // How far out, 0 at the bottom of the frame and 1 at the horizon.
                float out = 1.0 - dy / (0.5 + HORIZON);
                float run = 0.0;
                for (int i = 0; i < 4; i++) {
                    float a = d.age[i];
                    if (a > 1.0) { continue; }
                    // Quick past the viewer, slowing into the distance.
                    float front = 1.0 - pow(1.0 - a, 2.2);
                    float behind = front - out;
                    float width = 0.17 * (1.0 - front) + 0.03;
                    float shape = behind > 0.0 ? exp(-behind / width)
                                               : exp(behind / (width * 0.2));
                    run += shape * (1.0 - a) * (1.0 - a * 0.4);
                }
                float3 tint = mix(cyan, violet, smoothstep(0.25, 0.95, out));
                // Into mist before it meets the horizon, and out to the sides.
                float fade = smoothstep(0.0, 0.07, dy) * exp(-across * across * 0.8);
                col += tint * (line * (0.40 + run * 0.80) + halo * (0.030 + run * 0.17)) * fade;
            }
            return finishOverlay(col * body, in.position.xy, 0.78, u);
        }
        """
    }
}
