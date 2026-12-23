import Foundation

/// The picture behind ``MainstageScene``.
///
/// Nine offscreen passes and a final one:
///
/// 0. `msField`, tiny. The rig's light on the crowd, as a map seen from above.
/// 1. `msSurface`, full size. Everything solid, lit, in linear light with no
///    upper limit, plus how far away it was. Analytic ray tracing throughout:
///    slabs, capped cylinders and planes, so silhouettes are exact and nothing
///    marches. Anything thinner than a pixel — truss tube, a raised arm — is
///    composited by *coverage* rather than hit-or-miss, which is what stops a
///    lattice of 5 cm tube twenty metres away from boiling as the camera moves.
/// 2. `msVolume`, half size. The air. Each head is a real cone with a real
///    interval along the view ray, sampled through drifting haze and stopped by
///    the depth from pass 1. It is soft by nature, so half size costs nothing
///    visible and saves three quarters of the most expensive part.
/// 3. `msComposite`, full size. Air over surfaces, matched by depth so haze does
///    not bleed around edges, then the lens flares and the lasers — both too
///    fine to survive half size.
/// 4. `msBloom0…4`. Light scattering in the lens. A lamp in a photograph is
///    recognisable as a lamp because of the glow around it, and that is light
///    from *other* pixels, which no single pass can reach.
///
/// `veloFragment` then smooths edges, adds the bloom, exposes and grades.
extension MainstageScene {

    /// The main hang: fourteen long-throw boxes with four wider ones under them
    /// for the people at the front. Front-top corner (y, z) and down-angle of
    /// each, hung from the bumper at the local origin.
    ///
    /// Solved here because it is a chain — each box hangs from the bottom of the
    /// one above — and because the splay is what makes the shape. Real arrays
    /// open progressively: almost nothing between the top boxes, which throw to
    /// the back of the field, and several degrees between the bottom ones, which
    /// cover the front. That is the J, and it curves *back* under itself toward
    /// the stage, since the lower boxes point down.
    private static var cabinetTable: String {
        let splay: [Float] = [1, 0.25, 0.25, 0.25, 0.5, 0.5, 0.5, 1, 1, 1.5, 2, 2, 3, 3,
                              4, 5, 7, 10]
        var y: Float = 0, z: Float = 0, angle: Float = 0
        return splay.enumerated().map { k, step in
            angle += step
            let a = angle * .pi / 180
            let height: Float = k < longThrow ? 0.438 : 0.354
            defer {
                y -= cos(a) * height
                z -= sin(a) * height
            }
            return "float4(\(y), \(z), \(sin(a)), \(cos(a)))"
        }.joined(separator: ", ")
    }
    private static let cabinets = 18
    private static let longThrow = 14

    private static func bloomPass(_ level: Int) -> String {
        """
        fragment float4 msBloom\(level)(VSOut in [[stage_in]],
                                 texture2d<float> src [[texture(\(level + 4))]])
        {
            return float4(downsample(src, in.uv, \(level == 0 ? "true" : "false")), 1.0);
        }
        """
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.commonShader)
        \(Self.geometryShader)
        \(Self.screenShader)
        \(Self.crowdShader)
        \(Self.surfaceShader)
        \(Self.volumeShader)
        \(Self.compositeShader)
        \((0..<5).map(bloomPassSource).joined(separator: "\n"))
        \(Self.finalShader)
        """
    }

    private func bloomPassSource(_ level: Int) -> String { Self.bloomPass(level) }

    // MARK: - Shared

    private static var commonShader: String {
        """
        constant int MOVERS = \(movers);
        constant int JETS   = \(jets);
        constant int LASER0 = \(laserStart);
        constant int BEAMS  = \(beams);
        constant float FOCAL = \(focal);
        constant float BIG = 1.0e9;

        struct Data {
            float4 camPos;     // xyz, clock
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float4 audio;      // presence, bass, mid, treble
            float4 timing;     // pulse, haze, beatPhase, beatIndex
            float4 show;       // energy, dropness, strobe, blinder
            float4 extra;      // handsUp, crowdBeat, co2, laserFire
            float4 wall;       // from, to, mix, level
            float4 colA;
            float4 colB;
            float4 glow;       // light thrown by the screen
            float4 beam[BEAMS * 4];
            float4 spec[\(spectrumBins / 4)];
        };

        struct VSOut { float4 position [[position]]; float2 uv; };

        // Its own vertex stage, because every pass here is a different size and
        // a pixel position alone does not say where on the canvas it is.
        vertex VSOut veloVertex(uint vid [[vertex_id]]) {
            float2 p = float2((vid << 1) & 2, vid & 2);
            VSOut out;
            out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
            out.uv = float2(p.x, 1.0 - p.y);
            return out;
        }

        static inline float3 viewRay(float2 uv, constant Uniforms &u, constant Data &d)
        {
            float2 ndc = float2(uv.x, 1.0 - uv.y) * 2.0 - 1.0;
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            return normalize(d.camRight.xyz * (ndc.x * aspect)
                           + d.camUp.xyz * ndc.y
                           + d.camFwd.xyz * FOCAL);
        }

        // Integer hashing. The usual fract(sin()) loses its precision, and its
        // randomness, a few hundred units from the origin.
        static inline uint ihash(uint x) {
            x ^= x >> 16; x *= 0x7feb352dU;
            x ^= x >> 15; x *= 0x846ca68bU;
            return x ^ (x >> 16);
        }
        static inline float hash2(float2 p) {
            int2 i = int2(floor(p));
            return float(ihash(uint(i.x) * 0x9E3779B1U ^ ihash(uint(i.y)))
                         >> 8) * (1.0 / 16777216.0);
        }
        static inline float hash3(int3 i) {
            uint h = uint(i.x) * 0x9E3779B1U ^ uint(i.y) * 0x85EBCA77U
                   ^ uint(i.z) * 0xC2B2AE3DU;
            h ^= h >> 15; h *= 0x2C1B3C6DU; h ^= h >> 12;
            return float(h >> 8) * (1.0 / 16777216.0);
        }
        static inline float vnoise(float3 p) {
            float3 f0 = floor(p);
            int3 i = int3(f0);
            float3 f = p - f0;
            f = f * f * (3.0 - 2.0 * f);
            float4 a = float4(hash3(i), hash3(i + int3(0, 1, 0)),
                              hash3(i + int3(0, 0, 1)), hash3(i + int3(0, 1, 1)));
            float4 b = float4(hash3(i + int3(1, 0, 0)), hash3(i + int3(1, 1, 0)),
                              hash3(i + int3(1, 0, 1)), hash3(i + int3(1, 1, 1)));
            float4 x = mix(a, b, f.x);
            float2 y = mix(x.xz, x.yw, f.y);
            return mix(y.x, y.y, f.z);
        }

        static inline float specAt(constant Data &d, float t) {
            float x = saturate(t) * \(spectrumBins - 1).0;
            int i = int(x);
            int j = min(i + 1, \(spectrumBins - 1));
            return mix(d.spec[i >> 2][i & 3], d.spec[j >> 2][j & 3], x - float(i));
        }

        // How far across a head's cone a point sits, squared, 0 on the axis and
        // 1 at the edge. Shared by the air and the surfaces, so a beam lands
        // exactly where it is drawn.
        static inline float coneAt(float3 p, float4 p0, float4 p1, float r0,
                                   thread float &radius)
        {
            float3 v = p - p0.xyz;
            float s = dot(v, p1.xyz);
            radius = r0 + p1.w * max(s, 0.0);
            if (s < 0.25) { return 9.0; }
            return max(dot(v, v) - s * s, 0.0) / (radius * radius);
        }
        """
    }

    // MARK: - Geometry

    private static var geometryShader: String {
        """
        struct Hit {
            float t;
            float3 n;
            float3 q;      // position in the object's own frame
            int kind;
            float id;
        };

        constant int K_DECK = 1, K_WALL = 2, K_CLOTH = 3, K_CAB = 4, K_GROUND = 5,
                     K_STEEL = 6, K_HEAD = 7, K_LENS = 8, K_SUB = 9, K_RISER = 10,
                     K_BOOTH = 11, K_IMAG = 12, K_ROOF = 13;

        static inline float boxHit(float3 ro, float3 rd, float3 lo, float3 hi,
                                   thread float3 &nrm)
        {
            float3 inv = 1.0 / rd;
            float3 t0 = (lo - ro) * inv;
            float3 t1 = (hi - ro) * inv;
            float3 tn = min(t0, t1);
            float3 tf = max(t0, t1);
            float tNear = max(max(tn.x, tn.y), tn.z);
            float tFar  = min(min(tf.x, tf.y), tf.z);
            if (tFar < tNear || tNear <= 0.0) { return BIG; }
            nrm = -sign(rd) * step(tn.yzx, tn.xyz) * step(tn.zxy, tn.xyz);
            return tNear;
        }

        // Only whether, not where: the cheap test in front of every group.
        static inline bool boxMaybe(float3 ro, float3 inv, float3 lo, float3 hi, float tMax)
        {
            float3 t0 = (lo - ro) * inv;
            float3 t1 = (hi - ro) * inv;
            float3 tn = min(t0, t1);
            float3 tf = max(t0, t1);
            float a = max(max(tn.x, tn.y), tn.z);
            float b = min(min(tf.x, tf.y), tf.z);
            return b > max(a, 0.0) && a < tMax;
        }

        static inline void addBox(float3 ro, float3 rd, float3 lo, float3 hi,
                                  int kind, thread Hit &h)
        {
            float3 n;
            float t = boxHit(ro, rd, lo, hi, n);
            if (t < h.t) {
                h.t = t; h.n = n; h.kind = kind; h.id = 0.0;
                h.q = ro + rd * t - lo;
            }
        }

        // A box with its own axes, for yokes and anything that pans.
        static inline void addObb(float3 oc, float3 rd, float3 X, float3 Y, float3 Z,
                                  float3 half3, int kind, thread Hit &h)
        {
            float3 o = float3(dot(oc, X), dot(oc, Y), dot(oc, Z));
            float3 r = float3(dot(rd, X), dot(rd, Y), dot(rd, Z));
            float3 n;
            float t = boxHit(o, r, -half3, half3, n);
            if (t < h.t) {
                h.t = t; h.kind = kind; h.id = 0.0;
                h.n = X * n.x + Y * n.y + Z * n.z;
                h.q = o + r * t;
            }
        }

        /// Ray against a flat-ended cylinder. Returns t and the normal.
        static inline float4 cylinderHit(float3 ro, float3 rd, float3 a, float3 b, float r)
        {
            float3 ba = b - a, oc = ro - a;
            float baba = dot(ba, ba), bard = dot(ba, rd), baoc = dot(ba, oc);
            float k2 = baba - bard * bard;
            float k1 = baba * dot(oc, rd) - baoc * bard;
            float k0 = baba * dot(oc, oc) - baoc * baoc - r * r * baba;
            float h = k1 * k1 - k2 * k0;
            if (h < 0.0) { return float4(BIG); }
            h = sqrt(h);
            float t = (-k1 - h) / k2;
            float y = baoc + t * bard;
            if (y > 0.0 && y < baba) {
                return float4(t, (oc + t * rd - ba * y / baba) / r);
            }
            t = ((y < 0.0 ? 0.0 : baba) - baoc) / bard;
            if (abs(k1 + k2 * t) < h) {
                return float4(t, ba * sign(y) / sqrt(baba));
            }
            return float4(BIG);
        }

        // ------------------------------------------------------------------
        // The PA
        // ------------------------------------------------------------------

        // Sized from the touring boxes everybody knows by sight: a dual 15"
        // long-throw element, a dual 12" under it, a small front fill, and a
        // dual 18" sub. Half width, height, depth.
        constant float3 BOX_LONG = float3(0.671, 0.438, 0.520);
        constant float3 BOX_DOWN = float3(0.669, 0.354, 0.400);
        constant float3 BOX_FILL = float3(0.365, 0.250, 0.480);
        constant float3 BOX_SUB  = float3(0.670, 0.550, 0.710);
        // Half width of the bare moulding between the grilles.
        constant float FLARE = 0.078;
        constant float PORT = 0.180;

        constant int CABS = \(cabinets);
        constant int LONGS = \(longThrow);
        // Midway between the roof tower and its own.
        constant float PA_X = 12.70;
        constant float4 CAB[CABS] = { \(cabinetTable) };

        static inline float3 boxSize(float id)
        {
            return id < 0.5 ? BOX_LONG : id < 1.5 ? BOX_DOWN : BOX_FILL;
        }

        /// Which way the front of a box really faces, `x` metres off its centre.
        ///
        /// The fronts are not flat. Two grilles are set in a shallow V, facing
        /// slightly inward, with a flared slot between them; a sub has a wide
        /// curved port there instead. It is a few centimetres of relief, far
        /// too little to need geometry, but it makes the two halves take light
        /// differently, which is most of what you see of a black box.
        static inline float3 faceNormal(float x, float slot, float vee)
        {
            float nx = abs(x) < slot ? -0.85 * x / slot : -sign(x) * vee;
            return normalize(float3(nx, 0.0, 1.0));
        }

        /// One flown array, every cabinet its own box at its own angle.
        static inline void addArray(float3 ro, float3 rd, float side, thread Hit &h)
        {
            // Into the array's frame: hung from the origin, facing +z, toed in
            // slightly toward the middle of the field.
            float3 o = ro - float3(side * PA_X, 12.05, -10.55);
            float c = 0.9976, s = -side * 0.0698;
            o = float3(c * o.x - s * o.z, o.y, s * o.x + c * o.z);
            float3 r = float3(c * rd.x - s * rd.z, rd.y, s * rd.x + c * rd.z);
            float3 ir = 1.0 / r;
            float3 t0 = (float3(-0.68, -7.7, -2.3) - o) * ir;
            float3 t1 = (float3(0.68, 0.20, 0.08) - o) * ir;
            float3 tn = min(t0, t1), tf = max(t0, t1);
            float a = max(max(max(tn.x, tn.y), tn.z), 0.0);
            float b = min(min(min(tf.x, tf.y), tf.z), h.t);
            if (b <= a) { return; }

            // The bumper it all flies from.
            float3 n;
            float t = boxHit(o, r, float3(-0.67, 0.04, -0.80), float3(0.67, 0.15, 0.05), n);
            if (t < h.t) {
                h.t = t; h.kind = K_STEEL; h.id = 0.0; h.q = o + r * t;
                h.n = float3(c * n.x + s * n.z, n.y, -s * n.x + c * n.z);
            }
            // The boxes hang in order, so the heights this ray passes through
            // say which one or two it can touch. Asking all eighteen cost more
            // than the rest of the stage put together.
            float ya = o.y + r.y * a, yb = o.y + r.y * b;
            float high = max(ya, yb), low = min(ya, yb);
            for (int k = max(int(-high / BOX_LONG.y), 0); k < CABS; ++k) {
                float4 cab = CAB[k];
                // Its back edge rises above its front as it tips forward.
                if (cab.x + 0.30 < low) { break; }
                float id = k < LONGS ? 0.0 : 1.0;
                float3 size = boxSize(id);
                float2 rel = o.yz - cab.xy;
                // Down the face, and out of it.
                float2 down = float2(-cab.w, -cab.z);
                float2 outward = float2(-cab.z, cab.w);
                float3 oo = float3(o.x, dot(rel, down), dot(rel, outward));
                float3 rr = float3(r.x, dot(r.yz, down), dot(r.yz, outward));
                t = boxHit(oo, rr, float3(-size.x, 0.005, -size.z),
                           float3(size.x, size.y - 0.005, 0.0), n);
                if (t < h.t) {
                    h.q = oo + rr * t;
                    if (n.z > 0.5) { n = faceNormal(h.q.x, FLARE, 0.15); }
                    float2 yz = down * n.y + outward * n.z;
                    h.t = t; h.kind = K_CAB; h.id = id;
                    h.n = float3(c * n.x + s * yz.y, yz.x, -s * n.x + c * yz.y);
                }
            }
        }

