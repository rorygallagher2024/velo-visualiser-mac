import Foundation

/// The lens the two Chromatic scenes are seen through.
///
/// Both of them draw the same five classes of particle — bass, mid, high,
/// loudness, beat — and differ only in where the particles are placed. They had
/// grown as two nearly identical files of 180 lines, which is two places for
/// the physics, the palette and the audio mapping to drift apart. Everything
/// they share lives here; each scene supplies only its own placement.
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
    /// The originals smoothed by a fixed 0.15 of the remaining distance every
    /// frame, which is not a rate at all: at 120 fps it converged in half the
    /// time it took at 60, so the scene was visibly twitchier on a ProMotion
    /// display than on an external monitor.
    private let follow: Float = 9

    mutating func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt

        let k = min(follow * dt, 1)
        // Straight off the gate, which has already learned what silence reads
        // as. The originals subtracted a fixed 0.15 and rescaled, which is a
        // guess at the floor rather than a measurement of it, and it left the
        // field faintly alive in a silent room.
        bass += (gate.level[0] - bass) * k
        mid += (gate.level[2] - mid) * k
        high += (gate.level[3] - high) * k
        loud += (gate.presence - loud) * k

        let envelope = BeatBus.current.visualEnvelope
        beat += (envelope - beat) * min(follow * 2.2 * dt, 1)

        // The focal plane drifts through the field, so which layer is sharp
        // keeps changing and the depth is legible. Bass pulls focus forward,
        // which reads as the field lunging at the camera on a drop.
        let wanted = 1.35 + sin(clock * 0.21) * 0.58 - gate.level[0] * 0.42
        focus += (wanted - focus) * min(2.2 * dt, 1)

        // Wide open when it is loud. A real lens does the opposite, but the
        // point of stopping down is exposure, and here the trade is legibility:
        // quiet passages want the whole field readable, loud ones want it to
        // smear.
        let wantAperture = 0.20 + gate.presence * 0.52
        aperture += (wantAperture - aperture) * min(2.6 * dt, 1)

        let wantDispersion = 0.02 + gate.level[3] * 0.16 + beat * 0.10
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

        static inline float classSpeed(float cls) {
            if (cls < 0.5) { return 0.45; }
            if (cls < 1.5) { return 0.9; }
            if (cls < 2.5) { return 1.8; }
            if (cls < 3.5) { return 0.7; }
            return 2.6;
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
            if (cls < 0.5) { return float3(1.00, 0.52, 0.22); }   // amber
            if (cls < 1.5) { return float3(0.30, 0.95, 0.62); }   // jade
            if (cls < 2.5) { return float3(0.45, 0.78, 1.00); }   // ice
            if (cls < 3.5) { return float3(0.72, 0.45, 1.00); }   // violet
            return float3(1.00, 0.94, 0.86);                      // warm white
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

            float px = max(resolution.y / 1080.0, 1.0);
            out.size = clamp(baseSize * persp * px * (1.0 + coc * 7.0), 1.0, 90.0);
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

            // Exposure. Spreading a point into a disc and conserving its
            // energy is correct and leaves the field far darker than the flat
            // discs it replaces, so the whole thing is lifted once here rather
            // than by weakening the falloff, which would undo the physics that
            // makes the bokeh read.
            float3 col = vs.tint * chroma * vs.gain * 4.2;
            col = col / (1.0 + col * 0.40);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
}
