import Foundation
import Metal

/// "Key Wheel" — what key the track is in, and what will mix with it.
///
/// Twelve places round a wheel, minor keys on the inner ring and major on the
/// outer, in the order DJs number them: one step round is one note different, so
/// neighbours blend. The key being played lights up, the three that will mix
/// with it are lit more quietly, and its code is in the middle.
///
/// Outside the ring are the twelve notes as they sound, laid out in the same
/// order. That arrangement is the check on the answer: a key's seven notes are
/// always neighbours here, so a track in one key lights one side of the wheel,
/// and a mix that clashes lights both.
///
/// ``KeyFinder`` does the listening. When two keys are too close to call, the
/// other one is shown as well.
final class KeyWheelScene: VeloScene {

    let name = "Key Wheel"

    private static let lineGlyphs = 28

    private let finder = KeyFinder()
    private var gate = BandGate()
    private var kicks = KickFollower()
    private var glow = [Float](repeating: 0, count: 24)
    private var near = [Float](repeating: 0, count: 24)
    private var shown: Int?
    /// 0 while the middle changes from one answer to the next.
    private var settle: Float = 0
    private var sheet: GlyphSheet?
    private var labels: [SIMD4<Float>] = []

    var historyBuffer: MTLBuffer? { sheet?.buffer }

    func prepare(device: MTLDevice) {
        let made = GlyphSheet(device: device, fontName: "Satoshi-Medium",
                              characters: "0123456789ABCDEFG#b majorinlstegc+-")
        sheet = made
        labels = Array(repeating: .zero, count: 72)
        for key in 0..<24 {
            let angle = Float(KeyFinder.number(key)) / 12 * 2 * .pi
            let radius: Float = KeyFinder.isMinor(key) ? 0.276 : 0.370
            let size: Float = KeyFinder.isMinor(key) ? 0.034 : 0.038
            for (i, g) in made.place(KeyFinder.code(key), x: sin(angle) * radius,
                                     y: cos(angle) * radius, size: size).enumerated() where i < 3 {
                labels[key * 3 + i] = g
            }
        }
    }

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        finder.update(rate: audio.sampleRate, dt: dt) {
            audio.fillWaveform($0, count: KeyFinder.window)
        }

        // Fade the middle out, change it, fade it back.
        if finder.key != shown {
            settle -= dt * 5
            if settle <= 0 { settle = 0; shown = finder.key }
        } else {
            settle = min(settle + dt * 3, 1)
        }
        for k in 0..<24 {
            var lit: Float = 0, soft: Float = 0
            if let key = finder.key {
                if k == key { lit = 1 }
                else if k == finder.runnerUp { lit = 0.45 }
                else if KeyFinder.blends(k, key) { soft = 1 }
            }
            glow[k] += (lit - glow[k]) * min(dt * 4, 1)
            near[k] += (soft - near[k]) * min(dt * 3, 1)
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: SIMD4<Float>.self, capacity: 1 + 12 + 24 + 72 + Self.lineGlyphs * 2)
        let swell = BeatBus.showBeatsOnVisuals ? kicks.swell : 0
        let hue = shown.map { Float(KeyFinder.number($0) - 1) / 12 } ?? 0
        p[0] = SIMD4(swell, finder.confidence, hue, shown == nil ? 0 : settle)
        // Notes in wheel order, so the shader needs no music theory.
        for note in 0..<12 {
            p[KeyFinder.number(note)] = SIMD4(finder.notes[note], 0, 0, 0)
        }
        for k in 0..<24 {
            let place = KeyFinder.number(k) - 1 + (KeyFinder.isMinor(k) ? 12 : 0)
            p[13 + place] = SIMD4(glow[k], near[k], 0, 0)
            for i in 0..<3 { p[37 + place * 3 + i] = labels[k * 3 + i] }
        }

