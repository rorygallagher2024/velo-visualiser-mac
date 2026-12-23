import Foundation

/// "Starscape" — ported from Android.
///
/// A star field drifting past the viewer. Stars loop through depth and pass
/// outward as they arrive, smearing into fine radial streaks at speed.
///
/// As an overlay it has one problem to solve: the vanishing point of a star
/// field is the middle of the frame, which is where the person is. So stars are
/// dark until they are well clear of it, and what is seen is the ones going by
/// at the sides. The section of the track sets the pace, the kick lifts the
/// light, highs drive a per-star twinkle, and in silence there is nothing.
///
/// Drawn as point sprites, the way the Android original draws it. The first
/// attempt here searched a per-pixel hash grid for stars instead, which is the
/// wrong tool twice over: a star is a sub-pixel object, so point-sampling one
/// at pixel centres snapped it into hard blocks rather than fading, and
/// thirty-two grid layers were walked per pixel to find a few hundred stars —
/// 5 ms at two megapixels, four times that on a real fullscreen canvas. A
/// sprite is O(stars) rather than O(pixels x layers), and it is analytically
/// smooth at any resolution.
///
/// There is still no vertex buffer. Each star's direction and depth seed come
/// from hashing its own `vertex_id`, which is the same fixed random set the
/// Android VBO holds, generated where it is read instead of uploaded.
final class StarscapeScene: VeloScene {

    let name = "Starscape"

    private static let starCount = 1500

    let draw = SceneDraw.points(StarscapeScene.starCount)

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var pace: Float = 0
    private var body: Float = 0
    private var travel: Float = 0
    private var warpRate: Float = 0

    private let baseSpeed: Float = 0.035    // depth units per second
    private let bassBoost: Float = 0.085    // extra speed in a heavy passage

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        // Slow. Speed that jumps with every kick reads as stuttering video.
        pace += (gate.level[0] - pace) * min(dt * 0.8, 1)
        body += (gate.presence - body) * min(dt * (gate.presence > body ? 2.5 : 1.2), 1)

