import Foundation

/// The lens the two Chromatic scenes are seen through.
///
/// Both of them draw the same five classes of particle — bass, mid, high,
/// loudness, beat — and differ only in where the particles are placed. They had
/// grown as two nearly identical files of 180 lines, which is two places for
/// the physics, the palette and the audio mapping to drift apart. Everything
/// they share lives here; each scene supplies only its own placement.
///
/// **A few lights, not a crowd.** These are overlays, screened over video, and
/// they used to draw seven thousand particles each, lit all together by a level
/// that sits at full under a steady kick. Two thirds of the picture was covered.
/// What footage of a club at night really has in it is a handful of big soft
/// discs, which are lamps a long way behind the focus, and a little dust close
/// to it. That is what is drawn now. Each light has a life: it comes up, drifts,
/// goes, and comes back somewhere else.
///
/// What "chromatic" means here is meant literally. The name previously stood
/// for nothing more than "coloured", and the scenes drew flat discs in
/// saturated primaries. A real fast lens wide open does two things to a point
/// of light that is off the focal plane: it spreads it into a disc with a
/// brighter rim, because the disc is an image of the aperture; and it separates
/// the wavelengths radially, because glass refracts blue more than red. Both
/// are modelled below, and both are driven by the music.
struct ChromaticLens {

    /// Floats written into the shared scene buffer.
    static let floatCount = 12

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var bass: Float = 0
    private var mid: Float = 0
    private var high: Float = 0
    private var loud: Float = 0
    private var beat: Float = 0

    /// Distance of the focal plane from the camera.
    private var focus: Float = 1.6
    /// How fast a particle blurs as it leaves the focal plane.
    private var aperture: Float = 0.55
    private var dispersion: Float = 0
    private var clock: Float = 0

    /// Follower rates per second, so the motion is the same at 60 and 240 fps.
    ///
    /// Slow on purpose. These set how many lights are up, which should follow
    /// the section of the track; the kick has its own swell on top.
    private let rise: Float = 2.4
    private let fall: Float = 1.1

    mutating func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        clock += dt

        func follow(_ x: inout Float, _ to: Float) {
            x += (to - x) * min((to > x ? rise : fall) * dt, 1)
        }
        // Straight off the gate, which has already learned what silence reads
        // as, so an empty room is an empty frame.
        follow(&bass, gate.level[0])
        follow(&mid, gate.level[2])
        follow(&high, gate.level[3])
        follow(&loud, gate.presence)
        beat = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3

        // The focal plane drifts through the field, so which layer is sharp
        // keeps changing and the depth is legible.
        let wanted = 1.35 + sin(clock * 0.21) * 0.50
        focus += (wanted - focus) * min(2.2 * dt, 1)

        // Wide open when it is loud. A real lens does the opposite, but the
        // point of stopping down is exposure, and here the trade is legibility:
        // quiet passages want the whole field readable, loud ones want it to
        // smear.
        let wantAperture = 0.30 + loud * 0.42
        aperture += (wantAperture - aperture) * min(2.6 * dt, 1)

