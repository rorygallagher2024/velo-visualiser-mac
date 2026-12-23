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
                                 texture2d<float> src [[texture(\(level + 3))]])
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
        constant float FOCAL = 1.963;
        constant float BIG = 1.0e9;

        struct Data {
            float4 camPos;     // xyz, clock
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float4 audio;      // presence, bass, mid, treble
            float4 timing;     // pulse, haze, beatPhase, beatIndex
            float4 show;       // energy, dropness, strobe, blinder
            float4 extra;      // handsUp, crowdBob, co2, laserFire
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
        struct Body {
            float d;       // signed distance to the outline, metres
            float2 g;      // which way the nearest edge is
            float mat;     // 0 cloth, 1 hair, 2 skin, 3 phone
        };

        static inline void limb(float2 p, float2 a, float2 b, float r, float mat,
                                thread Body &o)
        {
            float2 pa = p - a, ba = b - a;
            float2 v = pa - ba * saturate(dot(pa, ba) / dot(ba, ba));
            float l = length(v);
            if (l - r < o.d) { o.d = l - r; o.g = v / max(l, 1.0e-4); o.mat = mat; }
        }

        static inline void ball(float2 p, float2 c, float2 stretch, float r, float mat,
                                thread Body &o)
        {
            float2 v = (p - c) / stretch;
            float l = length(v);
            float k = min(stretch.x, stretch.y);
            if ((l - r) * k < o.d) {
                o.d = (l - r) * k; o.g = v / max(l, 1.0e-4); o.mat = mat;
            }
        }

        /// The person standing at `q` in one row, as a distance field.
        ///
        /// A distance rather than a mask because it does three jobs at once: it
        /// anti-aliases the outline, it gives the rim light the real edge to
        /// follow, and softening it by a few centimetres is depth of field, for
        /// free, on the people nearest the lens.
        static inline Body person(float2 q, float row, float bob, float hands,
                                  thread float4 &who)
        {
            const float pitch = 0.60;
            Body o; o.d = 9.0; o.g = float2(0, 1); o.mat = 0.0;
            float xr = q.x + hash2(float2(row, 7.0)) * pitch;
            float n = floor(xr / pitch);
            float h1 = hash2(float2(n, row));
            float h2 = hash2(float2(n + 71.0, row - 13.0));
            float h3 = hash2(float2(n - 31.0, row + 5.0));
            float h4 = hash2(float2(n + 11.0, row + 23.0));
            who = float4(h1, h2, h3, hash2(float2(n + 5.0, row - 41.0)));
            // Nobody stands on a grid, and nobody holds still.
            float u = (fract(xr / pitch) - 0.5) * pitch - (h3 - 0.5) * 0.10
                    - sin(bob * 0.5 + h4 * 6.28) * 0.018;

            float sh = 1.30 + h1 * 0.23
                     + abs(sin(bob + h2 * 1.4)) * 0.075 * (0.25 + hands)
                     // Now and then somebody is up on a friend's shoulders.
                     + step(0.985, h4) * 0.62;
            bool up = h2 < 0.06 + hands * 0.50;
            float top = sh + (up ? 0.92 : 0.38);
            if (q.y > top) { o.d = q.y - top + 0.02; return o; }

            float2 p = float2(u, q.y);
            float build = 0.92 + h3 * 0.20;
            // Below the chest it is one packed mass: nobody can see the ground
            // through a festival crowd.
            limb(p, float2(0, -0.5), float2(0, 0.45), 0.33, 0.0, o);
            limb(p, float2(0, 0.4), float2(0, sh - 0.42), 0.150 * build, 0.0, o);
            limb(p, float2(-0.045, sh - 0.22), float2(0.045, sh - 0.22), 0.150 * build, 0.0, o);
            // Shoulders slope. A level bar here gives everyone a coat hanger.
            limb(p, float2(0.0, sh - 0.035), float2(-0.150 * build, sh - 0.110),
                 0.062, 0.0, o);
            limb(p, float2(0.0, sh - 0.035), float2(0.150 * build, sh - 0.110),
                 0.062, 0.0, o);
            // Trapezius. Without it a head sits on a shelf.
            limb(p, float2(0, sh - 0.02), float2(0, sh + 0.05), 0.050, 2.0, o);

            float2 head = float2(sin(bob * 0.5 + h1 * 6.28) * 0.012, sh + 0.165);
            ball(p, head, float2(0.86, 1.08), 0.108, 1.0, o);
            if (h4 < 0.30) {            // long hair
                limb(p, head + float2(0, 0.01), head - float2(0, 0.17), 0.092, 1.0, o);
            } else if (h4 < 0.40) {     // tied up
                ball(p, head + float2(0.01, 0.125), float2(1.0), 0.042, 1.0, o);
            } else if (h4 < 0.55) {     // cap, or a bucket hat
                limb(p, head + float2(-0.085, 0.055), head + float2(0.085, 0.055),
                     h4 < 0.48 ? 0.038 : 0.020, 0.0, o);
            }

            if (up) {
                float w = bob + h1 * 9.0;
                float2 s0 = float2(-0.155 * build, sh - 0.08);
                float2 e0 = s0 + float2(-0.055 + 0.03 * sin(w), 0.235);
                float2 f0 = e0 + float2(0.045 + 0.05 * sin(w * 1.3), 0.235 + h1 * 0.06);
                limb(p, s0, e0, 0.041, h3 > 0.5 ? 2.0 : 0.0, o);
                limb(p, e0, f0, 0.029, 2.0, o);
                limb(p, f0, f0 + float2(0.006, 0.040), 0.031, 2.0, o);
                limb(p, f0 + float2(0.006, 0.05), f0 + float2(0.012, 0.105), 0.021, 2.0, o);
                limb(p, f0 + float2(0.02, 0.02), f0 + float2(0.052, 0.050), 0.011, 2.0, o);
                if (h3 > 0.90) {
                    // Filming it, instead of watching it.
                    float2 c = abs(p - f0 - float2(0.02, 0.11)) - float2(0.042, 0.078);
                    float dd = max(c.x, c.y);
                    if (dd < 0.0 || dd < o.d) {
                        o.d = dd; o.mat = 3.0;
                        o.g = (p - f0 - float2(0.02, 0.11)) / float2(0.042, 0.078);
                    }
                } else if (h3 > 0.40) {
                    float2 s1 = float2(0.155 * build, sh - 0.08);
                    float2 e1 = s1 + float2(0.050 + 0.03 * sin(w + 2.1), 0.225);
                    float2 f1 = e1 + float2(-0.040 + 0.05 * sin(w * 1.1 + 1.0),
                                             0.225 + h3 * 0.07);
                    limb(p, s1, e1, 0.040, h3 > 0.5 ? 2.0 : 0.0, o);
                    limb(p, e1, f1, 0.028, 2.0, o);
                    limb(p, f1, f1 + float2(-0.006, 0.040), 0.030, 2.0, o);
                    limb(p, f1 + float2(-0.006, 0.05), f1 + float2(-0.012, 0.100),
                         0.020, 2.0, o);
                }
            } else {
                limb(p, float2(-0.168 * build, sh - 0.13), float2(-0.215 * build, sh - 0.50),
                     0.044, 0.0, o);
                limb(p, float2(0.168 * build, sh - 0.13), float2(0.215 * build, sh - 0.50),
                     0.044, 0.0, o);
            }
            return o;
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
            return e * 0.06 * (0.6 + 0.8 * vnoise(p * 3.0));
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

        static inline float3 shadePerson(thread const Body &b, float3 p, float4 who,
                                         float3 rig, float toStage, float foot,
                                         constant Data &d)
        {
            // The outline doubles as a rounded surface: at the edge it has
            // turned fully sideways, and further in it faces the camera.
            float e = saturate(1.0 + b.d / 0.060);

            // Festival wardrobe: mostly black, some faded, the odd white tee.
            float3 dye = mix(float3(0.030), float3(who.x, who.z, who.y) * 0.10 + 0.02,
                             step(0.50, who.w));
            dye = mix(dye, float3(0.20), step(0.92, who.w));
            float3 albedo = b.mat < 0.5 ? dye
                          : b.mat < 1.5 ? float3(0.020, 0.015, 0.012)
                          : mix(float3(0.060, 0.032, 0.020), float3(0.26, 0.155, 0.105), who.y);
            // Creases and hair, while they are big enough to see.
            float detail = smoothstep(0.020, 0.006, foot);
            if (detail > 0.0) {
                float3 at = b.mat > 0.5 && b.mat < 1.5 ? float3(90.0, 14.0, 1.0)
                                                       : float3(16.0, 9.0, 1.0);
                albedo *= mix(1.0, 0.45 + 1.1 * vnoise(p * at + who.x * 40.0), detail);
            }

            // The rig is overhead and in front of them, so it catches crowns,
            // shoulders and raised hands and leaves their backs alone.
            float crown = saturate(b.g.y) * e;
            float3 c = albedo * rig * (0.10 + 0.90 * crown * crown);

            // Light from the stage only reaches the camera where a body turns
            // away from us, so it draws a line round the top and sides and
            // leaves the back black. That line is the festival photograph.
            // Width is in metres, but never thinner than a pixel, so the far
            // rows keep a glint instead of losing it.
            float rim = smoothstep(-0.013 - foot * 1.2, 0.0, b.d);
            // Mostly along the tops: the stage is above them as well as beyond.
            float top = saturate(b.g.y * 0.75 + 0.25);
            float over = 0.05 + 0.95 * top * top;
            float3 back = d.glow.xyz * 3.6
                        + (d.colA.xyz + d.colB.xyz) * d.show.x * 0.13
                        + float3(1.0, 0.58, 0.26) * d.show.w * 0.9
                        + float3(0.8, 0.9, 1.0) * d.show.z * 0.3
                        + rig * 0.12;
            c += back * rim * over * toStage * (min(albedo, 0.16) + 0.060);
            c += albedo * (d.glow.xyz + (d.colA.xyz + d.colB.xyz) * 0.02) * 0.10 * toStage;

            // Scanner lines landing on people: small, hard, saturated.
            if (d.extra.w > 0.02) {
                for (int i = LASER0; i < BEAMS; ++i) {
                    float4 p0 = d.beam[i * 4];
                    float3 v = p - p0.xyz;
                    float s = dot(v, d.beam[i * 4 + 1].xyz);
                    float off2 = dot(v, v) - s * s;
                    float r = 0.020 + s * 0.0015;
                    if (s > 0.0 && off2 < r * r * 9.0) {
                        c += d.beam[i * 4 + 2].xyz * p0.w * exp(-off2 / (r * r)) * 4.0
                           * (albedo + 0.1);
                    }
                }
            }
            if (b.mat > 2.5) {
                // A phone, showing the stage back to us: a small bright strip of
                // screen and rig between black sky and black crowd.
                float2 v = b.g;
                float strip = smoothstep(0.42, 0.10, abs(v.y - 0.05));
                float beams = 0.5 + 0.5 * sin(v.x * 9.0 + v.y * 3.0 + who.x * 9.0);
                c = float3(0.010, 0.012, 0.018)
                  + strip * (d.glow.xyz * 3.0 + (d.colA.xyz * beams
                             + d.colB.xyz * (1.0 - beams)) * (0.10 + d.show.x * 0.35));
                c *= smoothstep(0.0, -0.006 - foot * 0.5, b.d);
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

        /// Everything solid, in linear light. Alpha is the distance to it.
        fragment float4 msSurface(VSOut in [[stage_in]],
                                  constant Uniforms &u [[buffer(0)]],
                                  constant Data &d [[buffer(1)]],
                                  texture2d<float> field [[texture(0)]])
        {
            float3 rd = viewRay(in.uv, u, d);
            // Axis-parallel rays put infinities in the slab tests.
            rd = select(rd, float3(1.0e-5), abs(rd) < 1.0e-5);
            float3 ro = d.camPos.xyz;
            float3 inv = 1.0 / rd;
            float px = 2.0 / (u.resolution.y * FOCAL);

            Hit h; h.t = BIG; h.n = float3(0); h.q = float3(0); h.kind = 0; h.id = 0.0;
            addStage(ro, rd, d, h);

            float3 col = float3(0.0);
            float T = 1.0;
            float tFirst = h.t;

            // --- the crowd, nearest first ------------------------------------
            float hands = d.extra.x, bob = d.extra.y;
            if (rd.z < -0.01) {
                // Above everyone's reach at the barrier means above all of them.
                float tEnd = (-6.1 - ro.z) / rd.z;
                bool misses = rd.y > 0.0 && ro.y > 3.2;
                int first = max(0, int(ceil((7.6 - (ro.z - 1.25)) / 0.76)));
                for (int k = first; k < 18 && !misses && T > 0.01; ++k) {
                    float z = 7.6 - float(k) * 0.76;
                    float t = (z - ro.z) / rd.z;
                    if (t <= 0.0 || t >= h.t || t > tEnd + 0.1) { continue; }
                    float3 p = ro + rd * t;
                    if (p.y < 0.0) { break; }
                    if (p.y > 3.2) { if (rd.y >= 0.0) { break; } continue; }
                    float4 who;
                    Body b = person(p.xy, float(k), bob, hands, who);
                    // Focus is on the stage, so the nearest people are soft.
                    float soft = px * t * 0.75 + 0.016 * saturate((4.5 - t) / 3.5);
                    float cov = smoothstep(soft, -soft, b.d);
                    // Ease people in as the camera drifts through the rows,
                    // or a whole line of backs would pop into frame.
                    cov *= smoothstep(1.25, 2.1, ro.z - z);
                    if (cov < 0.004) { continue; }
                    float toStage = 0.10 + 0.90 * smoothstep(8.5, -6.0, z);
                    col += shadePerson(b, p, who, fieldLight(field, p), toStage, px * t, d)
                         * cov * T;
                    T *= 1.0 - cov;
                    if (T < 0.5) { tFirst = min(tFirst, t); }
                }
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
                    float w = d.extra.y;
                    float2 q = float2(p.x, p.y - 2.8 + abs(sin(w)) * 0.03);
                    q.x -= sin(w * 0.5) * 0.03;
                    Body b; b.d = 9.0; b.g = float2(0, 1); b.mat = 0.0;
                    limb(q, float2(0, 0.6), float2(0, 1.28), 0.170, 0.0, b);
                    limb(q, float2(-0.13, 1.37), float2(0.13, 1.37), 0.080, 0.0, b);
                    limb(q, float2(0, 1.42), float2(0, 1.50), 0.055, 2.0, b);
                    ball(q, float2(0.01, 1.63), float2(0.86, 1.08), 0.108, 1.0, b);
                    limb(q, float2(-0.105, 1.63), float2(-0.105, 1.66), 0.036, 0.0, b);
                    limb(q, float2(0.125, 1.63), float2(0.125, 1.66), 0.036, 0.0, b);
                    limb(q, float2(-0.18, 1.35), float2(-0.33, 1.08), 0.050, 0.0, b);
                    limb(q, float2(-0.33, 1.08), float2(-0.16, 1.00), 0.040, 2.0, b);
                    // One hand on the mixer; the other goes up with the drop.
                    float r = d.show.y;
                    float2 el = mix(float2(0.33, 1.08), float2(0.31, 1.58), r);
                    float2 ha = mix(float2(0.18, 1.00),
                                    float2(0.27 + sin(w) * 0.05, 1.88), r);
                    limb(q, float2(0.18, 1.35), el, 0.050, 0.0, b);
                    limb(q, el, ha, 0.040, 2.0, b);
                    float cov = saturate(0.5 - b.d / (px * t));
                    if (cov > 0.004) {
                        float4 who = float4(0.2, 0.6, 0.2, 0.1);
                        float3 rig = (d.colB.xyz * (0.3 + d.show.x) + 0.25) * d.wall.w;
                        col += shadePerson(b, p, who, rig, 1.3, px * t, d) * cov * T;
                        T *= 1.0 - cov;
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
                                 texture2d<float> surface [[texture(1)]])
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
                                    texture2d<float> surface [[texture(1)]],
                                    texture2d<float> volume [[texture(2)]])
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
                float3 dir = d.beam[i * 4 + 1].xyz;
                float3 rel = p0.xyz + dir * 0.26 - ro;
                float z = dot(rel, d.camFwd.xyz);
                if (z < 0.5) { continue; }
                float2 c = float2(dot(rel, d.camRight.xyz), dot(rel, d.camUp.xyz))
                         * FOCAL / z;
                float2 q = ndc - c;
                float r2 = dot(q, q);
                if (r2 > 0.055) { continue; }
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
                                     texture2d<float> scene [[texture(3)]],
                                     texture2d<float> b0 [[texture(4)]],
                                     texture2d<float> b1 [[texture(5)]],
                                     texture2d<float> b2 [[texture(6)]],
                                     texture2d<float> b3 [[texture(7)]],
                                     texture2d<float> b4 [[texture(8)]])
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