        // Kept as a rate as well as an accumulation: the shader needs the
        // current speed to work out how far each star moved, and so how long
        // its streak should be.
        warpRate = baseSpeed + pace * bassBoost
        // Wrapped, not left to grow. Depth is read through fract() anyway, and
        // an ever-climbing float loses the precision the wrap depends on.
        travel = (travel + warpRate * dt).truncatingRemainder(dividingBy: 1)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 5)
        p[0] = travel
        p[1] = body
        p[2] = gate.level[3]
        p[3] = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
        p[4] = warpRate
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(OverlayShaders.common)

        struct StarData {
            float travel;
            float body;
            float high;
            float swell;
            float warp;      // depth units per second, for the streak length
        };

        constant float STREAK_SECONDS = 0.09;   // shutter time for the smear
        constant float MAX_SPRITE_PX  = 192.0;  // bound on a near star's fill

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float3 tint;
            float  bright;
            float  seed;
            float2 dir;      // streak axis, in sprite space
            float  stretch;  // sprite length over sprite width
        };

        // One float in, three out. Enough decorrelation to place a star, pick
        // its depth and vary its colour from nothing but its index.
        static inline float3 hash31(float p) {
            float3 p3 = fract(float3(p) * float3(0.1031, 0.1030, 0.0973));
            p3 += dot(p3, p3.yzx + 33.33);
            return fract((p3.xxy + p3.yzz) * p3.zyx);
        }

        // Radial expansion. Stars crowd the vanishing point while far away and
        // accelerate off the edge as they arrive; the 0.98 is how hard that
        // acceleration bites.
        static inline float spreadAt(float z) {
            return z / (1.0 - z * 0.98);
        }

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant StarData &s [[buffer(1)]])
        {
            float3 h = hash31(float(vid) + 1.0);

            // xy is the star's fixed direction from the centre, z its depth
            // seed — the same three floats per star the Android VBO carries.
            float2 dirSeed = h.xy * 2.0 - 1.0;

            // A star sitting exactly on the vanishing point never moves and
            // never streaks, so push the innermost ones out to a floor.
            float r0 = max(length(dirSeed), 1e-5);
            dirSeed *= max(r0, 0.05) / r0;

            float z = fract(h.z + s.travel);          // 0 far .. 1 near

            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 halfRes = u.resolution * 0.5;

            float2 clipNow = dirSeed * spreadAt(z);
            clipNow.x /= aspect;

            // Where it was a moment ago, which is the streak. STREAK_SECONDS
            // is a shutter time rather than the frame time: measuring it in
            // frames would lengthen every streak whenever the rate dropped.
            float zPrev = max(z - s.warp * STREAK_SECONDS, 0.0);
            float2 clipPrev = dirSeed * spreadAt(zPrev);
            clipPrev.x /= aspect;

            // Clip space spans -1..1 across the whole canvas, so half the
            // resolution converts a clip delta into pixels.
            float2 deltaPx = (clipNow - clipPrev) * halfRes;
            float trailPx = length(deltaPx);
            float2 dir = trailPx > 1e-4 ? deltaPx / trailPx : float2(1.0, 0.0);

            // A second, independent draw for the star's own character.
            float3 g = hash31(float(vid) * 1.618 + 91.7);
            float seed = g.y;

            // Sizes are pixels at a 1080-tall reference, scaled with the canvas
            // so a star stays the same apparent size on a 4K display instead of
            // shrinking to a speck.
            float dpi = max(u.resolution.y / 1080.0, 1.0);
            float corePx = mix(1.8, 6.0, z * z) * (0.7 + g.x * g.x * 1.1) * dpi;
            // Never below a pixel and a half. A sprite smaller than a pixel is
            // exactly the aliasing this visual used to have: it flickers as it
            // crosses pixel centres instead of fading. Depth is carried by
            // brightness instead, which has no such floor.
            corePx = max(corePx, 1.5);

            float lenPx = min(corePx + trailPx, MAX_SPRITE_PX);

            VSOut out;
            out.position = float4(clipNow, 0.0, 1.0);
            out.size = lenPx;
            out.stretch = lenPx / corePx;

            // point_coord runs y-down from the sprite's top-left while clip
            // space runs y-up, so the streak axis has to be mirrored or half
            // the field smears the wrong way.
            out.dir = float2(dir.x, -dir.y);

            // Fade in at the horizon and out at the edge, so the depth
            // wrap-around is invisible.
            float fade = smoothstep(0.0, 0.05, z) * (1.0 - smoothstep(0.92, 1.0, z));
            float bright = z * fade * (0.40 + 1.10 * g.z * g.z);
            // Dark until it is clear of whoever is in the middle.
            bright *= clearOfMiddle(float2(clipNow.x * aspect, clipNow.y) * 0.5, 0.24, 0.54);
            // Spread the same light along a longer streak rather than letting
            // fast stars turn into solid bars.
            out.bright = bright / pow(out.stretch, 0.35);

            // Mostly cold white, some warm, and a few with real colour in them.
            out.tint = mix(float3(0.58, 0.76, 1.0), float3(1.0, 0.90, 0.76), seed);
            if (g.x > 0.86) { out.tint = seed > 0.5 ? float3(0.80, 0.50, 1.0) : float3(0.36, 0.80, 1.0); }
            out.seed = seed;
            return out;
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     float2 pc [[point_coord]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant StarData &s [[buffer(1)]])
        {
            // Sprite-local, -1..1 across the square.
            float2 c = pc * 2.0 - 1.0;

            // Into the streak's own frame: x along the direction of travel, y
            // across it. The sprite is square; the star is not, so the across
            // axis is scaled up until the unit circle becomes the right ellipse.
            float2 t = float2(dot(c, in.dir), dot(c, float2(-in.dir.y, in.dir.x)));
            t.y *= in.stretch;

            float d = dot(t, t);
            if (d > 1.0) { discard_fragment(); }

            float glow = exp(-d * 3.0);

            float twinkle = 0.7 + 0.3 * sin(u.time * 6.0 + in.seed * 100.0);
            twinkle = mix(1.0, twinkle, s.high);     // highs drive the twinkle

            float3 col = in.tint * in.bright * glow * twinkle
                       * s.body * (2.1 + s.swell * 1.5);
            return finishOverlay(col, in.position.xy, 0.80, u);
        }
        """
    }
}
