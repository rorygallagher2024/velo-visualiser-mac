/// Shader source shared by the visuals built around a lighting rig.
///
/// ``MainstageScene`` and ``BeamworkScene`` are different places lit by the same
/// equipment: box truss, moving heads, scanners, haze, and a camera whose lens
/// blooms. The pieces that are the equipment live here. The pieces that are the
/// place stay with the scene.
///
/// Each is a run of Metal functions to paste into `shaderSource`, in the order
/// they are declared here. A scene must first define `BIG`, `FOCAL` and a `Data`
/// whose `camRight`, `camUp` and `camFwd` are the camera's axes.
enum RigShaders {

    /// The vertex stage for a scene with passes.
    static let canvas = """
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
        """

    /// The view ray through a point on the canvas.
    static let camera = """
        static inline float3 viewRay(float2 uv, constant Uniforms &u, constant Data &d)
        {
            float2 ndc = float2(uv.x, 1.0 - uv.y) * 2.0 - 1.0;
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            return normalize(d.camRight.xyz * (ndc.x * aspect)
                           + d.camUp.xyz * ndc.y
                           + d.camFwd.xyz * FOCAL);
        }
        """

    /// Hashes and value noise.
    static let noise = """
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
        """

    /// Ray against box and cylinder, keeping the nearest.
    static let solids = """
        struct Hit {
            float t;
            float3 n;
            float3 q;      // position in the object's own frame
            int kind;
            float id;
        };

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
        """

    /// Box truss, composited by coverage so distant tube does not boil.
    static let truss = """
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

    /// Beams in haze, and lasers.
    static let air = """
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
        """

    /// What the camera does to the picture: bloom and edges.
    static let lens = """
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
        """
}