        let wantDispersion = 0.025 + high * 0.06 + beat * 0.03
        dispersion += (wantDispersion - dispersion) * min(6.0 * dt, 1)
    }

    func write(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: Self.floatCount)
        p[0] = bass
        p[1] = mid
        p[2] = high
        p[3] = loud
        p[4] = beat
        p[5] = focus
        p[6] = aperture
        p[7] = dispersion
        p[8] = gate.presence
        p[9] = clock
        p[10] = 0
        p[11] = 0
    }

    /// Everything both scenes' shaders share: the data layout, the hashes, the
    /// lens itself, and the fragment stage. A scene adds only its own vertex
    /// function, which decides where its particles live.
    static let shaderCommon = """
        \(OverlayShaders.common)

        struct LensData {
            float bass;
            float mid;
            float high;
            float loud;
            float beat;
            float focus;
            float aperture;
            float dispersion;
            float presence;
            float clock;
            float pad0;
            float pad1;
        };

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float3 tint;
            float  softness;
            float  disp;
            float  gain;
        };

        static inline float hash11(float p) {
            p = fract(p * 0.1031);
            p *= p + 33.33;
            p *= p + p;
            return fract(p);
        }

        static inline float3 hash31(float p) {
            float3 p3 = fract(float3(p) * float3(0.1031, 0.1030, 0.0973));
            p3 += dot(p3, p3.yzx + 33.33);
            return fract((p3.xxy + p3.yzz) * p3.zyx);
        }

        static inline float vnoise(float2 p) {
            float2 i = floor(p), f = fract(p);
            float a = hash11(dot(i, float2(127.1, 311.7)));
            float b = hash11(dot(i + float2(1, 0), float2(127.1, 311.7)));
            float c = hash11(dot(i + float2(0, 1), float2(127.1, 311.7)));
            float d = hash11(dot(i + float2(1, 1), float2(127.1, 311.7)));
            float2 w = f * f * (3.0 - 2.0 * f);
            return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
        }

        /// Divergence-free drift, so the field stirs without the particles
        /// piling up anywhere.
        static inline float2 curl(float2 p) {
            float e = 0.1;
            float nx1 = vnoise(p + float2(0.0, e)), nx2 = vnoise(p - float2(0.0, e));
            float ny1 = vnoise(p + float2(e, 0.0)), ny2 = vnoise(p - float2(e, 0.0));
            return float2(nx1 - nx2, -(ny1 - ny2)) / (2.0 * e);
        }

        /// The five particle classes, and what each one listens to.
        static inline float classEnergy(float cls, constant LensData &L) {
            if (cls < 0.5) { return L.bass; }
            if (cls < 1.5) { return L.mid; }
            if (cls < 2.5) { return L.high; }
            if (cls < 3.5) { return L.loud; }
            return L.beat;
        }

        /// Deliberately off the primaries.
        ///
        /// The originals used pure red, green, blue, magenta and white, which
        /// clip the moment two of them overlap under additive blending — and
        /// with fifteen thousand particles they overlap constantly, which is
        /// why the middle of the old Chromatic Dots was a white hole. These sit
        /// inside the gamut with room to add, and dispersion needs a spectrum
        /// present to separate: a pure primary has nothing to split.
        static inline float3 classTint(float cls) {
            if (cls < 0.5) { return float3(1.00, 0.50, 0.20); }   // amber
            if (cls < 1.5) { return float3(0.26, 0.86, 0.72); }   // jade
            if (cls < 2.5) { return float3(0.38, 0.70, 1.00); }   // ice
            if (cls < 3.5) { return float3(0.70, 0.42, 1.00); }   // violet
            return float3(1.00, 0.84, 0.66);                      // warm white
        }

        struct Lensed {
            float2 clip;
            float  size;
            float  softness;
            float  disp;
            float  gain;
            bool   visible;
        };

        /// Put a particle through a thin lens.
        ///
        /// The circle of confusion is how far the particle sits from the focal
        /// plane, and everything follows from it: the sprite grows, and it dims
        /// as the square of that growth because the same light is spread over
        /// more of the frame. Skipping that second part is what makes most
        /// fake depth of field look like a blur filter — out-of-focus
        /// highlights stay as bright as sharp ones, which no lens does.
        static inline Lensed lensProject(float3 world, float baseSize,
                                         float aspect, float2 resolution,
                                         constant LensData &L)
        {
            Lensed out;
            float z = world.z;
            if (z < 0.12) { out.visible = false; out.clip = float2(1e6); out.size = 0.0;
                            out.softness = 0.0; out.disp = 0.0; out.gain = 0.0;
                            return out; }

            float persp = 1.35 / z;
            out.clip = float2(world.x * persp / aspect, world.y * persp);

            float coc = abs(z - L.focus) * L.aperture;
            out.softness = clamp(coc * 1.8, 0.0, 1.0);

            float px = resolution.y / 1080.0;
            // The cap scales with the canvas too. It was a flat 90 pixels, so the
            // same light was half the size at 4K. 500 is just under what Metal
            // will draw as one point.
            out.size = clamp(baseSize * persp * px * (1.0 + coc * 13.0),
                             1.0, min(190.0 * px, 500.0));
            out.gain = 1.0 / (1.0 + coc * coc * 12.0);

            // Dispersion grows toward the edge of the frame, as it does in a
            // real lens: on axis the wavelengths land together.
            out.disp = L.dispersion * (0.18 + length(out.clip) * 1.25);
            out.visible = true;
            return out;
        }

        /// Aperture image at one radius: a gaussian when sharp, a rimmed disc
        /// when not.
        static inline float aperture(float r, float softness) {
            float sharp = exp(-r * r * 7.0);
            float disc = 1.0 - smoothstep(0.72, 1.0, r);
            // The bright ring is the edge of the iris, and it is the single
            // detail that makes a bokeh read as a lens rather than as a blob.
            float rim = exp(-pow((r - 0.80) / 0.17, 2.0)) * 0.85;
            // Weighted toward the fill rather than the ring. Rim-dominant
            // reads as soap bubbles — which is a real look, from aspherical
            // elements, but it is not light; a bokeh should be a disc of it
            // with a brighter edge.
            return mix(sharp, (disc * 0.78 + rim * 0.46) * 0.9, softness);
        }

        /// Where a light is in its life: which one this is, and how far up.
        struct Life { float seed; float age; float level; };

        static inline Life lifeOf(uint vid, float clock) {
            float a = hash11(float(vid) * 0.713 + 5.0);
            float period = 9.0 + 10.0 * hash11(float(vid) * 0.291 + 2.0);
            float turn = clock / period + a;
            Life l;
            // Each time round it is a different light, somewhere else. Wrapped,
            // so the hash keeps its precision through a long set.
            l.seed = float(vid) + 3.0 + fmod(floor(turn), 64.0) * 811.0;
            l.age = fract(turn);
            l.level = sin(l.age * 3.14159265);
            l.level *= l.level;
            return l;
        }

        /// Nothing drawn.
        static inline VSOut unlit() {
            VSOut out;
            out.position = float4(1e6, 1e6, 0.0, 1.0);
            out.size = 0.0;
            out.tint = float3(0.0);
            out.softness = 0.0;
            out.disp = 0.0;
            out.gain = 0.0;
            return out;
        }

        /// Everything after placement. `s` is where on the canvas the light is
        /// wanted, in half-heights from the middle.
        static inline VSOut lightAt(uint vid, bool dust, float2 s, Life life, float depth,
                                    float aspect, float2 resolution, constant LensData &L)
        {
            float cls = float(vid % 5u);
            // How loud its part of the music is decides how many of a class are
            // up, not how bright they all are.
            float energy = cls > 3.5 ? L.loud : classEnergy(cls, L);
            float turn = hash11(life.seed * 0.517 + 1.0) * 0.72 - 0.06;
            float up = smoothstep(max(turn, 0.0), turn + 0.26, energy) * life.level;
            if (up < 0.004) { return unlit(); }

            // Lamps keep to either side of the focal plane and never cross it. A
            // disc caught halfway to a point looks like a target. Dust stays
            // close to the plane, or there would be nothing sharp.
            float z;
            if (dust) { z = L.focus + (depth - 0.5) * 0.45; }
            else if (depth < 0.42) { z = L.focus - 0.42 - depth * 0.75; }
            else { z = L.focus + 0.50 + (depth - 0.42) * 1.6; }
            z = max(z, 0.42);
            // A slow dolly. Near lights slide further than far ones, which is
            // parallax, and it is the only cue that tells the eye the field has
            // real depth rather than sorted blur.
            float2 pan = float2(sin(L.clock * 0.13) * 0.20, cos(L.clock * 0.097) * 0.12);
            float3 world = float3(s * z / 1.35 + pan * (dust ? 0.6 : 1.0), z);

            float h = hash11(life.seed * 0.371);
            Lensed lp = lensProject(world, dust ? 1.6 + h * 2.2 : 5.5 + h * 8.0,
                                    aspect, resolution, L);
            if (!lp.visible) { return unlit(); }

            VSOut out;
            out.position = float4(lp.clip, 0.0, 1.0);
            out.size = lp.size;
            out.tint = classTint(cls);
            out.softness = lp.softness;
            out.disp = lp.disp;

            // Kept off the person by its edge, not its centre: a big disc
            // reaches a long way in.
            float2 p = float2(lp.clip.x * aspect, lp.clip.y) * 0.5;
            float reach = lp.size / resolution.y * 0.5;
            float clear = clearOfMiddle(p * max(1.0 - reach / max(length(p), 1e-3), 0.0),
                                        0.20, 0.42);
            // Warm lights take the kick, and a little of it reaches the rest.
            float kick = L.beat * (cls < 0.5 || cls > 3.5 ? 0.75 : 0.25);
            // Dust glints.
            float glint = dust ? 0.35 + 0.65 * pow(0.5 + 0.5 * sin(L.clock * (1.1 + h * 1.9)
                                                                 + life.seed), 3.0) : 1.0;
            out.gain = lp.gain * up * clear * glint * (dust ? 1.7 : 1.0) * (0.72 + kick);
            return out;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     float2 pc [[point_coord]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant LensData &L [[buffer(1)]])
        {
            float2 c = pc * 2.0 - 1.0;
            float r = length(c);
            if (r > 1.0) { discard_fragment(); }

            // Three radii, one per channel. Blue focuses short and red long, so
            // blue lands inside the disc and red outside it — which is the
            // direction real glass disperses, and the reason an out-of-focus
            // highlight has a warm outer fringe and a cool core.
            float d = vs.disp;
            float3 chroma = float3(aperture(r * (1.0 + d), vs.softness),
                                   aperture(r,             vs.softness),
                                   aperture(r * (1.0 - d), vs.softness));

            // The exposure lifts the whole field once, rather than weakening the
            // falloff in the lens, which is what makes the blur read as a lens.
            // The limit is low because these add where they overlap.
            float3 col = vs.tint * chroma * vs.gain * 2.4;
            return finishOverlay(col, vs.position.xy, 0.55, u);
        }
        """
}