        /// A column of subs, `count` high, with its front at `foot.z`.
        static inline void addSubs(float3 ro, float3 rd, float3 foot, float count,
                                   thread Hit &h)
        {
            float3 lo = foot - float3(BOX_SUB.x, 0.0, BOX_SUB.z);
            float3 hi = foot + float3(BOX_SUB.x, BOX_SUB.y * count, 0.0);
            float3 n;
            float t = boxHit(ro, rd, lo, hi, n);
            if (t >= h.t) { return; }
            float3 q = ro + rd * t - foot;
            h.t = t; h.kind = K_SUB; h.id = 0.0;
            h.q = float3(q.x, (fract(clamp(q.y / BOX_SUB.y, 0.0, count - 0.001)) - 0.5)
                              * BOX_SUB.y, q.z);
            h.n = n.z > 0.5 ? faceNormal(h.q.x, PORT, 0.0) : n;
        }

        // Subs along the ground, in front of the stage from one PA tower to the
        // other. Spaced apart, not packed: a line of sources that far across
        // has to be spread to cover the field evenly, and the gaps are how you
        // recognise it.
        constant float SUB_PITCH = 1.76;
        constant float SUB_FRONT = -8.70;
        constant float SUB_HIGH = 4.0;

        static inline void addGroundSubs(float3 ro, float3 rd, float3 inv, thread Hit &h)
        {
            float3 lo = float3(-14.8, 0.0, SUB_FRONT - BOX_SUB.z);
            float3 hi = float3(14.8, SUB_HIGH * BOX_SUB.y + 0.52, SUB_FRONT);
            float3 t0 = (lo - ro) * inv, t1 = (hi - ro) * inv;
            float3 tn = min(t0, t1), tf = max(t0, t1);
            float a = max(max(max(tn.x, tn.y), tn.z), 0.0);
            float b = min(min(tf.x, tf.y), tf.z);
            if (b <= a || a >= h.t) { return; }
            // Only the columns this ray passes: one or two, not seventeen.
            float xa = (ro.x + rd.x * a) / SUB_PITCH, xb = (ro.x + rd.x * b) / SUB_PITCH;
            int first = max(int(round(min(xa, xb))), -8);
            int last = min(min(int(round(max(xa, xb))), 8), first + 3);
            for (int i = first; i <= last; ++i) {
                float x = float(i) * SUB_PITCH;
                addSubs(ro, rd, float3(x, 0.0, SUB_FRONT), SUB_HIGH, h);
                // Front fills on every third stack, for the people too close to
                // hear the flown boxes over their heads.
                if (abs(i) % 3 != 2) { continue; }
                float top = SUB_HIGH * BOX_SUB.y + 0.01;
                float3 n;
                float t = boxHit(ro, rd,
                    float3(x - BOX_FILL.x, top, SUB_FRONT - 0.06 - BOX_FILL.z),
                    float3(x + BOX_FILL.x, top + BOX_FILL.y * 2.0, SUB_FRONT - 0.06), n);
                if (t < h.t) {
                    float3 p = ro + rd * t;
                    float down = (top + BOX_FILL.y * 2.0 - p.y) / BOX_FILL.y;
                    h.t = t; h.kind = K_CAB; h.id = 2.0;
                    h.q = float3(p.x - x, fract(clamp(down, 0.0, 1.999)) * BOX_FILL.y,
                                 p.z - SUB_FRONT + 0.06);
                    h.n = n.z > 0.5 ? faceNormal(h.q.x, FLARE * 0.6, 0.15) : n;
                }
            }
        }

        /// One side's hang, and the pair of chain hoists holding it up.
        static inline void addPA(float3 ro, float3 rd, float3 inv, float s, thread Hit &h)
        {
            float3 lo = float3(s * PA_X - 0.85, 4.0, -13.0);
            float3 hi = float3(s * PA_X + 0.85, 13.0, -10.2);
            if (!boxMaybe(ro, inv, lo, hi, h.t)) { return; }
            addArray(ro, rd, s, h);
            lo.y = 12.10;
            if (!boxMaybe(ro, inv, lo, hi, h.t)) { return; }
            for (int k = 0; k < 2; ++k) {
                float cx = s * PA_X + (k == 0 ? -0.42 : 0.42);
                addBox(ro, rd, float3(cx - 0.10, 12.34, -11.30), float3(cx + 0.10, 12.66, -11.10),
                       K_STEEL, h);
                addBox(ro, rd, float3(cx - 0.022, 12.15, -11.22), float3(cx + 0.022, 12.90, -11.18),
                       K_STEEL, h);
            }
        }

        // ------------------------------------------------------------------
        // Moving heads
        // ------------------------------------------------------------------

        /// Base, yoke and barrel, all following the beam: the yoke pans so its
        /// arms straddle the head and the barrel tilts between them.
        static inline void addHeads(float3 ro, float3 rd, constant Data &d, thread Hit &h)
        {
            for (int i = 0; i < MOVERS; ++i) {
                float3 P = d.beam[i * 4].xyz;
                float3 toP = P - ro;
                float along = dot(toP, rd);
                if (along > h.t + 0.7) { continue; }
                if (dot(toP, toP) - along * along > 0.36) { continue; }

                float3 D = d.beam[i * 4 + 1].xyz;
                // Which way it is bolted on: up under a truss, down on the
                // deck, sideways into a tower.
                float3 M = i < 16 ? float3(0, 1, 0)
                         : i < 24 ? float3(0, -1, 0)
                         : float3(sign(P.x), 0, 0);
                float3 X = cross(D, M);
                float xl = length(X);
                X = xl > 0.02 ? X / xl : float3(M.y, M.x, 0.0).yxz;
                float3 Z = cross(X, M);
                float3 oc = -toP;

                float4 b = cylinderHit(ro, rd, P - D * 0.20, P + D * 0.24, 0.165);
                if (b.x > 0.0 && b.x < h.t) {
                    h.t = b.x; h.n = b.yzw; h.id = float(i);
                    h.q = ro + rd * b.x - P;
                    h.kind = dot(b.yzw, D) > 0.9 ? K_LENS : K_HEAD;
                }
                addObb(oc - (X * 0.205 + M * 0.13), rd, X, M, Z,
                       float3(0.028, 0.20, 0.075), K_HEAD, h);
                addObb(oc - (X * -0.205 + M * 0.13), rd, X, M, Z,
                       float3(0.028, 0.20, 0.075), K_HEAD, h);
                addObb(oc - M * 0.40, rd, X, M, Z,
                       float3(0.235, 0.085, 0.17), K_HEAD, h);
            }
        }

        // ------------------------------------------------------------------
        // The stage
        // ------------------------------------------------------------------

        /// Kept out of line on purpose. Folded into the surface pass along with
        /// the crowd and the shading, it made one function so large that the
        /// whole pass slowed down: 17.5 ms a frame at 4K, against 13.1.
        __attribute__((noinline))
        static void addStage(float3 ro, float3 rd, constant Data &d, thread Hit &h)
        {
            float3 inv = 1.0 / rd;
            if (rd.y < -1.0e-4) {
                h.t = -ro.y / rd.y; h.n = float3(0, 1, 0); h.kind = K_GROUND;
                h.q = ro + rd * h.t; h.id = 0.0;
            }
            addBox(ro, rd, float3(-11.0, 0.0, -19.0), float3(11.0, 2.2, -9.6), K_DECK, h);
            // Its front edge, an LED step standing clear of the subs.
            float was = h.t;
            addBox(ro, rd, float3(-11.0, 2.2, -9.74), float3(11.0, 2.31, -9.6), K_DECK, h);
            if (h.t < was) { h.id = 1.0; }
            addBox(ro, rd, float3(-8.6, 2.45, -17.3), float3(8.6, 11.3, -17.0), K_WALL, h);
            addBox(ro, rd, float3(-4.2, 2.2, -16.2), float3(4.2, 2.8, -13.0), K_RISER, h);
            addBox(ro, rd, float3(-1.75, 2.8, -14.1), float3(1.75, 3.84, -13.3), K_BOOTH, h);
            // Canopy over the lot.
            addBox(ro, rd, float3(-11.4, 13.75, -19.0), float3(11.4, 14.15, -9.7), K_ROOF, h);

            for (int i = 0; i < 2; ++i) {
                float s = i == 0 ? -1.0 : 1.0;
                float3 lo, hi;
                // Black drape masking the wings.
                lo = float3(min(s * 8.75, s * 11.0), 2.2, -17.6);
                hi = float3(max(s * 8.75, s * 11.0), 13.6, -17.2);
                addBox(ro, rd, lo, hi, K_CLOTH, h);
                // Side screens.
                lo = float3(min(s * 15.5, s * 20.7), 3.9, -13.0);
                hi = float3(max(s * 15.5, s * 20.7), 9.3, -12.7);
                addBox(ro, rd, lo, hi, K_IMAG, h);
            }
            // The arrays are a stage apart, so a ray can only reach one of them:
            // whichever side it is on by the time it gets that far.
            if (rd.z < 0.0) {
                float at = ro.x + rd.x * (-11.0 - ro.z) * inv.z;
                addPA(ro, rd, inv, at < 0.0 ? -1.0 : 1.0, h);
            }
            addGroundSubs(ro, rd, inv, h);
            // Every head lives between these heights, so most pixels skip all
            // thirty-two with one test.
            if (boxMaybe(ro, inv, float3(-10.6, 2.0, -16.3), float3(10.6, 12.5, -9.9), h.t)) {
                addHeads(ro, rd, d, h);
            }
        }

        // ------------------------------------------------------------------
        // Truss
        // ------------------------------------------------------------------

        /// Distance across a truss face to the nearest tube: two chords, a
        /// zigzag of bracing between them, and an upright at every bay.
        static inline float lattice(float a, float b, float hw, float r)
        {
            float bay = hw * 2.0;
            float chord = abs(abs(b) - hw) - r;
            float s = a / bay;
            float tri = abs(fract(s * 0.5) * 2.0 - 1.0) * 2.0 - 1.0;
            float brace = abs(b - tri * hw) * 0.7071 - r * 0.62;
            float upright = abs(fract(s + 0.5) - 0.5) * bay - r * 0.55;
            return min(chord, min(brace, upright));
        }