        var line: [(SIMD4<Float>, Float)] = []
        func add(_ text: String, y: Float, size: Float, bright: Float) {
            line += (sheet?.place(text, x: 0, y: y, size: size) ?? []).map { ($0, bright * settle) }
        }
        if let key = shown {
            add(KeyFinder.code(key), y: 0.030, size: 0.150, bright: 1)
            add(KeyFinder.title(key), y: -0.066, size: 0.034, bright: 0.80)
            if let other = finder.runnerUp, other != key {
                add("or " + KeyFinder.code(other), y: -0.112, size: 0.026, bright: 0.55)
            } else if abs(finder.cents) >= 5 {
                add(String(format: "%+d cents", Int(finder.cents.rounded())),
                    y: -0.112, size: 0.024, bright: 0.45)
            }
        } else {
            add("listening", y: 0, size: 0.034, bright: 0.45)
        }
        for i in 0..<Self.lineGlyphs {
            let at = 109 + i * 2
            p[at] = i < line.count ? line[i].0 : .zero
            p[at + 1] = SIMD4(i < line.count ? line[i].1 : 0, 0, 0, 0)
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(GlyphSheet.shader)

        constant int LINE = \(Self.lineGlyphs);

        struct Data {
            float4 state;        // kick, confidence, hue, how settled
            float4 note[12];
            float4 lit[24];      // majors by place, then minors: this key, blends
            float4 label[72];
            float4 line[LINE * 2];
        };

        static inline float3 wheelColour(float t) {
            float3 c = 0.5 + 0.5 * cos(6.2831853 * (t + float3(0.02, 0.36, 0.68)));
            return mix(c, float3(dot(c, float3(0.33))), 0.18);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     device const uchar *sheet [[buffer(2)]])
        {
            float side = min(u.resolution.x, u.resolution.y);
            float2 p = float2(in.position.x - u.resolution.x * 0.5,
                              u.resolution.y * 0.5 - in.position.y) / side;
            float px = 1.0 / side;
            float r = length(p);
            float3 col = float3(0.0);

            // Which of the twelve places, and how far round it, in radius units.
            float turn = atan2(p.x, p.y) / 6.2831853 * 12.0;
            int at = int(round(turn));
            float across = (turn - float(at)) / 12.0 * 6.2831853 * r;
            int place = ((at + 12 + 11) % 12);          // 0 is number one
            float halfWide = r * 3.1415927 / 12.0;
            float gap = halfWide - abs(across) - 0.0035;
            float3 hue = wheelColour(float(place) / 12.0);

            // The two rings of keys.
            for (int ring = 0; ring < 2; ++ring) {
                float mid = ring == 0 ? 0.370 : 0.276;
                float deep = ring == 0 ? 0.045 : 0.043;
                float2 e = float2(abs(across) - halfWide + 0.0035, abs(r - mid) - deep) + 0.009;
                float sd = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - 0.009;
                if (sd > 0.09) { continue; }
                int k = place + ring * 12;
                float lit = d.lit[k].x * (0.86 + 0.14 * d.state.x);
                float soft = d.lit[k].y;
                float inside = smoothstep(px, -px, sd);
                float edge = smoothstep(1.6 * px + 0.0012, 0.0006, abs(sd + 0.0012));
                float shade = 0.82 + 0.18 * smoothstep(-deep, deep, r - mid);
                float3 body = hue * (0.075 + soft * 0.24 + lit * 0.92) * shade;
                float letter = 0.0;
                for (int i = 0; i < 3; ++i) {
                    letter = max(letter, glyphAt(p, d.label[k * 3 + i], sheet, px));
                }
                // Dark letters on a lit key, light ones on the rest.
                float3 ink = mix(float3(0.50 + max(soft, min(lit * 2.0, 1.0)) * 0.42), float3(0.02), smoothstep(0.55, 0.8, lit));
                body = mix(body, ink, letter);
                col = mix(col, body, inside);
                col += hue * edge * (0.16 + soft * 0.42 + lit * 0.3) * (1.0 - letter);
                col += hue * lit * exp(-max(sd, 0.0) * 42.0) * 0.30 * (1.0 - inside);
            }

            // The notes, growing outward.
            float level = d.note[place].x;
            float start = 0.426, reach = 0.058 * level;
            float bar = smoothstep(px, -px, abs(across) - halfWide * 0.62)
                      * smoothstep(-px, px, r - start);
            col += hue * bar * smoothstep(px, -px, r - start - 0.0035) * 0.30;
            col += mix(hue, float3(1.0), 0.18 * level) * bar * smoothstep(px, -px, r - start - reach)
                 * (0.25 + 0.75 * level);

            // How sure it is: a fine arc round the middle, filling from the top.
            float3 mine = wheelColour(d.state.z);
            float arc = smoothstep(1.5 * px + 0.0012, 0.0004, abs(r - 0.205));
            float round01 = fract(atan2(p.x, p.y) / 6.2831853 + 1.0);
            col += arc * (0.07 + mine * d.state.w
                          * smoothstep(0.004, -0.004, round01 - d.state.y) * 0.85);
            col += mine * d.state.w * exp(-r * r * 60.0) * (0.045 + 0.05 * d.state.x);

            if (r < 0.2) {
                float ink = 0.0;
                for (int i = 0; i < LINE; ++i) {
                    float bright = d.line[i * 2 + 1].x;
                    if (bright <= 0.0) { continue; }
                    ink = max(ink, glyphAt(p, d.line[i * 2], sheet, px) * bright);
                }
                col = mix(col, float3(0.97), ink);
            }
            return float4(themeGrade(min(col, 1.0), u) * u.dim, 1.0);
        }
        """
    }
}
