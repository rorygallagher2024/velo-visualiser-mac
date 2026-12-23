import Foundation

/// "Silk Smoke" — thin smoke along the floor and up the sides of the frame.
///
/// The earlier version drew contour lines through a noise field, sixty percent
/// of the frame deep, and the bass scaled how far the field was warped, so
/// every kick threw the whole pattern somewhere else. It read as marble.
///
/// Smoke is soft, it has folds, and it is only visible where light catches it.
/// So this is a density with two lights on it, one warm and one cool, and the
/// music plays the lights. The smoke itself drifts at its own pace and is never
/// pushed by a beat, which is most of what makes it look like smoke.
final class SilkSmokeScene: VeloScene {

    let name = "Silk Smoke"

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var drift: Float = 0
    private var body: Float = 0

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        drift += dt * (0.10 + gate.level[2] * 0.07)
        // How much smoke there is follows the section, not the beat.
        let want = gate.presence * (0.55 + gate.level[1] * 0.45)
        body += (want - body) * min(dt * (want > body ? 1.6 : 0.9), 1)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 4)
        p[0] = drift
        p[1] = body
        p[2] = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
        p[3] = gate.level[3]
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(RigShaders.noise)
        \(OverlayShaders.common)

        struct SmokeData { float drift; float body; float swell; float treble; };

        static inline float fold(float n) { return 1.0 - abs(2.0 * n - 1.0); }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant SmokeData &s [[buffer(1)]])
        {
            if (s.body < 0.003) { return float4(0.0, 0.0, 0.0, 1.0); }
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 p = float2(in.position.x - 0.5 * u.resolution.x,
                              0.5 * u.resolution.y - in.position.y) / u.resolution.y;

            // Where smoke is allowed to be: a bank along the floor, thinning
            // with height, and a column up each side.
            float height = p.y + 0.5;
            float side = smoothstep(0.42, 1.0, abs(p.x) / (0.5 * aspect));
            float where = max(exp(-height * height * 9.0), side * exp(-height * 1.2));
            where *= mix(0.12, 1.0, clearOfMiddle(p, 0.18, 0.48));
            if (where < 0.004) { return float4(0.0, 0.0, 0.0, 1.0); }

            // Two rounds of bending, large then small, each carried by the one
            // before. It rises slowly as it goes.
            float t = s.drift;
            float2 q = p * float2(1.0, 1.25) - float2(0.0, t * 0.55);
            float2 a = float2(vnoise(float3(q * 1.5, t * 0.9)),
                              vnoise(float3(q * 1.5 + 17.0, t * 0.9))) - 0.5;
            float2 r = q + a * 0.95;
            float2 b = float2(vnoise(float3(r * 3.4 + 5.0, t * 1.4)),
                              vnoise(float3(r * 3.4 + 31.0, t * 1.4))) - 0.5;
            r += b * 0.36;

            float broad = vnoise(float3(r * 2.1, t * 0.8 + 3.0));
            float fine  = vnoise(float3(r * 5.2 + 9.0, t * 1.2));
            float wisp  = vnoise(float3(r * 12.0 + 21.0, t * 1.7));
            float density = broad * 0.58 + fine * 0.28 + wisp * 0.14;

            // The folds. A sheet of smoke is brightest where it is seen edge on,
            // which is a line that follows the flow.
            float2 sheet = float2(fold(vnoise(float3(r * float2(2.6, 1.5) + 40.0, t))),
                                  fold(vnoise(float3(r * float2(5.4, 2.6) + 60.0, t * 1.3))));
            float silk = pow(sheet.x, 7.0) * 0.80 + pow(sheet.y, 8.0) * 0.55;

            // The same smoke a little nearer the light. Where it is thinner
            // there, the light gets through to here.
            float2 toLight = float2(-sign(p.x) * 0.05, -0.07);
            float ahead = vnoise(float3((r + toLight) * 2.1, t * 0.8 + 3.0));
            float lit = clamp(0.55 + (broad - ahead) * 3.2, 0.12, 1.5);

            float veil = smoothstep(0.28, 0.74, density);
            float smoke = veil * lit * 0.70 + silk * (0.20 + 0.90 * veil);

            // One light each side, warm and cool, mixing across the floor.
            float3 warm = float3(1.00, 0.50, 0.42);
            float3 cool = float3(0.36, 0.62, 1.00);
            float across = smoothstep(-0.75, 0.75, p.x + a.x * 0.6);
            float3 light = mix(warm, cool, across);
            light = mix(light, float3(0.80, 0.74, 0.92), 0.30);

            float level = 0.34 + s.swell * 0.36;
            float3 col = light * smoke * level;
            // Hats catch on the folds, faintly.
            col += float3(0.85, 0.90, 1.0) * silk * silk * s.treble * 0.16;
            col *= where * s.body * 2.0;
            return finishOverlay(col, in.position.xy, 0.62, u);
        }
        """
    }
}