        /// Composites a box truss over whatever is behind it.
        ///
        /// Four faces, each a plane with the lattice drawn on it as coverage.
        /// You see the near faces, and the far ones through the gaps, which is
        /// the parallax that makes it read as a frame and not a printed strip.
        static inline void addTruss(float3 ro, float3 rd, float3 inv,
                                    float3 lo, float3 hi, int axis, float px, float tMax,
                                    float3 light, float3 toner,
                                    thread float3 &col, thread float &T, thread float &tFirst)
        {
            const float r = 0.030;
            if (T < 0.01 || !boxMaybe(ro, inv, lo - r, hi + r, tMax)) { return; }
            int P = (axis + 1) % 3, Q = (axis + 2) % 3;
            for (int f = 0; f < 4; ++f) {
                if (f == 2) { int s = P; P = Q; Q = s; }
                bool nearFace = (f & 1) == 0;
                bool useLo = (rd[P] > 0.0) == nearFace;
                float t = ((useLo ? lo[P] : hi[P]) - ro[P]) * inv[P];
                if (t <= 0.0 || t >= tMax) { continue; }
                float3 p = ro + rd * t;
                if (p[axis] < lo[axis] || p[axis] > hi[axis]) { continue; }
                float hw = 0.5 * (hi[Q] - lo[Q]);
                float b = p[Q] - 0.5 * (hi[Q] + lo[Q]);
                if (abs(b) > hw + r) { continue; }
                float dist = lattice(p[axis] - lo[axis], b, hw, r);
                float w = px * t;
                float cov = saturate(0.5 - dist / w);
                if (cov < 0.004) { continue; }
                // Tubes are round: bright along the middle, dark at the edge.
                float round_ = saturate(-dist / r);
                // Toners: small fixtures sitting inside the truss every few
                // metres, there purely to make the steel glow.
                float hot = 0.22 + 1.6 * pow(0.5 + 0.5 * cos(p[axis] * 2.1), 6.0);
                float3 c = (light + toner * hot) * (0.30 + 0.70 * round_)
                         * (nearFace ? 1.0 : 0.5);
                col += c * cov * T;
                T *= 1.0 - cov;
                if (T < 0.5) { tFirst = min(tFirst, t); }
            }
        }
        """
    }

    // MARK: - Screens

    private static var screenShader: String {
        """
        /// One look for the screens, in linear light. `uv` is 0…1 with y up.
        static inline float3 screenLook(int mode, float2 uv, constant Data &d)
        {
            float t = d.camPos.w;
            float bass = d.audio.y, treble = d.audio.w;
            float beat = d.timing.z, beatN = d.timing.w;
            float3 A = d.colA.xyz, B = d.colB.xyz;
            float2 p = (uv - 0.5) * float2(1.94, 1.0);

            if (mode == 0) {
                // Spectrum, mirrored about the centre and built of blocks.
                float m = abs(uv.x - 0.5) * 2.0 * 26.0;
                float v = specAt(d, (floor(m) + 0.5) / 26.0);
                float row = uv.y * 30.0;
                float2 c = abs(fract(float2(m, row)) - 0.5);
                float block = step(c.x, 0.40) * step(c.y, 0.36);
                float on = step(floor(row) + 0.5, v * 30.0);
                float cap = step(abs(floor(row) - floor(v * 30.0)), 0.1) * step(0.02, v);
                return block * (on * mix(A, B, uv.y * 1.3) * (0.5 + uv.y * 1.2)
                                + cap * float3(1.2));
            }
            if (mode == 1) {
                // Down a hexagonal tunnel, lit in rings by the beat.
                float a = t * 0.12;
                float2 q = float2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a));
                q = abs(q);
                float r = max(q.x * 0.866 + q.y * 0.5, q.y) + 1.0e-3;
                float z = 0.55 / r + t * 1.4;
                float ring = fract(z);
                float line = smoothstep(0.62, 0.80, ring) * smoothstep(1.0, 0.92, ring);
                float odd = fract(floor(z) * 0.5) * 2.0;
                float fade = smoothstep(0.02, 0.35, r);
                float hit = exp(-abs(r - beat * 0.9) * 7.0) * (1.0 - beat);
                return (line * mix(A, B, odd) * (0.7 + bass) + hit * B * 0.55)
                     * fade * 1.1;
            }
            if (mode == 2) {
                // A stack of traces, each a delayed copy of the one in front.
                float3 c = float3(0.0);
                float m = abs(uv.x - 0.5) * 2.0;
                float env = 1.0 - m * m;
                for (int k = 0; k < 7; ++k) {
                    float f = float(k) / 6.0;
                    float v = specAt(d, fract(m * 0.9 + f * 0.13));
                    float w = sin(uv.x * (9.0 + f * 5.0) + t * (1.4 - f)) * 0.03;
                    float y = 0.20 + f * 0.52 + (v * 0.26 + w * (0.3 + bass)) * env;
                    float dist = abs(uv.y - y);
                    c += mix(A, B, f) * (0.0035 / (dist + 0.0035) * 0.8
                                         + exp(-dist * 26.0) * 0.12)
                       * (0.35 + v * 1.4 + treble * 0.3);
                }
                return c;
            }
            if (mode == 3) {
                // Liquid colour, folded through itself.
                float2 q = p * 2.2;
                for (int k = 1; k < 5; ++k) {
                    float f = float(k);
                    q += float2(sin(q.y * 1.3 + t * 0.55 + f * 1.7),
                                cos(q.x * 1.1 - t * 0.45 + f * 2.3)) * 0.62;
                }
                float g = 0.5 + 0.5 * sin(q.x + q.y);
                float vein = pow(1.0 - abs(sin(q.x * 1.5 - q.y)), 5.0);
                return (mix(A, B, smoothstep(0.25, 0.75, g)) * (0.10 + 0.55 * g * g)
                        + vein * mix(B, float3(1.0), 0.20) * 0.55) * (0.25 + bass * 0.75);
            }
            if (mode == 4) {
                // A sun with the spectrum for a corona.
                float r = length(p);
                float a = abs(atan2(p.x, p.y)) / M_PI_F;
                float v = specAt(d, a);
                float R = 0.20 + bass * 0.045;
                float disc = smoothstep(R, R - 0.008, r);
                float slats = step(0.28, fract(p.y * 22.0 - t * 0.7)) + step(0.02, p.y);
                float spokes = step(abs(fract(a * 44.0) - 0.5), 0.30);
                float ray = spokes * step(R + 0.022, r) * step(r, R + 0.03 + v * 0.30);
                float halo = exp(-max(r - R, 0.0) * 6.0) * (0.18 + bass * 0.4);
                return disc * saturate(slats) * mix(B * 0.8, A * 0.8, saturate(uv.y * 2.6 - 0.8))
                     + ray * mix(B, float3(1.0), 0.12) + halo * A * 0.7;
            }
            // Triangles thrown on and off by the beat.
            float2 g = float2(uv.x * 14.0, uv.y * 7.0);
            float2 cell = floor(g), f = fract(g);
            float flip = fract((cell.x + cell.y) * 0.5) > 0.25 ? f.x : 1.0 - f.x;
            float tri = step(flip, f.y);
            float edge = min(abs(flip - f.y) * 0.7, min(min(f.x, 1.0 - f.x),
                                                         min(f.y, 1.0 - f.y)));
            float h = hash2(float2(cell.x * 2.0 + tri, cell.y + beatN * 17.0));
            float on = step(0.60, h) * (1.0 - beat * 0.75);
            float3 c = h > 0.92 ? float3(1.1) : (h > 0.76 ? B : A);
            return (on * c * 1.2 + 0.025 * A) * smoothstep(0.0, 0.05, edge);
        }

        /// The LED wall as an object: what it is showing, on what hardware.
        ///
        /// `foot` is how many metres one screen pixel covers. The emitter grid
        /// is only drawn while it can be resolved and fades to its average
        /// beyond that, because a grid finer than the pixels sampling it turns
        /// to moire, on a real camera exactly as much as here.
        static inline float3 ledScreen(float2 pos, float2 size, float foot, constant Data &d)
        {
            const float pitch = 0.075;
            float2 snapped = (floor(pos / pitch) + 0.5) * pitch;
            float sharp = smoothstep(0.60, 0.25, foot / pitch);
            float2 uv = mix(pos, snapped, sharp) / size;

            float3 c = float3(0.0);
            float m = d.wall.z;
            if (m < 0.995) { c += screenLook(int(d.wall.x + 0.5), uv, d) * (1.0 - m); }
            c += screenLook(int(d.wall.y + 0.5), uv, d) * m;

            float2 cell = fract(pos / pitch) - 0.5;
            float dot_ = smoothstep(0.46, 0.26, length(cell));
            c *= mix(1.0, dot_ * 2.1, sharp);

            // Built from half-metre panels, never perfectly matched, with a
            // hairline where they butt together.
            float2 panel = pos / 0.6;
            c *= 0.93 + 0.14 * hash2(floor(panel) + 41.0);
            float2 e = min(fract(panel), 1.0 - fract(panel)) * 0.6;
            c *= 1.0 - 0.30 * smoothstep(0.010 + foot, 0.0, min(e.x, e.y));

            return c * d.wall.w * (1.0 + d.show.y * 0.35);
        }
        """
    }

    // MARK: - Crowd

    private static var crowdShader: String {
        """
        // ------------------------------------------------------------------
        // Casting: two dozen people, sculpted in 3D once a frame
        // ------------------------------------------------------------------
        //
        // The field holds hundreds, many deep in every pixel, so nobody out
        // there can afford to be modelled. These can. `msPeople` marches each of
        // them into a cell of one sheet as a surface direction, a coverage and a
        // material, and the crowd is that sheet placed over and over: mirrored,
        // rescaled, on its own time, in its own clothes. Lit where it stands, not
        // where it was drawn, so no two copies read as the same person.

        constant int CAST_X = 8, CAST_Y = 3;
        constant int CLOSE_UPS = 12;       // drawn from higher up, for the near rows
        constant int DJ = 23;
        // From the small of the back to the reach of a raised hand. Lower than
        // that is lost behind the next row.
        constant float2 CELL_LO = float2(-0.50, 0.95);
        constant float2 CELL_HI = float2(0.50, 2.20);

        // Hair and hats: 0 crop, 1 long, 2 ponytail, 3 bun, 4 curls, 5 cap,
        // 6 cap backwards, 7 beanie, 8 bob.
        constant int HAIR[24] = { 1, 0, 6, 2, 4, 0, 3, 8, 7, 0, 1, 0,
                                  0, 1, 5, 8, 2, 0, 1, 4, 3, 7, 0, 0 };
        // 0 tee, 1 tank, 2 hoodie, 3 tee and backpack, 4 loose shirt, 5 crop top.
        constant int TOP[24]  = { 1, 0, 0, 3, 0, 4, 5, 2, 0, 0, 0, 1,
                                  0, 1, 0, 0, 5, 3, 0, 4, 1, 2, 0, 0 };
        // 0 dancing low, 1 both hands up, 2 fist, 3 filming, 4 waving,
        // 5 clapping, 6 a drink, 8 behind the decks.
        constant int POSE[24] = { 0, 0, 2, 4, 3, 6, 1, 0, 0, 1, 5, 0,
                                  2, 1, 0, 0, 4, 5, 3, 1, 0, 6, 0, 8 };
        // Half the shoulder width. Hips and waist follow from it.
        constant float WIDE[24] = { 0.166, 0.200, 0.206, 0.168, 0.192, 0.202, 0.164, 0.186,
                                    0.198, 0.208, 0.168, 0.204, 0.204, 0.166, 0.198, 0.178,
                                    0.164, 0.202, 0.170, 0.194, 0.166, 0.200, 0.196, 0.200 };

        static inline float smin(float a, float b, float k)
        {
            float h = max(k - abs(a - b), 0.0) / k;
            return min(a, b) - h * h * k * 0.25;
        }
        static inline float sdBall(float3 p, float3 r)
        {
            float k0 = length(p / r);
            return k0 * (k0 - 1.0) / max(length(p / (r * r)), 1.0e-4);
        }
        /// A limb: a capsule that tapers.
        static inline float sdLimb(float3 p, float3 a, float3 b, float ra, float rb)
        {
            float3 pa = p - a, ba = b - a;
            float h = saturate(dot(pa, ba) / dot(ba, ba));
            return length(pa - ba * h) - mix(ra, rb, h);
        }
        static inline float2 turn(float2 v, float a)
        {
            float s = sin(a), c = cos(a);
            return float2(c * v.x - s * v.y, s * v.x + c * v.y);
        }

        struct Figure {
            int hair, top;
            float wide, waist, hip;
            float yaw, headYaw, nod, sway;
            float3 S[2], E[2], H[2];   // shoulder, elbow, wrist, right then left
            float2 open;               // hand open, or a fist
            bool phone, cup, decks;
        };

        /// Works out where one of them is right now.
        ///
        /// Everything moves on the beat, a little early or late. `up` brings each
        /// person's arms up at their own point in the build, so hands rise across
        /// a field and not all at once.
        static inline Figure figure(int id, constant Data &d)
        {
            Figure f;
            f.hair = HAIR[id]; f.top = TOP[id];
            f.wide = WIDE[id];
            bool narrow = f.wide < 0.18;
            f.waist = f.wide * (narrow ? 0.66 : 0.76);
            f.hip = f.wide * (narrow ? 0.97 : 0.82);
            float r1 = hash2(float2(id, 3.0)), r2 = hash2(float2(id, 11.0));
            float r3 = hash2(float2(id, 29.0));
            float life = 0.25 + 0.75 * saturate(d.show.x * 1.4);
            float g = d.extra.y + (r1 - 0.5) * 0.22;
            const float PI = 3.14159265;
            float half_ = sin(g * PI), slow = sin(g * PI * 0.5 + r2 * 6.28);
            float hit = pow(0.5 + 0.5 * cos(g * 2.0 * PI), 2.0);

            f.yaw = (r2 - 0.5) * 0.9 + slow * 0.10 * life;
            f.headYaw = (r3 - 0.5) * 0.9 - f.yaw * 0.5;
            f.nod = 0.05 + 0.16 * hit * life;
            f.sway = half_ * 0.030 * life;
            f.open = float2(1.0);
            f.phone = f.cup = f.decks = false;

            int pose = POSE[id];
            float up = smoothstep(r3 * 0.55, r3 * 0.55 + 0.30, d.extra.x);
            float3 low = float3(0.215 + 0.02 * half_, 1.06 + 0.05 * hit * life, -0.23);
            float3 lowL = float3(0.225 - 0.02 * half_, 1.03 + 0.04 * hit * life, -0.19);
            float3 a = low, b = lowL;                // where each hand wants to be
            float ua = up, ub = up;
            if (pose == 0) {
                ua = ub = 0.0;
            } else if (pose == 1) {
                a = float3(0.31 + 0.05 * half_, 1.94 - 0.05 * hit, -0.13);
                b = float3(0.29 - 0.05 * half_, 1.90 - 0.05 * hit, -0.17);
            } else if (pose == 2) {
                a = float3(0.22, 1.74 + 0.16 * hit, -0.22 + 0.08 * hit); ub = 0.0;
                f.open.x = 0.0;
            } else if (pose == 3) {
                a = float3(0.108, 1.770, -0.30); b = float3(0.104, 1.762, -0.30);
                ua = ub = smoothstep(0.02, 0.25, d.extra.x + d.show.x * 0.3);
                f.phone = ua > 0.6; f.open = float2(0.0);
            } else if (pose == 4) {
                a = float3(0.26 + 0.13 * half_, 1.93, -0.12); ub = 0.0;
            } else if (pose == 5) {
                float c = abs(half_);
                a = float3(0.045 + 0.11 * c, 1.86, -0.14); b = a;
            } else if (pose == 6) {
                a = float3(0.21, 1.43 + 0.03 * slow, -0.28); ua = 1.0; ub = 0.0;
                f.open.x = 0.0; f.cup = true;
            } else {
                a = float3(0.24 + 0.05 * half_, 1.90 - 0.06 * hit, -0.12);
                low = float3(0.20 + 0.03 * slow, 1.04, -0.34);
                b = lowL = float3(0.16, 1.04, -0.35);
                ua = d.show.y; f.decks = true;
                f.yaw = 3.14159 + 0.12 * slow; f.headYaw = 0.12 * slow; f.nod = 0.30 + 0.12 * hit;
            }
            for (int i = 0; i < 2; ++i) {
                float side = i == 0 ? 1.0 : -1.0;
                float3 flip = float3(side, 1.0, 1.0);
                float u = i == 0 ? ua : ub;
                // Up past the front of the body, not straight through it.
                float3 to = mix(i == 0 ? low : lowL, i == 0 ? a : b, u)
                          + float3(0.06, 0.0, -0.16) * u * (1.0 - u) * 2.0;
                float3 S = float3(f.wide * 0.93, 1.388 + 0.045 * u * step(1.6, a.y), 0.0);
                const float A = 0.285, B = 0.255;
                float3 v = to - S;
                float L = clamp(length(v), 0.08, A + B - 0.012);
                v = normalize(v);
                float x = (A * A - B * B + L * L) / (2.0 * L);
                float h = sqrt(max(A * A - x * x, 0.0));
                float3 pole = mix(float3(0.7, -0.6, 0.55), float3(1.0, 0.0, -0.1), u);
                // Holding something means elbows down, not out.
                if (f.phone || f.cup) { pole = float3(0.55, -0.85, 0.0); }
                pole = normalize(pole - v * dot(pole, v));
                f.S[i] = S * flip;
                f.E[i] = (S + v * x + pole * h) * flip;
                f.H[i] = (S + v * L) * flip;
            }
            return f;
        }

        /// A hand on the end of a forearm. Four fingers for the price of one, by
        /// folding space between them.
        static inline float sdHand(float3 p, float3 E, float3 H, float open, float side)
        {
            float3 v = p - H;
            float far = length(v);
            if (far > 0.26) { return far - 0.20; }
            float3 F = normalize(H - E);
            float3 X = normalize(cross(F, float3(0.15 * side, 0.1, 1.0)));
            float3 Z = cross(X, F);
            float3 q = float3(dot(v, X) * -side, dot(v, F), dot(v, Z));
            if (open < 0.5) {
                // Closed: the back of the hand, four knuckles, a thumb across.
                float i = clamp(floor(q.x / 0.0195), -2.0, 1.0) + 0.5;
                float3 k = float3(q.x - i * 0.0195, q.y, abs(q.z));
                float back = sdBall(q - float3(0, 0.040, 0), float3(0.039, 0.044, 0.027));
                float curl = sdLimb(k, float3(0, 0.048, 0.021), float3(0, 0.074, 0.006), 0.0125, 0.0125);
                float thumb = sdLimb(q, float3(0.036, 0.022, -0.012), float3(0.022, 0.062, -0.034), 0.013, 0.011);
                return smin(smin(back, curl, 0.012), thumb, 0.010);
            }
            float palm = sdBall(q - float3(0.0, 0.048, 0.0), float3(0.043, 0.056, 0.020));
            float splay = 1.0 + saturate(q.y - 0.07) * 4.0;
            float i = clamp(floor(q.x / (0.021 * splay)), -2.0, 1.0) + 0.5;
            float3 k = float3(q.x - i * 0.021 * splay, q.y, q.z);
            float fingers = sdLimb(k, float3(0, 0.080, 0),
                                   float3(0, 0.172 - 0.010 * i * i, -0.012), 0.0115, 0.0080);
            float thumb = sdLimb(q, float3(0.026, 0.025, 0.0), float3(0.070, 0.088, -0.010),
                                 0.015, 0.0095);
            return smin(smin(palm, fingers, 0.018), thumb, 0.016);
        }

        // What a point on somebody is made of. In this order so that blending
        // from one to the next never passes through something it is not.
        constant float M_GEAR = -2.0, M_HAIR = -1.0, M_CLOTH = 0.0, M_SKIN = 1.0,
                       M_PHONE = 2.0;

        static inline void nearer(thread float2 &r, float d, float m)
        {
            if (d < r.x) { r = float2(d, m); }
        }

        /// Distance to one person, and what they are made of there. They face
        /// away from us, down -z. Metres, standing at the origin.
        __attribute__((noinline))
        static float2 sdPerson(float3 p, thread const Figure &f)
        {
            p.x -= f.sway * smoothstep(0.7, 1.7, p.y);
            float3 q = p;
            q.xz = turn(q.xz, f.yaw);
            float ax = abs(q.x);
            float3 m = float3(ax, q.y, q.z);

            // Trunk: ribcage, waist and hips run together, with a yoke of
            // shoulder across the top and muscle sloping up into the neck.
            float body = sdBall(q - float3(0, 1.235, 0.0), float3(f.wide * 0.88, 0.235, 0.118));
            body = smin(body, sdBall(q - float3(0, 1.06, 0.0), float3(f.waist, 0.26, 0.098)), 0.07);
            body = smin(body, sdBall(q - float3(0, 0.90, 0.005), float3(f.hip, 0.20, 0.130)), 0.09);
            body = smin(body, sdLimb(m, float3(0, 1.392, 0.004),
                                     float3(f.wide * 0.84, 1.378, 0.0), 0.062, 0.054), 0.08);
            body = smin(body, sdLimb(m, float3(0.02, 1.480, 0.0),
                                     float3(f.wide * 0.62, 1.415, 0.004), 0.040, 0.040), 0.05);
            bool bare = f.top == 1 || f.top == 5;
            float cloth = f.top == 2 || f.top == 4 ? body - 0.014 : body - 0.004;
            float skin = sdLimb(q, float3(0, 1.40, 0.0), float3(0, 1.57, -0.018), 0.058, 0.050);

            for (int i = 0; i < 2; ++i) {
                float3 S = f.S[i], E = f.E[i], H = f.H[i];
                float arm = min(sdLimb(q, S, E, 0.047, 0.037), sdLimb(q, E, H, 0.038, 0.025));
                if (bare) {
                    // Bare shoulder: the arm grows out of the body.
                    cloth = smin(cloth, arm, 0.045);
                } else {
                    bool sleeved = f.top == 2;
                    float r = sleeved || f.top == 4 ? 0.066 : 0.060;
                    float3 cuff = mix(S, E, sleeved ? 1.0 : f.top == 4 ? 0.95 : 0.66);
                    cloth = smin(cloth, sdLimb(q, S, cuff, 0.058, r), 0.050);
                    if (sleeved) { cloth = smin(cloth, sdLimb(q, E, H, r, 0.042), 0.03); }
                    skin = min(skin, arm);
                }
                skin = smin(skin, sdHand(q, E, H, f.open[i], i == 0 ? 1.0 : -1.0), 0.02);
            }

            float2 r = float2(cloth, M_CLOTH);
            if (bare) {
                // One surface, two materials: where the fabric stops, as a
                // distance along it so the edge comes out smooth.
                float strap = max(abs(ax - 0.092 + (q.y - 1.40) * 0.12) - 0.019, 1.30 - q.y);
                float back = f.top == 1 ? q.y - 1.352 + 2.2 * max(ax - 0.095, 0.0)
                                        : max(q.y - 1.322, 1.215 - q.y);
                float fabric = max(min(min(strap, back), f.top == 1 ? 9.0 : q.y - 0.99),
                                   ax - f.wide);
                r.y = smoothstep(-0.003, 0.003, fabric);
            }
            nearer(r, skin, M_SKIN);

            // Head, turning and nodding on the neck.
            float3 h = q - float3(0, 1.525, -0.005);
            float aside = length(h - float3(0, 0.02, 0.0)) - 0.32;
            if (aside > 0.10 && !f.decks) { nearer(r, aside, M_HAIR); }
            else {
            h.xz = turn(h.xz, f.headYaw);
            h.zy = turn(h.zy, -f.nod);
            float hx = abs(h.x);
            float3 hm = float3(hx, h.y, h.z);
            float skull = sdBall(h - float3(0, 0.125, 0.006), float3(0.074, 0.094, 0.093));
            skull = smin(skull, sdBall(h - float3(0, 0.055, -0.042), float3(0.056, 0.066, 0.056)), 0.05);
            skull = min(skull, sdBall(hm - float3(0.077, 0.098, 0.004), float3(0.012, 0.030, 0.019)));
            nearer(r, skull, M_SKIN);

            int style = f.hair;
            float3 crown = h - float3(0, 0.137, 0.012);
            // A close crop: a cap of hair with a hairline at the nape and ears.
            float crop = max(sdBall(crown, float3(0.082, 0.098, 0.100)),
                             0.055 - h.y - max(h.z, 0.0) * 0.35 + max(-h.z, 0.0) * 1.3);
            float hair = crop;
            if (style == 1) {
                // Falls over the shoulders, in locks, and ends unevenly.
                float lock_ = sin(h.x * 74.0 + sin(h.y * 13.0 + h.x * 9.0) * 1.3);
                float fall = saturate((0.12 - h.y) * 4.0);
                hair = smin(sdBall(crown, float3(0.088, 0.104, 0.106)),
                            sdBall(h - float3(0.0, -0.040 + 0.012 * lock_, 0.050),
                                   float3(0.106, 0.205, 0.050)), 0.07)
                     - lock_ * 0.0050 * fall;
            } else if (style == 2) {
                float swing = f.sway * 1.6;
                hair = min(crop, sdLimb(h, float3(0, 0.170, 0.104), float3(-swing, 0.110, 0.148), 0.020, 0.032));
                hair = smin(hair, sdLimb(h, float3(-swing, 0.110, 0.148),
                                         float3(-swing * 3.0, -0.090, 0.122), 0.033, 0.012), 0.03);
            } else if (style == 3) {
                hair = smin(crop, sdBall(h - float3(0, 0.232, 0.050), float3(0.046, 0.042, 0.046)), 0.014);
            } else if (style == 4) {
                float3 k = h * 62.0;
                hair = sdBall(h - float3(0, 0.140, 0.020), float3(0.122, 0.124, 0.122))
                     + 0.0055 * sin(k.x) * sin(k.y) * sin(k.z);
            } else if (style == 8) {
                hair = smin(sdBall(crown, float3(0.092, 0.102, 0.104)),
                            sdBall(h - float3(0, 0.045, 0.030), float3(0.098, 0.090, 0.082)), 0.05);
            }
            nearer(r, hair, M_HAIR);

            if (style == 5 || style == 6) {
                float dir = style == 5 ? -1.0 : 1.0;
                float cap = max(sdBall(h - float3(0, 0.140, 0.006), float3(0.090, 0.104, 0.104)),
                                0.140 - h.y);
                float3 b = h - float3(0, 0.140 - 0.012, dir * 0.115);
                float brim = max(length(b.xz * float2(1.0, 0.92)) - 0.078,
                                 abs(b.y + b.x * b.x * 2.2) - 0.0045);
                nearer(r, min(cap, brim), M_GEAR);
            } else if (style == 7) {
                nearer(r, max(sdBall(h - float3(0, 0.148, 0.012), float3(0.092, 0.112, 0.108)),
                              0.110 - h.y), M_GEAR);
            }
            if (f.decks) {
                nearer(r, sdBall(hm - float3(0.088, 0.100, 0.0), float3(0.022, 0.042, 0.038)), M_GEAR);
                float band = length(float2(length(h.xy - float2(0, 0.115)) - 0.104, h.z)) - 0.010;
                nearer(r, max(band, 0.115 - h.y), M_GEAR);
            }
            }

            if (f.top == 2) {
                // The hood, lying on the back of the neck.
                nearer(r, smin(cloth, sdBall(q - float3(0, 1.440, 0.080),
                                             float3(0.118, 0.078, 0.056)), 0.035), M_CLOTH);
            } else if (f.top == 3) {
                float3 b = abs(q - float3(0, 1.225, 0.150)) - float3(0.092, 0.150, 0.034);
                nearer(r, length(max(b, 0.0)) + min(max(b.x, max(b.y, b.z)), 0.0) - 0.030, M_GEAR);
                nearer(r, max(max(body - 0.014, abs(ax - 0.100) - 0.017), 1.30 - q.y), M_GEAR);
            }
            if (f.phone) {
                float3 c = q - float3(0, 1.862, -0.315);
                float3 b = abs(c) - float3(0.080, 0.039, 0.004);
                float d_ = length(max(b, 0.0)) + min(max(b.x, max(b.y, b.z)), 0.0) - 0.003;
                nearer(r, d_, c.z > 0.003 && b.x < -0.004 && b.y < -0.004 ? M_PHONE : M_GEAR);
            }
            if (f.cup) {
                float3 c = q - f.H[0] - float3(-0.01, 0.075, -0.02);
                nearer(r, max(length(c.xz) - 0.038 - c.y * 0.10, abs(c.y) - 0.062), M_GEAR);
            }
            return r;
        }

        /// The sheet. Direction the surface faces in x and y, coverage, material,
        /// all multiplied by coverage so that it filters cleanly.
        fragment float4 msPeople(VSOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]],
                                 constant Data &d [[buffer(1)]])
        {
            float2 g = in.uv * float2(CAST_X, CAST_Y);
            int id = int(g.y) * CAST_X + int(g.x);
            float2 at = fract(g);
            float2 xy = float2(mix(CELL_LO.x, CELL_HI.x, at.x), mix(CELL_HI.y, CELL_LO.y, at.y));
            float texel = (CELL_HI.x - CELL_LO.x) * fwidth(g.x);
            if (abs(xy.x) > 0.5 - texel * 2.0) { return float4(0.0); }

            Figure f = figure(id, d);
            // Looking slightly down on them, more so on the ones close by.
            float tilt = id < CLOSE_UPS ? 0.20 : 0.075;
            float3 rd = float3(0.0, -sin(tilt), -cos(tilt));
            float3 ro = float3(xy, 0.0) - rd * 0.42;

            // Two thirds of a cell is empty. Ask a stick figure first, so that
            // only pixels near the person pay for the person.
            float2 lean = float2(f.sway * smoothstep(0.7, 1.7, xy.y), 0.0);
            float2 o2 = xy - lean;
            float near = min(length(max(abs(o2 - float2(0, 1.10)) - float2(f.wide * 0.9, 0.36), 0.0)) - 0.09,
                             length(max(abs(o2 - float2(0, 1.60)) - float2(0.05, 0.13), 0.0)) - 0.14);
            for (int i = 0; i < 2; ++i) {
                float3 a = f.S[i], b = f.E[i], w = f.H[i];
                float3 tip = w + normalize(w - b) * 0.12;
                a.xz = turn(a.xz, -f.yaw); b.xz = turn(b.xz, -f.yaw);
                w.xz = turn(w.xz, -f.yaw); tip.xz = turn(tip.xz, -f.yaw);
                // Seen along the ray: what is further forward sits higher.
                float3 A = float3(a.x, a.y - a.z * tan(tilt), 0), B = float3(b.x, b.y - b.z * tan(tilt), 0);
                float3 W = float3(w.x, w.y - w.z * tan(tilt), 0), Q = float3(tip.x, tip.y - tip.z * tan(tilt), 0);
                float3 P0 = float3(o2, 0);
                near = min(near, min(sdLimb(P0, A, B, 0.085, 0.080), sdLimb(P0, B, W, 0.080, 0.075)));
                near = min(near, sdLimb(P0, W, Q, 0.085, 0.085) - (f.phone || f.cup ? 0.08 : 0.0));
            }
            if (near > 0.0) { return float4(0.0); }

            float t = 0.0, closest = 1.0, tc = 0.0, m = 0.0;
            bool hit = false;
            for (int i = 0; i < 26; ++i) {
                float2 r = sdPerson(ro + rd * t, f);
                float s = r.x;
                if (s < closest) { closest = s; tc = t; m = r.y; }
                if (s < texel * 0.45) { hit = true; break; }
                t += s * 0.95;
                if (t > 0.95) { break; }
            }
            float cov = hit ? 1.0 : saturate(1.0 - closest / (texel * 1.1));
            if (cov <= 0.0) { return float4(0.0); }

            float3 p = ro + rd * tc;
            const float2 e = float2(0.003, 0.0);
            float3 n = normalize(float3(sdPerson(p + e.xyy, f).x, sdPerson(p + e.yxy, f).x,
                                        sdPerson(p + e.yyx, f).x) - closest);
            // Folds in the cloth, pulling from the shoulders and gathering at
            // the waist, and strands in the hair.
            float s0 = float(id) * 17.0;
            if (abs(m) < 0.5) {
                float3 k = float3(p.x * 11.0 + p.y * 5.0, p.y * 9.0 - abs(p.x) * 12.0, s0);
                float a0 = vnoise(k), ax_ = vnoise(k + float3(0.35, 0, 0)), ay = vnoise(k + float3(0, 0.35, 0));
                n = normalize(n + float3(a0 - ax_, a0 - ay, 0.0) * 1.15);
            } else if (m == M_HAIR) {
                float a0 = vnoise(float3(p.x * 150.0, p.y * 9.0, s0)) - 0.5;
                n = normalize(n + float3(a0 * 0.85, a0 * 0.30, 0.0));
            }
            return float4(n.xy, 1.0, m) * cov;
        }

        /// One person, sampled where a ray crosses the plane they stand on.
        /// `q` is in their own metres. Coverage comes back in z.
        static inline float4 castAt(texture2d<float> cast, int id, float2 q)
        {
            if (abs(q.x) >= 0.497 || q.y > CELL_HI.y - 0.003) { return float4(0.0); }
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            // Below the sheet there is only more of the same person, and no
            // light: nobody sees the ground through a festival crowd.
            float2 at = float2(q.x - CELL_LO.x, (CELL_HI.y - max(q.y, CELL_LO.y + 0.006))
                                              / (CELL_HI.y - CELL_LO.y));
            float2 cell = float2(id % CAST_X, id / CAST_X);
            float4 c = cast.sample(s, (cell + at) / float2(CAST_X, CAST_Y), level(0.0));
            if (c.z < 0.004) { return float4(0.0); }
            return float4(c.xy / c.z, saturate(c.z), c.w / c.z);
        }
        """
    }

    // MARK: - Surfaces

    private static var surfaceShader: String {
        """
        /// What the rig puts on a point: every head whose cone it falls inside.
        ///
        /// Told which heads could possibly matter. The trusses hang below the
        /// roof and never light it, the deck units never light the deck, and
        /// asking anyway was the single largest cost in the scene.
        static inline float3 rigLight(float3 p, float3 n, int from, int to,
                                      constant Data &d)
        {
            float3 e = float3(0.0);
            for (int i = from; i < to; ++i) {
                float4 p0 = d.beam[i * 4];
                if (p0.w < 0.01) { continue; }
                float4 p1 = d.beam[i * 4 + 1];
                float R;
                float q = coneAt(p, p0, p1, 0.10, R);
                if (q > 1.15) { continue; }
                float lam = saturate(-dot(n, p1.xyz));
                e += d.beam[i * 4 + 2].xyz * (p0.w * lam * smoothstep(1.15, 0.45, q) / (R * R + 0.10));
            }
            return e * 1.5;
        }

        /// Everything that is not a moving head: the screen as a big soft
        /// source behind the stage, uplighters on the PA, blinders and strobes
        /// overhead, and light coming back off the haze and the field.
        static inline float3 roomLight(float3 p, float3 n, constant Data &d)
        {
            float3 e = float3(0.0);
            float3 toWall = float3(clamp(p.x, -7.0, 7.0), clamp(p.y, 3.0, 11.0), -17.0) - p;
            float w2 = dot(toWall, toWall);
            e += d.glow.xyz * 9.0 * saturate(dot(n, toWall) / sqrt(w2 + 0.01) * 0.85 + 0.15)
               / (1.0 + w2 * 0.022);

            // Ground uplighters washing the towers and the PA in the second
            // colour. Every big stage does this, and it is why you can see the
            // speakers at all.
            float side = p.x > 0.0 ? 1.0 : -1.0;
            float3 up = float3(side * 12.6, 0.6, -6.4) - p;
            float u2 = dot(up, up);
            float level = 0.10 + d.audio.x * 0.55 + d.timing.x * 0.35;
            e += (d.colB.xyz + 0.10) * level * 13.0 * saturate(dot(n, up) / sqrt(u2))
               / (1.0 + u2 * 0.10) * smoothstep(8.5, 11.0, abs(p.x))
               * (p.z > -9.5 ? 0.12 : 1.0);
            // The pit has its own low wash, even from end to end, on the row of
            // subs along the foot of the stage.
            if (p.z > -9.5 && p.y < 2.8) {
                e += (d.colB.xyz * 0.7 + d.colA.xyz * 0.3 + 0.12) * level * 1.35
                   * saturate(n.z * 0.9 + 0.1) * (0.45 + 0.25 * p.y);
            }

            // Front truss: tungsten and strobe, landing on whatever faces it.
            float3 over = float3(clamp(p.x, -8.0, 8.0), 12.2, -10.0) - p;
            float o2 = dot(over, over);
            e += (float3(1.0, 0.55, 0.22) * d.show.w * 5.0
                  + float3(0.8, 0.9, 1.0) * d.show.z * 2.0)
               * saturate(dot(n, over) / sqrt(o2 + 0.01) * 0.8 + 0.2) / (1.0 + o2 * 0.03);

            // Bounce. Mostly from above and in front.
            float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
            e += (mixed * (0.03 + d.show.x * 0.16) + float3(0.012, 0.016, 0.028))
               * (0.6 + 0.25 * n.y + 0.25 * n.z);
            return e;
        }

        /// Black cloth-backed grille. Nothing shows through it, which is the
        /// point: you cannot see a driver in one of these from any seat in the
        /// field. Only a fine vertical weave, up close, and a dull sheen.
        static inline float grille(float2 q, float foot)
        {
            const float pitch = 0.010;
            float weave = 0.5 + 0.5 * cos(q.x / pitch * 6.2832);
            return mix(1.0, 0.70 + 0.60 * weave, smoothstep(0.6, 0.2, foot / pitch));
        }

        // The three materials every one of these boxes is made of: grille,
        // textured grey-black paint, and rigging steel.
        constant float3 MESH = float3(0.0125, 0.0125, 0.0135);
        constant float3 PAINT = float3(0.066, 0.067, 0.071);
        constant float3 STEEL = float3(0.105, 0.107, 0.112);

        /// 1 inside a rounded rectangle, softened to the pixel.
        static inline float inside(float2 q, float2 half2, float r, float foot)
        {
            float2 k = abs(q) - half2 + r;
            float l = length(max(k, 0.0)) + min(max(k.x, k.y), 0.0) - r;
            return smoothstep(foot, -foot, l);
        }

        /// The front every one of them shares: a thin painted frame round two
        /// grilles, with a bare moulding between. `f` from the box centre.
        static inline float3 frontFace(float2 f, float2 half2, float slot, float foot)
        {
            float soft = max(foot, 0.0015);
            float ax = abs(f.x);
            float mid = 0.5 * (slot + half2.x);
            float2 wing = float2(ax - mid, f.y);
            float2 size = float2(0.5 * (half2.x - slot) - 0.014, half2.y - 0.026);
            float mesh = inside(wing, size, 0.006, soft);
            float3 c = mix(PAINT, MESH * grille(f, foot), mesh);
            // The grille sits just below its frame.
            c *= 1.0 - 0.55 * mesh * smoothstep(0.016 + foot, 0.0, size.y - f.y);
            // The moulding falls away into the box, darkest down its middle.
            float s = ax / slot;
            float hollow = smoothstep(1.0, 0.86, s);
            c = mix(c, PAINT * (0.22 + 0.78 * s * s), hollow);
            // The gap to the next box.
            float edge = min(half2.y - abs(f.y), half2.x - ax);
            return c * (0.10 + 0.90 * smoothstep(0.0, 0.007 + foot * 0.7, edge));
        }

        static inline float3 shadeCabinet(thread const Hit &h, float3 e, float3 rd,
                                          float foot)
        {
            // q.x across, q.y down the face, q.z out of it.
            float3 size = boxSize(h.id);
            float2 f = float2(h.q.x, size.y * 0.5 - h.q.y);
            float soft = max(foot, 0.002);
            if (h.q.z < -0.004) {
                if (abs(h.q.x) < size.x - 0.004) { return e * PAINT * 0.7; }
                // The ends are all rigging: steel rails front and back, and a
                // plate between them cut away for four handles.
                float2 s = float2(h.q.z + size.z * 0.5, f.y);
                float2 k = float2(abs(abs(s.x) - size.z * 0.16),
                                  abs(abs(s.y) - size.y * 0.23));
                float hand = inside(k, float2(size.z * 0.075, size.y * 0.15), 0.02, soft);
                float rail = smoothstep(size.z * 0.36, size.z * 0.36 + soft, abs(s.x));
                float3 c = mix(PAINT * 0.6, STEEL * 0.8, rail) * (1.0 - 0.72 * hand * (1.0 - rail));
                float edge = size.y * 0.5 - abs(f.y);
                return e * c * (0.15 + 0.85 * smoothstep(0.0, 0.008 + foot * 0.7, edge));
            }
            float slot = h.id > 1.5 ? FLARE * 0.6 : FLARE;
            float3 c = frontFace(f, float2(size.x, size.y * 0.5), slot, foot);
            float sheen = pow(saturate(1.0 - abs(dot(h.n, rd))), 4.0) * 0.05;
            return e * (c + sheen);
        }

        static inline float3 shadeSub(thread const Hit &h, float3 e, float foot)
        {
            float soft = max(foot, 0.002);
            if (abs(h.n.y) > 0.5) { return e * PAINT * 0.8; }
            if (h.q.z < -0.004) {
                // Painted ply, with handles let into it near each corner.
                float2 s = float2(h.q.z + BOX_SUB.z * 0.5, h.q.y);
                float2 k = float2(abs(s.x) - 0.19, abs(s.y) - 0.125);
                float hand = inside(k, float2(0.030, 0.075), 0.015, soft);
                float edge = BOX_SUB.y * 0.5 - abs(s.y);
                return e * PAINT * 0.75 * (1.0 - 0.70 * hand)
                     * (0.15 + 0.85 * smoothstep(0.0, 0.008 + foot * 0.7, edge));
            }
            return e * frontFace(h.q.xy, float2(BOX_SUB.x, BOX_SUB.y * 0.5), PORT, foot);
        }

        static inline float3 fieldLight(texture2d<float> field, float3 p)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            return field.sample(s, float2((p.x + 26.0) / 52.0, (p.z + 9.0) / 18.0)).rgb;
        }

        static inline float3 shadeSolid(thread const Hit &h, float3 ro, float3 rd,
                                        float foot, constant Data &d, texture2d<float> field)
        {
            float3 p = ro + rd * h.t;
            float3 A = d.colA.xyz, B = d.colB.xyz;
            float on = d.wall.w;

            if (h.kind == K_WALL) {
                if (h.n.z < 0.5) { return float3(0.004); }
                return ledScreen(h.q.xy, float2(17.2, 8.85), foot, d);
            }
            if (h.kind == K_IMAG) {
                if (h.n.z < 0.5) { return float3(0.004); }
                float2 e = min(h.q.xy, float2(5.2, 5.4) - h.q.xy);
                if (min(e.x, e.y) < 0.07) { return float3(0.006); }
                // The middle of the main image, cropped to the shape.
                return ledScreen(h.q.xy + float2(6.0, 1.7), float2(17.2, 8.85), foot, d) * 0.8;
            }
            if (h.kind == K_LENS) {
                int i = int(h.id + 0.5);
                float4 p0 = d.beam[i * 4];
                float r = length(h.q - d.beam[i * 4 + 1].xyz * dot(h.q, d.beam[i * 4 + 1].xyz));
                // The front element: brightest at the centre, a dark bezel, and
                // still faintly glassy when it is off.
                float glass = smoothstep(0.142, 0.130, r);
                float facing = saturate(-dot(rd, d.beam[i * 4 + 1].xyz));
                float3 c = d.beam[i * 4 + 2].xyz * p0.w
                         * (1.5 + 26.0 * pow(facing, 5.0)) * (0.35 + exp(-r * r * 160.0));
                return glass * (c + float3(0.012, 0.015, 0.022)) + float3(0.004);
            }

            float3 n = h.n;
            int from = 0, to = 0;
            switch (h.kind) {
                case 13: from = 16; to = 32; break;     // roof: deck and towers
                case 1: case 10: case 11: to = 16; break;   // deck: trusses
                case 3: from = 8; to = 24; break;       // drape: upstage units
                case 4: case 9: from = 24; to = 32; break;  // PA: towers
                default: break;
            }
            float3 e = roomLight(p, n, d);
            if (h.kind == K_GROUND) { e += fieldLight(field, p) * 0.5; }
            else if (to > 0) { e += rigLight(p, n, from, to, d); }
            float graze = pow(saturate(1.0 - abs(dot(n, rd))), 4.0);

            if (h.kind == K_CAB) { return shadeCabinet(h, e, rd, foot); }
            if (h.kind == K_SUB) { return shadeSub(h, e, foot); }
            if (h.kind == K_HEAD) {
                return e * (0.026 + 0.30 * graze);
            }
            if (h.kind == K_STEEL) { return e * 0.085; }
            if (h.kind == K_CLOTH) {
                // Heavy wool drape, hung in folds.
                float fold = 0.5 + 0.5 * sin(p.x * 11.0 + sin(p.x * 3.1) * 1.5);
                return e * 0.030 * (0.25 + 0.75 * fold);
            }
            if (h.kind == K_ROOF) {
                if (n.y < -0.5) {
                    // Underside: black PVC on purlins, just catching the spill.
                    float rib = smoothstep(0.07 + foot, 0.0, abs(fract(p.x / 1.9) - 0.5) * 1.9);
                    return e * mix(0.030, 0.012, rib) + d.glow.xyz * 0.010;
                }
                // Fascia, with a line of light along its lower edge.
                float strip = smoothstep(0.03 + foot, 0.0, abs(h.q.y - 0.05));
                float run = 0.5 + 0.5 * sin(abs(p.x) * 1.6 - d.camPos.w * 3.0);
                return e * 0.05 + strip * A * on * (0.6 + 2.2 * run);
            }
            if (h.kind == K_RISER || h.kind == K_BOOTH) {
                if (n.z > 0.5) {
                    if (h.kind == K_BOOTH) {
                        // A plain LED fascia: bars of light off the centre,
                        // riding the spectrum.
                        float2 q = h.q.xy - float2(1.75, 0.52);
                        float2 b = float2(1.75, 0.52) - abs(q);
                        float rim = smoothstep(0.045, 0.02, min(b.x, b.y));
                        float bar = floor(abs(q.x) / 0.10);
                        float gap = step(abs(fract(abs(q.x) / 0.10) - 0.5), 0.36);
                        float v = specAt(d, bar / 18.0);
                        float lit = step(abs(q.y), 0.05 + v * 0.40);
                        float3 c = mix(A, B, bar / 17.0) * gap * (0.05 + lit * 1.3);
                        return e * 0.05 + (c + rim * A * 1.6) * on;
                    }
                    // Slatted pixel strips along the riser.
                    float slot = step(abs(fract(h.q.y / 0.2) - 0.5), 0.13);
                    float x = abs(p.x) / 4.2;
                    float v = specAt(d, floor(x * 30.0) / 30.0);
                    return e * 0.05 + slot * mix(B, A, x) * v * 2.2 * on;
                }
                return e * 0.05;
            }
            if (h.kind == K_DECK) {
                if (n.y > 0.5 && h.id < 0.5) {
                    // Gloss black deck: mostly a mirror at this angle.
                    float3 r = reflect(rd, n);
                    float3 mir = float3(0.0);
                    float tw = (-17.0 - p.z) / r.z;
                    float3 w = p + r * tw;
                    if (tw > 0.0 && abs(w.x) < 8.6 && w.y < 11.3) {
                        mir = ledScreen(w.xy - float2(-8.6, 2.45),
                                        float2(17.2, 8.85), 1.0, d);
                    }
                    return e * 0.05 + mir * (0.05 + 0.5 * graze);
                }
                if (h.id > 0.5) {
                    float strip = smoothstep(0.045 + foot, 0.020, abs(h.q.y - 0.055));
                    float bar = floor(p.x / 0.12);
                    float run = pow(0.5 + 0.5 * sin(abs(bar) * 0.16 - d.camPos.w * 4.0), 3.0);
                    return e * 0.035 + strip * B * on * (0.5 + 3.0 * run);
                }
                // Skirt: pleated black.
                return e * 0.035 * (0.6 + 0.4 * sin(p.x * 14.0));
            }
            // Ground: trodden grass and matting.
            return e * 0.06 * (0.6 + 0.8 * vnoise(p * 3.0)) * (p.z > -5.8 ? 0.12 : 1.0);
        }

        /// Flat things that face the audience, drawn as coverage: lamps, tubes.
        static inline void addLamps(float3 ro, float3 rd, float px, float tMax,
                                    constant Data &d,
                                    thread float3 &col, thread float &T, thread float &tFirst)
        {
            float3 A = d.colA.xyz, B = d.colB.xyz;
            // Pixel tubes up the towers and either side of the screen.
            for (int k = 0; k < 2; ++k) {
                float z = k == 0 ? -10.18 : -16.9;
                float t = (z - ro.z) / rd.z;
                if (t <= 0.0 || t >= tMax) { continue; }
                float3 p = ro + rd * t;
                float w = px * t;
                float x = abs(p.x);
                float c0 = k == 0 ? (x < 10.4 ? 10.02 : 10.78) : 8.70;
                float dist = max(abs(x - c0) - 0.032, abs(p.y - 7.2) - 4.3);
                float cov = saturate(0.5 - dist / w);
                if (cov < 0.004) { continue; }
                float y = floor((p.y - 2.9) / 0.10) * 0.10;
                float wave = fract(y * 0.16 - d.camPos.w * 0.55 + (k == 0 ? 0.0 : 0.5));
                float v = pow(wave, 5.0) + step(y / 8.6, d.audio.y * 1.05) * 0.45;
                float3 c = mix(A, B, k == 0 ? 0.0 : 1.0) * v * 5.0 * d.wall.w
                         + float3(0.012);
                col += c * cov * T; T *= 1.0 - cov;
                if (T < 0.5) { tFirst = min(tFirst, t); }
            }
            // Blinders, two rows of four, in the gaps between the front heads.
            {
                float t = (-10.22 - ro.z) / rd.z;
                float3 p = ro + rd * t;
                if (t > 0.0 && t < tMax && abs(p.y - 12.12) < 0.45) {
                    float w = px * t;
                    float k = clamp(round((p.x + 7.2) / 2.4), 0.0, 6.0);
                    float2 q = float2(p.x + 7.2 - k * 2.4, p.y - 12.12);
                    float2 b = abs(q) - float2(0.46, 0.25);
                    float cov = saturate(0.5 - max(b.x, b.y) / w);
                    if (cov > 0.004) {
                        float2 c = q / 0.225;
                        c.y += 0.5; c.y += 0.0;
                        float2 cell = float2(fract(c.x) - 0.5, fract(c.y + 0.5) - 0.5);
                        float l = length(cell) * 0.225;
                        float lamp = smoothstep(0.100 + w * 0.5, 0.090 - w * 0.5, l);
                        float hot = d.show.w;
                        // Tungsten: colour follows temperature, so it cools
                        // through orange instead of just dimming.
                        float3 tung = mix(float3(1.0, 0.22, 0.03),
                                          float3(1.0, 0.72, 0.42), hot);
                        float3 c3 = float3(0.010) + lamp
                                  * (tung * hot * (4.0 + 22.0 * exp(-l * l * 500.0))
                                     + float3(0.020, 0.020, 0.024));
                        col += c3 * cov * T; T *= 1.0 - cov;
                        if (T < 0.5) { tFirst = min(tFirst, t); }
                    }
                }
            }
            // Strobe bars across the back truss: a white tube between two rows
            // of colour pixels.
            {
                float t = (-15.85 - ro.z) / rd.z;
                float3 p = ro + rd * t;
                if (t > 0.0 && t < tMax && abs(p.y - 11.72) < 0.4) {
                    float w = px * t;
                    float k = clamp(round((p.x + 7.6) / 1.9), 0.0, 8.0);
                    float2 q = float2(p.x + 7.6 - k * 1.9, p.y - 11.72);
                    float2 b = abs(q) - float2(0.66, 0.16);
                    float cov = saturate(0.5 - max(b.x, b.y) / w);
                    if (cov > 0.004) {
                        float tube = smoothstep(0.045 + w, 0.030, abs(q.y));
                        float plate = smoothstep(0.055, 0.065, abs(q.y))
                                    * smoothstep(0.150, 0.140, abs(q.y));
                        float run = pow(0.5 + 0.5 * sin(p.x * 1.3 + d.camPos.w * 2.6), 4.0);
                        float3 c = float3(0.008)
                                 + tube * float3(0.85, 0.93, 1.0) * d.show.z * 26.0
                                 + plate * B * run * 1.6 * d.wall.w;
                        col += c * cov * T; T *= 1.0 - cov;
                        if (T < 0.5) { tFirst = min(tFirst, t); }
                    }
                }
            }
        }

        /// Lights one person. `c` is what the sheet says is there: direction,
        /// coverage, material. `q` is the place on them, in their own metres.
        static inline float3 shadePerson(float4 c, float2 q, float3 p, float4 who,
                                         float3 rig, float toStage, float phoneY, constant Data &d)
        {
            float3 n = float3(c.xy, sqrt(max(1.0 - dot(c.xy, c.xy), 0.0)));
            float gear = saturate(-1.0 - c.w);
            float hair = saturate(1.0 - abs(c.w + 1.0));
            float skin = saturate(1.0 - abs(c.w - 1.0));
            float phone = saturate(c.w - 1.0);
            float cloth = saturate(1.0 - abs(c.w));

            // Festival wardrobe: a lot of black, washed-out colour, some white.
            float3 hue = 0.5 + 0.5 * cos(6.2832 * (who.x + float3(0.0, 0.33, 0.67)));
            float3 dye = who.w < 0.56 ? float3(0.010 + 0.022 * who.y)
                       : who.w < 0.70 ? float3(0.050, 0.062, 0.095) * (0.4 + who.y)
                       : who.w < 0.88 ? mix(float3(0.075), hue * 0.15, 0.55)
                                      : float3(0.30, 0.29, 0.27);
            // Some of them wear stripes, some a print across the back.
            float odd = fract(who.y * 7.0 + who.x * 3.0);
            if (odd < 0.07) {
                dye *= mix(1.0, 0.45, smoothstep(0.35, 0.45, abs(fract(q.y * 15.0) - 0.5) * 2.0));
            } else if (odd < 0.24) {
                // Tour dates: a heading, then centred lines of no particular text.
                float2 b = q - float2(0.0, 1.34);
                float line = floor(-b.y / 0.017);
                float wide = line < 0.5 ? 0.075 : 0.030 + 0.034 * hash2(float2(line, who.x * 97.0));
                float ink = step(0.0, line) * step(line, 8.5) * step(abs(b.x), wide)
                          * step(fract(-b.y / 0.017), line < 0.5 ? 0.85 : 0.52)
                          * step(0.28, vnoise(float3(b.x * 230.0, line * 7.0, who.x * 90.0)));
                dye = mix(dye, float3(0.34) * (0.5 + 0.6 * hue), ink * 0.6);
            }
            float3 locks = who.z < 0.60 ? float3(0.010, 0.008, 0.007)
                         : who.z < 0.86 ? float3(0.036, 0.020, 0.011)
                         : who.z < 0.97 ? float3(0.115, 0.074, 0.036)
                                        : hue * 0.14;
            float3 tone = mix(float3(0.055, 0.029, 0.018), float3(0.34, 0.205, 0.140),
                              pow(fract(who.y * 3.7 + who.z), 0.8));
            float3 kit = who.x < 0.55 ? float3(0.020) : mix(float3(0.13), hue * 0.17, 0.5);
            float3 albedo = dye * cloth + locks * hair + tone * skin + kit * gear;

            // Everybody is standing in everybody else's shadow, from the
            // shoulders down.
            float open = mix(0.02, 1.0, smoothstep(0.95, 1.50, q.y));

            // The rig: overhead, beyond them, coming down on crowns and arms.
            float key = saturate(dot(n, float3(0.0, 0.86, -0.51)) * 0.85 + 0.15);
            float3 light = rig * (0.015 + 1.20 * key * key) * open;

            // The stage: a wall of light they are facing and we are behind. It
            // only gets to us round the edges of them, so it lives where the
            // surface has nearly turned away, strongest where that is also up.
            float3 stage = d.glow.xyz * 3.4
                         + (d.colA.xyz + d.colB.xyz) * d.show.x * 0.17
                         + float3(1.0, 0.58, 0.26) * d.show.w * 1.1
                         + float3(0.8, 0.9, 1.0) * d.show.z * 0.35;
            float edge = 1.0 - n.z;
            float over = 0.22 + 0.78 * saturate(n.y * 0.75 + 0.35);
            float rim = edge * edge * (0.35 + 0.65 * edge) * over;
            // Hair lets light through, so it glows further in than cloth does.
            float halo = edge * over * hair;
            float round_ = saturate(n.y * 0.6 + 0.25) * 0.10;
            light += stage * toStage * open * (rim * 2.6 + round_);

            // The air is lit too, and it is all round them.
            float3 air = (d.colA.xyz + d.colB.xyz) * (0.012 + d.show.x * 0.030)
                       + d.glow.xyz * 0.12 + float3(0.006, 0.007, 0.010);
            light += air * open * (0.26 + 0.34 * n.y);

            float3 col = albedo * light;
            // Sheen: damp skin, combed hair, the odd shiny jacket.
            float gloss = skin * 0.050 + hair * 0.030 + gear * 0.035 + cloth * 0.010;
            col += (stage * toStage * (rim * 2.8 + halo * 0.7) + rig * key * key * key * 0.6)
                 * gloss * open;

            if (phone > 0.01) {
                // Showing the stage back to us: a bright strip of screen and rig
                // between black sky and black crowd.
                float strip = smoothstep(0.026, 0.006, abs(q.y - phoneY));
                float beams = 0.5 + 0.5 * sin(q.x * 110.0 + q.y * 40.0 + who.x * 9.0);
                float3 shot = float3(0.012, 0.014, 0.020)
                    + strip * (d.glow.xyz * 2.4 + (d.colA.xyz * beams
                               + d.colB.xyz * (1.0 - beams)) * (0.12 + d.show.x * 0.35));
                col = mix(col, shot, phone);
            }
            return col;
        }

        /// Scanner lines landing on people: small, hard, saturated.
        static inline float3 scannedAt(float3 p, constant Data &d)
        {
            float3 c = float3(0.0);
            for (int i = LASER0; i < BEAMS; ++i) {
                float4 p0 = d.beam[i * 4];
                float3 v = p - p0.xyz;
                float s = dot(v, d.beam[i * 4 + 1].xyz);
                float off2 = dot(v, v) - s * s;
                float r = 0.020 + s * 0.0015;
                if (s > 0.0 && off2 < r * r * 9.0) {
                    c += d.beam[i * 4 + 2].xyz * p0.w * exp(-off2 / (r * r));
                }
            }
            return c;
        }

        /// What the rig puts on the field, as a plan view of the crowd at head
        /// height.
        ///
        /// The crowd is the one surface where many layers overlap in a pixel,
        /// and summing thirty-two heads for each of them was three quarters of
        /// the frame. Light across a field is smooth, so it is worked out once
        /// here, small, and every person looks themselves up in it.
        fragment float4 msField(VSOut in [[stage_in]],
                                constant Data &d [[buffer(1)]])
        {
            float3 p = float3(mix(-26.0, 26.0, in.uv.x), 1.62, mix(-9.0, 9.0, in.uv.y));
            float3 e = float3(0.0);
            for (int i = 0; i < MOVERS; ++i) {
                float4 p0 = d.beam[i * 4];
                if (p0.w < 0.01) { continue; }
                float R;
                float q = coneAt(p, p0, d.beam[i * 4 + 1], 0.10, R);
                if (q > 1.15) { continue; }
                e += d.beam[i * 4 + 2].xyz * (p0.w * smoothstep(1.15, 0.45, q)
                                              / (R * R + 0.10));
            }
            return float4(e * 1.5, 1.0);
        }

        /// The field, nearest row first: everybody a ray passes, composited
        /// until nothing more would show. Inline, unlike `addStage`: out of line
        /// this one costs 1.5 ms more, not less. Measured, not reasoned.
        static inline void addCrowd(float3 ro, float3 rd, constant Data &d,
                             texture2d<float> field, texture2d<float> cast,
                             thread float3 &col, thread float &T, thread float &tFirst)
        {
            if (rd.z < -0.01) {
                // Above everyone's reach at the barrier means above all of them.
                float tEnd = (-6.1 - ro.z) / rd.z;
                bool misses = rd.y > 0.0 && ro.y > 3.2;
                float beats = d.extra.y;
                float life = saturate(d.show.x * 1.5), wild = d.show.y;
                int first = max(0, int(ceil((7.6 - (ro.z - 1.25)) / 0.76)));
                for (int k = first; k < 18 && !misses && T > 0.02; ++k) {
                    float z = 7.6 - float(k) * 0.76;
                    float t = (z - ro.z) / rd.z;
                    if (t <= 0.0 || t > tEnd + 0.1) { continue; }
                    float3 p = ro + rd * t;
                    if (p.y < 0.0) { break; }
                    // Only some rows have anybody up on shoulders. The rest are
                    // empty air above a raised hand.
                    bool tall = k == 6 || k == 9 || k == 12 || k == 14 || k == 16;
                    if (p.y > (tall ? 3.05 : 2.46)) { continue; }
                    // Whoever's place this is, and whoever is next to them on
                    // this side, since arms do not stay in their own column.
                    const float pitch = 0.56;
                    float row = float(k);
                    float xr = p.x / pitch + hash2(float2(row, 7.0));
                    float n0 = floor(xr);
                    float n1 = fract(xr) > 0.5 ? n0 + 1.0 : n0 - 1.0;
                    // Ease people in as the camera drifts through the rows, or
                    // a whole line of backs would pop into frame.
                    float ease = smoothstep(1.25, 2.1, ro.z - z);
                    float toStage = 0.22 + 0.78 * smoothstep(8.5, -6.0, z);
                    for (int j = 0; j < 2; ++j) {
                        float n = j == 0 ? n0 : n1;
                        float4 r = float4(hash2(float2(n, row)), hash2(float2(n + 71.0, row - 13.0)),
                                          hash2(float2(n - 31.0, row + 5.0)),
                                          hash2(float2(n + 11.0, row + 23.0)));
                        float4 who = fract(r.zxyw * float4(5.0, 7.0, 11.0, 13.0));
                        // A few gaps, because a full grid reads as a grid.
                        if (r.w < 0.04) { continue; }
                        float size = 0.915 + 0.15 * r.x;
                        float beat = beats + (r.y - 0.5) * 0.16;
                        // Knees on every beat; both feet off the ground, some of
                        // them, once it drops.
                        float bounce = abs(sin(beat * 3.14159265));
                        float jump = life * (0.022 + step(0.45, r.z) * wild * 0.085);
                        float2 q = float2((xr - n - 0.5) * pitch + (r.z - 0.5) * 0.17
                                          + sin(beat * 1.5707963 + r.w * 6.2832) * 0.020 * life,
                                          p.y - bounce * jump) / size;
                        q.x *= r.y > 0.5 ? 1.0 : -1.0;
                        int id = k < 9 ? int(r.w * 997.0) % CLOSE_UPS
                                       : CLOSE_UPS + int(r.w * 997.0) % (DJ - CLOSE_UPS);
                        // Now and then somebody is up on a friend's shoulders.
                        int lift = r.x > 0.955 && tall ? 1 : 0;
                        for (int up = lift; up >= 0; --up) {
                            float2 at = up == 1 ? q - float2(0.0, 0.64) : q;
                            if (up == 1 && at.y < 0.80) { continue; }
                            int which = up == 1 ? 13 : id;
                            float4 c = castAt(cast, which, at);
                            float cov = c.z * ease;
                            if (cov < 0.004) { continue; }
                            float4 wear = up == 1 ? fract(who + 0.37) : who;
                            // A blond crop is indistinguishable from no hair.
                            if (HAIR[which] == 0) { wear.z *= 0.85; }
                            col += shadePerson(c, at, p, wear, fieldLight(field, p), toStage,
                                               k < 9 ? 1.926 : 1.886, d) * cov * T;
                            T *= 1.0 - cov;
                            if (T < 0.5) { tFirst = min(tFirst, t); }
                        }
                    }
                }
            }
        }

        /// Everything solid, in linear light. Alpha is the distance to it.
        fragment float4 msSurface(VSOut in [[stage_in]],
                                  constant Uniforms &u [[buffer(0)]],
                                  constant Data &d [[buffer(1)]],
                                  texture2d<float> field [[texture(0)]],
                                  texture2d<float> cast [[texture(1)]])
        {
            float3 rd = viewRay(in.uv, u, d);
            // Axis-parallel rays put infinities in the slab tests.
            rd = select(rd, float3(1.0e-5), abs(rd) < 1.0e-5);
            float3 ro = d.camPos.xyz;
            float3 inv = 1.0 / rd;
            float px = 2.0 / (u.resolution.y * FOCAL);

            Hit h; h.t = BIG; h.n = float3(0); h.q = float3(0); h.kind = 0; h.id = 0.0;
            float3 col = float3(0.0);
            float T = 1.0;
            float tFirst = BIG;

            // The crowd first. It stands in front of everything else, and where
            // it fills a pixel nothing behind it needs working out at all.
            addCrowd(ro, rd, d, field, cast, col, T, tFirst);
            if (T < 0.02) { T = 0.0; } else {
                addStage(ro, rd, d, h);
                tFirst = min(tFirst, h.t);
            }

            // Lasers once, on whoever is in front, not once for each of them.
            if (d.extra.w > 0.02 && T < 0.5) {
                col += scannedAt(ro + rd * tFirst, d) * 0.60 * (1.0 - T);
            }

            // --- steel -------------------------------------------------------
            if (T > 0.01 && rd.y > -0.12) {
                float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
                float3 lit = mixed * (0.010 + d.show.x * 0.045) + float3(0.004, 0.005, 0.008)
                           + d.glow.xyz * 0.10
                           + float3(1.0, 0.6, 0.3) * d.show.w * 0.20
                           + float3(0.8, 0.9, 1.0) * d.show.z * 0.12;
                float tone = (0.03 + d.audio.x * 0.11 + d.timing.x * 0.12);
                float3 tA = d.colA.xyz * tone, tB = d.colB.xyz * tone;
                addLamps(ro, rd, px, h.t, d, col, T, tFirst);
                // Lighting trusses, front to back.
                addTruss(ro, rd, inv, float3(-10.7, 11.92, -10.86), float3(10.7, 12.44, -10.34),
                         0, px, h.t, lit, tA, col, T, tFirst);
                for (int i = 0; i < 2; ++i) {
                    float s = i == 0 ? -1.0 : 1.0;
                    // Corner towers.
                    addTruss(ro, rd, inv,
                             float3(s * 10.4 - 0.30, 0.0, -10.9),
                             float3(s * 10.4 + 0.30, 13.75, -10.3),
                             1, px, h.t, lit, tB, col, T, tFirst);
                    // The beam the PA hangs from, and its tower.
                    float xa = min(s * 10.7, s * 15.2), xb = max(s * 10.7, s * 15.2);
                    addTruss(ro, rd, inv, float3(xa, 12.85, -11.45), float3(xb, 13.35, -10.95),
                             0, px, h.t, lit, tB, col, T, tFirst);
                    addTruss(ro, rd, inv,
                             float3(s * 15.0 - 0.32, 0.0, -11.9),
                             float3(s * 15.0 + 0.32, 13.75, -11.26),
                             1, px, h.t, lit, tB, col, T, tFirst);
                    // Goalpost for the side screen.
                    addTruss(ro, rd, inv,
                             float3(s * 21.0 - 0.2, 0.0, -13.1), float3(s * 21.0 + 0.2, 9.9, -12.7),
                             1, px, h.t, lit, tB, col, T, tFirst);
                    xa = min(s * 15.4, s * 21.2); xb = max(s * 15.4, s * 21.2);
                    addTruss(ro, rd, inv, float3(xa, 9.5, -13.1), float3(xb, 9.9, -12.7),
                             0, px, h.t, lit, tB, col, T, tFirst);
                    // Roof sides, running upstage.
                    addTruss(ro, rd, inv,
                             float3(s * 10.4 - 0.22, 13.25, -18.0),
                             float3(s * 10.4 + 0.22, 13.69, -10.9),
                             2, px, h.t, lit, tA, col, T, tFirst);
                }
                addTruss(ro, rd, inv, float3(-10.2, 12.30, -13.62), float3(10.2, 12.74, -13.18),
                         0, px, h.t, lit, tB, col, T, tFirst);
                addTruss(ro, rd, inv, float3(-10.2, 11.95, -16.32), float3(10.2, 12.39, -15.88),
                         0, px, h.t, lit, tA, col, T, tFirst);
            }

            // --- whoever is playing -------------------------------------------
            if (T > 0.01) {
                float t = (-14.45 - ro.z) / rd.z;
                float3 p = ro + rd * t;
                if (t > 0.0 && t < h.t && abs(p.x) < 0.8 && p.y > 2.8 && p.y < 5.4) {
                    float2 q = float2(p.x, p.y - 2.76) / 1.04;
                    float4 c = castAt(cast, DJ, q);
                    if (c.z > 0.004) {
                        float3 rig = (d.colB.xyz * (0.3 + d.show.x) + 0.25) * d.wall.w;
                        col += shadePerson(c, q, p, float4(0.2, 0.6, 0.2, 0.1), rig, 1.3, 0.0, d)
                             * c.z * T;
                        T *= 1.0 - c.z;
                        if (T < 0.5) { tFirst = min(tFirst, t); }
                    }
                }
            }

            // --- and whatever is behind all that -----------------------------
            if (T > 0.01) {
                if (h.t < 1.0e8) {
                    col += shadeSolid(h, ro, rd, px * h.t, d, field) * T;
                } else {
                    float up = saturate(rd.y);
                    col += (float3(0.0020, 0.0028, 0.0065) * (1.0 - 0.6 * up)
                            + (d.glow.xyz * 0.020
                               + (d.colA.xyz + d.colB.xyz) * d.show.x * 0.003)
                              * exp(-up * 3.0)) * T;
                }
            }
            return float4(min(col, 60.0), min(tFirst, 200.0));
        }
        """
    }

    // MARK: - Air

    private static var volumeShader: String {
        """
        /// The stretch of a view ray inside a cone, or false if it misses.
        ///
        /// Solving for the interval rather than marching blindly is what makes
        /// thirty-two of these affordable: samples are only ever spent inside
        /// the light.
        static inline bool coneSpan(float3 ro, float3 rd, float tMax,
                                    float3 apex, float3 dir, float len, float r0, float k,
                                    thread float &a, thread float &b)
        {
            float3 w = ro - apex;
            float db = dot(rd, dir), wb = dot(w, dir), wd = dot(w, rd);
            float kk = 1.0 + k * k;
            float A = 1.0 - kk * db * db;
            float B = wd - kk * wb * db - r0 * k * db;
            float C = dot(w, w) - kk * wb * wb - 2.0 * r0 * k * wb - r0 * r0;

            // Between the lens and the end of the throw.
            float lo = 0.0, hi = tMax;
            if (abs(db) > 1.0e-5) {
                float t0 = -wb / db, t1 = (len - wb) / db;
                lo = max(lo, min(t0, t1));
                hi = min(hi, max(t0, t1));
            } else if (wb < 0.0 || wb > len) { return false; }
            if (hi <= lo) { return false; }

            float disc = B * B - A * C;
            if (abs(A) < 1.0e-6) { A = 1.0e-6; }
            if (A > 0.0) {
                if (disc <= 0.0) { return false; }
                float s = sqrt(disc);
                lo = max(lo, (-B - s) / A);
                hi = min(hi, (-B + s) / A);
            } else if (disc > 0.0) {
                // Looking nearly along the beam: inside from one root onward.
                float s = sqrt(disc);
                float r1 = (-B + s) / A, r2 = (-B - s) / A;
                if (db > 0.0) { lo = max(lo, max(r1, r2)); }
                else          { hi = min(hi, min(r1, r2)); }
            }
            a = lo; b = hi;
            return hi > lo;
        }

        /// Smoke is never even. Large slow banks with finer curls riding them.
        static inline float hazeAt(float3 p, float t)
        {
            float big = vnoise(p * 0.33 + float3(t * 0.10, -t * 0.02, t * 0.04));
            float fine = vnoise(p * 1.25 + float3(t * 0.22, t * 0.05, -t * 0.10));
            return 0.30 + 1.15 * big * big + 0.55 * fine * big;
        }

        fragment float4 msVolume(VSOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]],
                                 constant Data &d [[buffer(1)]],
                                 texture2d<float> surface [[texture(2)]])
        {
            float3 rd = viewRay(in.uv, u, d);
            float3 ro = d.camPos.xyz;
            // Read, not sampled: averaging distances across an edge gives a
            // depth where nothing is.
            uint2 at = min(uint2(in.position.xy) * 2,
                           uint2(surface.get_width() - 1, surface.get_height() - 1));
            float tHit = min(surface.read(at).a, 70.0);
            float clock = d.camPos.w, haze = d.timing.y;
            float3 col = float3(0.0);

            for (int i = 0; i < MOVERS; ++i) {
                float4 p0 = d.beam[i * 4];
                if (p0.w < 0.004) { continue; }
                float4 p1 = d.beam[i * 4 + 1];
                float4 p2 = d.beam[i * 4 + 2];
                float4 p3 = d.beam[i * 4 + 3];
                float a, b;
                float3 lens = p0.xyz + p1.xyz * 0.24;
                if (!coneSpan(ro, rd, tHit, lens, p1.xyz, p3.x, p2.w, p1.w, a, b)) { continue; }

                // A frame around the axis, to hang the gobo on.
                float3 X = normalize(cross(p1.xyz, abs(p1.y) < 0.9 ? float3(0, 1, 0)
                                                                   : float3(1, 0, 0)));
                float3 Y = cross(p1.xyz, X);
                const int N = 7;
                float dt = (b - a) / float(N);
                float sum = 0.0;
                for (int k = 0; k < N; ++k) {
                    float3 p = ro + rd * (a + (float(k) + 0.5) * dt);
                    float3 v = p - lens;
                    float s = max(dot(v, p1.xyz), 0.0);
                    float R = p2.w + p1.w * s;
                    float2 g = float2(dot(v, X), dot(v, Y)) / R;
                    float q = dot(g, g);
                    // Soft at the rim, and split into shafts by the gobo once
                    // the beam is wide enough for the pattern to resolve.
                    float edge = smoothstep(1.0, 0.55, q);
                    float ang = atan2(g.y, g.x) + p3.y;
                    float shaft = 0.62 + 0.38 * cos(ang * 5.0) * smoothstep(0.05, 0.5, q);
                    float split = mix(1.0, shaft * 1.35, smoothstep(1.0, 6.0, s));
                    sum += edge * split * hazeAt(p, clock) * exp(-s * 0.022) / (R * R);
                }
                // Haze scatters mostly forward, so a beam coming at you is far
                // brighter than the same beam going away.
                float toward = saturate(-dot(rd, p1.xyz));
                float phase = 0.55 + 2.2 * pow(toward, 6.0);
                col += p2.xyz * (p0.w * sum * dt * phase);
            }
            col *= haze * 0.034;

            // The whole site is lit by the screen, and the air shows it: the
            // integral of a soft point source along the view ray.
            {
                float3 c = float3(0.0, 7.0, -15.5) - ro;
                float m = dot(c, rd);
                float h2 = dot(c, c) - m * m + 22.0;
                float ih = 1.0 / sqrt(h2);
                float g = (atan((tHit - m) * ih) + atan(m * ih)) * ih;
                float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
                col += (d.glow.xyz * 0.34 + mixed * d.show.x * 0.014
                        + float3(1.0, 0.55, 0.22) * d.show.w * 0.045
                        + float3(0.8, 0.9, 1.0) * d.show.z * 0.022
                        + float3(0.0012, 0.0016, 0.003)) * g * haze;
            }

            // CO2. Unlike haze this is thick enough to hide what is behind it,
            // so it carries an opacity as well as a colour.
            float through = 1.0;
            for (int j = MOVERS; j < MOVERS + JETS; ++j) {
                float4 p0 = d.beam[j * 4];
                if (p0.w < 0.01) { continue; }
                float4 p1 = d.beam[j * 4 + 1];
                float r0 = d.beam[j * 4 + 2].w, k = p1.w, reach = d.beam[j * 4 + 3].x;
                float a, b;
                if (!coneSpan(ro, rd, tHit, p0.xyz, p1.xyz, reach, r0, k, a, b)) { continue; }
                const int N = 12;
                float dt = (b - a) / float(N);
                for (int s = 0; s < N; ++s) {
                    float3 p = ro + rd * (a + (float(s) + 0.5) * dt);
                    float3 v = p - p0.xyz;
                    float y = dot(v, p1.xyz);
                    float R = r0 + k * y;
                    float q = (dot(v, v) - y * y) / (R * R);
                    float f = y / reach;
                    // Billows torn upward, coarser as the plume opens out.
                    // Height is measured in plume widths, so the billows grow
                    // with it and stay round instead of flattening into discs.
                    float grow = 0.30 + 0.12 * y;
                    float3 np = float3(v.x / grow, log(grow) / 0.12 - clock * 7.0, v.z / grow);
                    float n = vnoise(np * 1.2 + float(j) * 7.0) * 0.50
                            + vnoise(np * 2.9 - float(j)) * 0.32
                            + vnoise(np * 6.3 + 3.0) * 0.18;
                    float body = saturate(n * 2.7 - 0.72 - q * 0.75 - f * f * 0.60);
                    float dens = body * p0.w * 2.1 / (0.35 + R);
                    float ab = 1.0 - exp(-dens * dt);
                    // White gas: it is whatever colour the stage is.
                    float top = 0.30 + 0.90 * saturate(n * 2.2 - 0.55);
                    float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
                    float3 lit = d.glow.xyz * 2.2 + mixed * (0.10 + d.show.x * 0.30)
                               + float3(0.030, 0.034, 0.042)
                               + float3(1.0, 0.6, 0.3) * d.show.w * 0.5
                               + float3(0.8, 0.9, 1.0) * d.show.z * 0.3;
                    col += lit * top * ab * through;
                    through *= 1.0 - ab;
                }
            }
            return float4(min(col, 60.0), through);
        }
        """
    }

    // MARK: - Composite

    private static var compositeShader: String {
        """
        /// A laser: a hair of light with a definite edge.
        ///
        /// Closest approach of the view ray to the beam, with a gaussian across
        /// it. A closed-form haze integral is the more physical answer and has
        /// skirts that never end, and sixteen of those light up the whole sky.
        static inline float laserLine(float3 ro, float3 rd, float tMax,
                                      float3 apex, float3 dir, float px)
        {
            float3 w = ro - apex;
            float db = dot(rd, dir), wb = dot(w, dir), wd = dot(w, rd);
            float a = max(1.0 - db * db, 1.0e-4);
            float t = clamp((wb * db - wd) / a, 0.0, tMax);
            float s = max(wb + t * db, 0.0);
            t = clamp(s * db - wd, 0.0, tMax);
            float3 off = ro + rd * t - (apex + dir * s);
            float width = 0.007 + s * 0.0003 + px * t * 0.75;
            float r2 = dot(off, off) / (width * width);
            if (r2 > 30.0) { return 0.0; }
            // Looking along the beam stacks more lit haze into the pixel.
            float depth = min(1.0 / sqrt(a), 6.0);
            // A beam crossing right in front of the lens is out of focus and
            // would otherwise paint a bar across the frame.
            return (exp(-r2) + 0.04 * exp(-r2 * 0.22)) * depth * exp(-s * 0.012)
                 * smoothstep(1.0, 9.0, t);
        }

        fragment float4 msComposite(VSOut in [[stage_in]],
                                    constant Uniforms &u [[buffer(0)]],
                                    constant Data &d [[buffer(1)]],
                                    texture2d<float> surface [[texture(2)]],
                                    texture2d<float> volume [[texture(3)]])
        {
            uint2 at = uint2(in.position.xy);
            float4 s = surface.read(at);
            float3 rd = viewRay(in.uv, u, d);
            float3 ro = d.camPos.xyz;

            // Upsample the air. Of the four half-size neighbours, trust the
            // ones that stopped at the same depth this pixel did: a plain
            // stretch leaves a halo of background haze round every head.
            float2 vs = float2(volume.get_width(), volume.get_height());
            float2 vp = in.uv * vs - 0.5;
            float2 f = fract(vp);
            int2 base = int2(floor(vp));
            float4 air = float4(0.0);
            float total = 0.0;
            for (int k = 0; k < 4; ++k) {
                int2 o = int2(k & 1, k >> 1);
                uint2 q = uint2(clamp(base + o, int2(0), int2(vs) - 1));
                uint2 sq = min(q * 2, uint2(surface.get_width() - 1, surface.get_height() - 1));
                float z = surface.read(sq).a;
                float w = mix(1.0 - f.x, f.x, float(o.x)) * mix(1.0 - f.y, f.y, float(o.y));
                w = (w + 0.01) / (0.02 + abs(z - s.a) / min(z, s.a));
                air += volume.read(q) * w;
                total += w;
            }
            air /= total;
            float3 col = s.rgb * air.a + air.rgb;

            // Scanners.
            if (d.extra.w > 0.01) {
                float clock = d.camPos.w;
                for (int i = LASER0; i < BEAMS; ++i) {
                    float4 p0 = d.beam[i * 4];
                    float3 dir = d.beam[i * 4 + 1].xyz;
                    float l = laserLine(ro, rd, s.a, p0.xyz, dir,
                                        2.0 / (u.resolution.y * FOCAL));
                    if (l < 1.0e-3) { continue; }
                    // Haze drifting through a line this thin makes it sparkle.
                    float n = 0.55 + 0.9 * vnoise(float3(
                        dot(rd, d.camRight.xyz) * 40.0, rd.y * 40.0 - clock * 0.4,
                        float(i) + clock * 0.7));
                    col += d.beam[i * 4 + 2].xyz * p0.w * l * n * 0.8;
                }
            }

            // Glare off the front of each lamp, on top of the bloom: a hot core
            // and a few diffraction spikes, swelling as the head swings round
            // to look down the lens.
            float aspect = u.resolution.x / u.resolution.y;
            float2 ndc = (float2(in.uv.x, 1.0 - in.uv.y) * 2.0 - 1.0) * float2(aspect, 1.0);
            for (int i = 0; i < MOVERS; ++i) {
                float4 p0 = d.beam[i * 4];
                if (p0.w < 0.02) { continue; }
                // Where the lens is on screen, worked out once by the scene.
                float2 c = d.beam[i * 4 + 3].zw;
                float2 q = ndc - c;
                float r2 = dot(q, q);
                if (r2 > 0.055) { continue; }
                float3 dir = d.beam[i * 4 + 1].xyz;
                float3 rel = p0.xyz + dir * 0.26 - ro;
                float dist = length(rel);
                float facing = saturate(dot(dir, -rel / dist));
                float into = pow(facing, 24.0);
                if (into < 0.01 && r2 > 0.004) { continue; }
                // Is the lamp itself in view? Tested at the lamp, not here.
                float2 suv = float2(c.x / aspect, c.y) * 0.5 + 0.5;
                suv.y = 1.0 - suv.y;
                if (any(suv < 0.0) || any(suv > 1.0)) { continue; }
                float zs = surface.read(uint2(suv * (float2(surface.get_width(),
                                                            surface.get_height()) - 1.0))).a;
                if (zs < dist - 0.6) { continue; }
                float r = sqrt(r2);
                float core = exp(-r2 * 5200.0) * (0.5 + 5.0 * into);
                float ang = atan2(q.y, q.x);
                float spikes = pow(abs(cos(ang * 3.0 + 0.4)), 60.0) * exp(-r * 26.0)
                             + exp(-abs(q.y) * 420.0) * exp(-abs(q.x) * 13.0) * 0.6;
                float window = smoothstep(0.234, 0.12, r);
                col += mix(d.beam[i * 4 + 2].xyz, float3(1.0), 0.25) * p0.w
                     * (core + spikes * into * 1.6) * window;
            }
            return float4(min(col, 60.0), 1.0);
        }

        /// Halve an image without letting single hot pixels shimmer.
        static inline float3 downsample(texture2d<float> src, float2 uv, bool first)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 px = 1.0 / float2(src.get_width(), src.get_height());
            float3 c = float3(0.0);
            float total = 0.0;
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    float3 t = src.sample(s, uv + float2(x, y) * px * (first ? 1.6 : 1.2)).rgb;
                    float w = (x == 0 ? 2.0 : 1.0) * (y == 0 ? 2.0 : 1.0);
                    if (first) { w /= 1.0 + max(t.r, max(t.g, t.b)) * 0.25; }
                    c += t * w; total += w;
                }
            }
            return c / total;
        }
        """
    }

    // MARK: - Final

    private static var finalShader: String {
        """
        /// Smooth magnification. The smallest bloom is a few dozen pixels
        /// across, and stretched bilinearly it shows its texels as diamonds.
        static inline float3 bicubic(texture2d<float> tex, float2 uv)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 size = float2(tex.get_width(), tex.get_height());
            float2 p = uv * size - 0.5;
            float2 f = fract(p);
            p -= f;
            float2 f2 = f * f, f3 = f2 * f;
            float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0;
            float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
            float2 w3 = f3 / 6.0;
            float2 w2 = 1.0 - w0 - w1 - w3;
            float2 g0 = w0 + w1, g1 = w2 + w3;
            float2 h0 = (p - 0.5 + w1 / g0) / size, h1 = (p + 1.5 + w3 / g1) / size;
            return (tex.sample(s, h0).rgb * g0.x + tex.sample(s, float2(h1.x, h0.y)).rgb * g1.x) * g0.y
                 + (tex.sample(s, float2(h0.x, h1.y)).rgb * g0.x + tex.sample(s, h1).rgb * g1.x) * g1.y;
        }

        // Edges are judged on something like perceived brightness, or every
        // lamp in the frame outvotes the edges that matter.
        static inline float edgeLuma(float3 c) {
            float l = dot(c, float3(0.2126, 0.7152, 0.0722));
            return sqrt(l / (1.0 + l));
        }

        static inline float3 antialias(texture2d<float> tex, float2 uv)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 px = 1.0 / float2(tex.get_width(), tex.get_height());
            float3 m = tex.sample(s, uv).rgb;
            float lm = edgeLuma(m);
            float nw = edgeLuma(tex.sample(s, uv + float2(-0.5, -0.5) * px).rgb);
            float ne = edgeLuma(tex.sample(s, uv + float2(0.5, -0.5) * px).rgb);
            float sw = edgeLuma(tex.sample(s, uv + float2(-0.5, 0.5) * px).rgb);
            float se = edgeLuma(tex.sample(s, uv + float2(0.5, 0.5) * px).rgb);
            float lo = min(lm, min(min(nw, ne), min(sw, se)));
            float hi = max(lm, max(max(nw, ne), max(sw, se)));
            if (hi - lo < max(0.02, hi * 0.10)) { return m; }
            float2 dir = float2((sw + se) - (nw + ne), (nw + sw) - (ne + se));
            float red = max((nw + ne + sw + se) * 0.03, 0.008);
            dir = clamp(dir / (min(abs(dir.x), abs(dir.y)) + red), -8.0, 8.0) * px;
            float3 a = 0.5 * (tex.sample(s, uv - dir * 0.1667).rgb
                            + tex.sample(s, uv + dir * 0.1667).rgb);
            float3 b = a * 0.5 + 0.25 * (tex.sample(s, uv - dir * 0.5).rgb
                                       + tex.sample(s, uv + dir * 0.5).rgb);
            float lb = edgeLuma(b);
            return (lb < lo || lb > hi) ? a : b;
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     texture2d<float> scene [[texture(4)]],
                                     texture2d<float> b0 [[texture(5)]],
                                     texture2d<float> b1 [[texture(6)]],
                                     texture2d<float> b2 [[texture(7)]],
                                     texture2d<float> b3 [[texture(8)]],
                                     texture2d<float> b4 [[texture(9)]])
        {
            float3 col = antialias(scene, in.uv);
            float3 bloom = bicubic(b0, in.uv) * 0.30 + bicubic(b1, in.uv) * 0.26
                         + bicubic(b2, in.uv) * 0.20 + bicubic(b3, in.uv) * 0.14
                         + bicubic(b4, in.uv) * 0.10;
            col = mix(col, bloom, 0.16) + bloom * 0.06;

            float2 q = in.uv - 0.5;
            col *= 1.0 - dot(q, q) * 0.55;

            // Film-like curve, per channel, so lamps burn through their gel to
            // white the way they do on a sensor instead of clipping to a flat
            // patch of primary.
            col *= 1.55;
            float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
            float3 film = saturate((col * (2.51 * col + 0.03))
                                   / (col * (2.43 * col + 0.59) + 0.14));
            float lit = saturate((luma * (2.51 * luma + 0.03))
                                 / (luma * (2.43 * luma + 0.59) + 0.14));
            // Half way back toward the original hue: the full film response
            // turns every deep blue lavender.
            col = mix(film, saturate(col * (lit / max(luma, 1.0e-4))), 0.58);
            col = pow(col, float3(1.0 / 2.2));
            // Headroom for displays that have it: only the lamps themselves go
            // past paper white, and on anything else this simply clips.
            col *= 1.0 + 0.7 * smoothstep(3.0, 16.0, luma);

            // Dither. The night sky here is a few 8-bit steps from black and
            // bands badly without it.
            float n = hash2(in.position.xy + float2(d.timing.w * 3.0, 0.0)) - 0.5;
            col = max(col + n / 255.0, 0.0);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
