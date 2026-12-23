import Foundation

/// The picture behind ``EventHorizonScene``.
///
/// Lengths are in units of the hole's own radius. Light can orbit at 1.5, matter
/// cannot orbit steadily inside 3, and a ray aimed closer than 2.6 is lost.
extension EventHorizonScene {

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(RigShaders.canvas)
        \(RigShaders.noise)
        \(RigShaders.lens)
        \(Self.discShader)
        \(Self.rayShader)
        \(Self.bloom(0, first: true))
        \(Self.bloom(1, first: false))
        \(Self.bloom(2, first: false))
        \(Self.bloom(3, first: false))
        \(Self.finishShader)
        """
    }

    private static func bloom(_ level: Int, first: Bool) -> String {
        """
        fragment float4 ehBloom\(level)(VSOut in [[stage_in]],
                                 texture2d<float> src [[texture(\(level))]])
        {
            return float4(downsample(src, in.uv, \(first)), 1.0);
        }
        """
    }

    // MARK: - The disc

    private static var discShader: String {
        """
        constant int ROWS = \(rows);
        constant int COLUMNS = \(columns);
        constant int STRIDE = \(stride);
        constant float FALL = \(fallRows);
        constant float DISC_IN = 2.35;
        constant float DISC_OUT = 12.5;
        constant float TAU = 6.2831853;

        struct Data {
            float4 at;         // camera, clock
            float4 right;      // , newest row and the part of the next
            float4 up;         // , energy
            float4 forward;    // , dropness
            float4 beat;       // kick, bass, mids, treble
            float4 more;       // presence, seconds since the kick
        };

        /// What was playing `age` rows ago, in column `c`.
        static inline float heard(device const float *hist, constant Data &d, float age, float c)
        {
            float at = d.right.w - clamp(age, 1.0, float(ROWS) - 4.0);
            float f = floor(at);
            int a = (int(f) + ROWS) % ROWS, b = (a + 1) % ROWS;
            c = clamp(c, 0.0, float(COLUMNS) - 1.001);
            int k = int(c);
            float g = c - float(k);
            float x = mix(hist[a * STRIDE + k], hist[a * STRIDE + k + 1], g);
            float y = mix(hist[b * STRIDE + k], hist[b * STRIDE + k + 1], g);
            return mix(x, y, at - f);
        }

        static inline float heardAt(device const float *hist, constant Data &d, float age, int k)
        {
            float at = d.right.w - clamp(age, 1.0, float(ROWS) - 4.0);
            float f = floor(at);
            int a = (int(f) + ROWS) % ROWS, b = (a + 1) % ROWS;
            return mix(hist[a * STRIDE + k], hist[b * STRIDE + k], at - f);
        }

        /// Noise that joins up with itself round the disc.
        static inline float wrapNoise(float2 p, int around, float seed)
        {
            float2 i = floor(p), f = p - i;
            f = f * f * (3.0 - 2.0 * f);
            float y0 = float(((int(i.y) % around) + around) % around);
            float y1 = float((int(y0) + 1) % around);
            float a = hash2(float2(i.x + seed, y0)), b = hash2(float2(i.x + 1.0 + seed, y0));
            float c = hash2(float2(i.x + seed, y1)), e = hash2(float2(i.x + 1.0 + seed, y1));
            return mix(mix(a, b, f.x), mix(c, e, f.x), f.y);
        }

        /// Threads of gas, each going round at its own radius's speed.
        ///
        /// Left to run, that winds them ever tighter until they are finer than a
        /// pixel. So there are two sets, each unwound and started again while
        /// the other is showing.
        static inline float threads(float r, float turn, float clock)
        {
            float speed = 1.55 / (r * sqrt(r));
            float depth = log(r) * 15.0;
            float sum = 0.0;
            for (int s = 0; s < 2; ++s) {
                float at = clock / 14.0 + float(s) * 0.5;
                float t = fract(at);
                float round01 = turn - speed * (t - 0.5) * 14.0 * 0.62;
                float seed = floor(at) * 7.0 + float(s) * 131.0;
                float n = wrapNoise(float2(depth, round01 * 9.0), 9, seed) * 0.46
                        + wrapNoise(float2(depth * 2.3, round01 * 21.0), 21, seed + 40.0) * 0.32
                        + wrapNoise(float2(depth * 5.1, round01 * 46.0), 46, seed + 80.0) * 0.22;
                sum += n * (1.0 - abs(2.0 * t - 1.0));
            }
            return sum;
        }

        /// Ember, amber, gold, white, and then the blue of something hotter.
        static inline float3 heat(float t)
        {
            float3 c = mix(float3(0.55, 0.045, 0.012), float3(1.0, 0.24, 0.035), smoothstep(0.0, 0.32, t));
            c = mix(c, float3(1.0, 0.56, 0.18), smoothstep(0.28, 0.62, t));
            c = mix(c, float3(1.0, 0.86, 0.66), smoothstep(0.58, 0.95, t));
            return mix(c, float3(0.62, 0.80, 1.18), smoothstep(0.95, 1.6, t));
        }

        /// Light and thickness of the disc where a ray goes through it.
        static inline float4 disc(float3 q, float3 v, device const float *hist, constant Data &d)
        {
            float r = length(q.xz);
            if (r < DISC_IN || r > DISC_OUT) { return float4(0.0); }
            float in01 = (r - DISC_IN) / (DISC_OUT - DISC_IN);
            float turn = atan2(q.z, q.x) / TAU;
            float age = FALL * (1.0 - pow(in01, 1.25));

            // Two arms, each with the spectrum out and back across it.
            float wind = turn * 2.0 - 1.25 * log(r / DISC_IN) - d.at.w * 0.035;
            float c = abs(fract(wind) * 2.0 - 1.0);
            float tone = heard(hist, d, age, c * float(COLUMNS - 1));
            float kick = heardAt(hist, d, age, COLUMNS);
            float loud = heardAt(hist, d, age, COLUMNS + 1);

            float gas = threads(r, turn, d.at.w);
            float strand = smoothstep(0.22, 0.78, gas);
            float edge = smoothstep(0.0, 0.07, in01) * smoothstep(1.0, 0.45, in01 + (gas - 0.5) * 0.5);

            // How fast this part of the disc comes at us, and what that does.
            float3 dir = normalize(v);
            float3 way = float3(-q.z, 0.0, q.x) / r;
            float beta = sqrt(0.5 / (r - 0.9));
            float shift = sqrt(1.0 - beta * beta) / (1.0 + beta * dot(way, dir))
                        * sqrt(1.0 - 1.0 / r) * 1.12;

            float hot = pow(DISC_IN / r, 0.80);
            float now = smoothstep(0.30, 0.0, in01) * d.beat.x;
            float light = hot * hot * (0.10 + 0.55 * d.up.w)
                        * (0.45 + 0.85 * strand)
                        + tone * (0.12 + 0.88 * hot) * (0.30 + 0.70 * strand) * 1.05
                        + kick * loud * (0.18 + 0.60 * hot) * (0.45 + 0.55 * strand) * 0.75
                        + now * hot * 1.0;
            float beam = pow(clamp(shift, 0.0, 2.0), 2.2);
            float t = (0.05 + 0.60 * hot + tone * 0.20 + now * 0.22 + d.forward.w * 0.06)
                    * (0.35 + 0.65 * shift);
            float3 tint = heat(t);
            // The top of the spectrum burns blue whatever its temperature.
            tint = mix(tint, float3(0.26, 0.52, 1.25), smoothstep(0.45, 1.0, c) * tone * 0.62);

            float path = 1.0 / max(abs(dir.y), 0.16);
            float thick = 1.0 - exp(-edge * (0.35 + 1.5 * strand) * path * 0.62);
            return float4(tint * light * beam * edge * 1.75, thick);
        }
        """
    }

    // MARK: - The light

    private static var rayShader: String {
        """
        static inline float3 stars(float3 dir, float many, float px, float seed, float shimmer,
                                   float clock)
        {
            float3 q = dir * many;
            float3 id = floor(q);
            float3 sum = float3(0.0);
            float pick = hash3(int3(id) + int(seed));
            if (pick > 0.30) { return sum; }
            float a = hash3(int3(id) + int(seed) + 71), b = hash3(int3(id.yzx) + int(seed) + 133);
            float c = hash3(int3(id.zxy) + int(seed) + 199);
            float3 at = normalize(id + 0.25 + 0.5 * float3(a, b, c));
            float off = length(cross(dir, at)) * many;
            float size = max(0.030, px * many * 0.75);
            float mag = pow(1.0 - pick / 0.30, 5.0);
            float flick = 1.0 - shimmer * 0.6 * (0.5 + 0.5 * sin(clock * (3.0 + a * 6.0) + b * 40.0));
            float3 tint = mix(float3(1.0, 0.78, 0.58), float3(0.66, 0.80, 1.0), smoothstep(0.2, 0.8, c));
            return tint * exp(-off * off / (size * size)) * (0.10 + 2.6 * mag) * flick
                 * min(0.0012 / (size * size), 1.3);
        }

        static inline float3 sky(float3 dir, float px, constant Data &d)
        {
            float3 c = stars(dir, 26.0, px, 3.0, d.beat.w, d.at.w)
                     + stars(dir, 57.0, px, 11.0, d.beat.w, d.at.w) * 0.55;
            // A band of far-off dust, only just there.
            float lane = dot(dir, normalize(float3(0.35, 0.80, -0.30)));
            float cloud = vnoise(dir * 3.1) * 0.6 + vnoise(dir * 7.3 + 5.0) * 0.4;
            float band = exp(-lane * lane * 7.0) * smoothstep(0.30, 0.85, cloud);
            c += mix(float3(0.030, 0.040, 0.095), float3(0.085, 0.035, 0.070), vnoise(dir * 2.0 + 9.0))
               * band * (0.55 + d.up.w * 0.45);
            return c;
        }

        /// Follow one ray until the hole has it or it gets away.
        static inline float3 follow(float3 dir, float px, device const float *hist, constant Data &d)
        {
            float3 p = d.at.xyz, v = dir;
            float3 spin = cross(p, v);
            float h2 = dot(spin, spin);
            float3 col = float3(0.0);
            float through = 1.0;
            float jet = d.forward.w * d.forward.w;
            float r2 = dot(p, p);
            float r = sqrt(r2);
            float3 pull = p * (-1.5 * h2 / (r2 * r2 * r));
            bool lost = false;
            int times = 0;

            for (int i = 0; i < 110; ++i) {
                float dt = r * (r < 4.5 ? 0.075 : 0.12);
                v += pull * dt * 0.5;
                float3 n = p + v * dt;
                r2 = dot(n, n);
                r = sqrt(r2);
                pull = n * (-1.5 * h2 / (r2 * r2 * r));

                // Glow just off the disc, summed exactly along the step so that
                // no step edges show.
                float rho = length((p.xz + n.xz) * 0.5);
                if (rho > 1.6 && rho < DISC_OUT + 2.0) {
                    float H = 0.05 + rho * 0.050;
                    float f0 = sign(p.y) * H * (1.0 - exp(-abs(p.y) / H));
                    float f1 = sign(n.y) * H * (1.0 - exp(-abs(n.y) / H));
                    float dy = n.y - p.y;
                    float len = length(n - p);
                    float glow = abs(dy) > 1e-4 ? (f1 - f0) / dy * len
                                                : exp(-abs(p.y) / H) * len;
                    float fade = smoothstep(1.6, 3.2, rho) * smoothstep(DISC_OUT + 2.0, 5.0, rho);
                    col += through * heat(0.55 * pow(DISC_IN / rho, 0.6) + 0.06) * glow * fade
                         * (0.010 + 0.050 * d.up.w + 0.045 * d.beat.x) * pow(3.0 / rho, 1.3);
                }

                // The jets, each a soft column up from a pole.
                if (jet > 0.004) {
                    float3 s = n - p;
                    float a = dot(s.xz, s.xz);
                    float near = a > 1e-6 ? clamp(-dot(p.xz, s.xz) / a, 0.0, 1.0) : 0.5;
                    float3 m = p + s * near;
                    float high = abs(m.y);
                    float wide = 0.10 + high * 0.050;
                    float off = dot(m.xz, m.xz) / (wide * wide);
                    if (off < 9.0 && high > 0.9) {
                        float k = sqrt(a) / wide;
                        float t0 = a > 1e-6 ? -dot(p.xz, s.xz) / a : 0.5;
                        float span = k > 0.02
                            ? (tanh(1.2 * (1.0 - t0) * k) + tanh(1.2 * t0 * k)) * 0.886 / k : 1.0;
                        float3 c = p + s * t0;
                        float away = k > 0.02 ? dot(c.xz, c.xz) / (wide * wide) : off;
                        float carried = heardAt(hist, d, high * 4.2, COLUMNS);
                        float knots = 0.45 + 0.55 * vnoise(float3(m.xz * 2.0, m.y * 1.3 - sign(m.y) * d.at.w * 5.0));
                        float e = (0.62 * exp(-away) + 0.9 * exp(-away * 7.0)) * span * length(s) * smoothstep(0.9, 1.9, high)
                                * exp(-high * 0.15) * (0.30 + carried * 1.5) * knots;
                        col += through * jet * e * mix(float3(0.50, 0.70, 1.25), float3(0.42, 0.22, 1.10),
                                                       smoothstep(2.0, 11.0, high)) * 1.05;
                    }
                }

                if (p.y * n.y < 0.0) {
                    float3 q = mix(p, n, p.y / (p.y - n.y));
                    float4 hit = disc(q, v, hist, d);
                    // The third and later images of the disc are thinner than a
                    // pixel and would come out as a dashed line.
                    col += through * hit.rgb * hit.a * (times < 2 ? 1.0 : 0.22);
                    ++times;
                    through *= 1.0 - hit.a * 0.94;
                    if (through < 0.01) { break; }
                }
                p = n;
                v += pull * dt * 0.5;
                if (r < 1.02) { lost = true; break; }
                if (r > 21.0 && dot(p, v) > 0.0) { break; }
            }
            // A ray still circling when the steps run out is as good as lost.
            if (!lost && r > 6.0) { col += through * sky(normalize(v), px, d); }
            return col;
        }

        fragment float4 ehScene(VSOut in [[stage_in]],
                                constant Uniforms &u [[buffer(0)]],
                                constant Data &d [[buffer(1)]],
                                device const float *hist [[buffer(2)]])
        {
            // The pass may be drawn at any size, so its pixel comes from the uv.
            float aspect = u.resolution.x / u.resolution.y;
            float2 q = float2(in.uv.x - 0.5, 0.5 - in.uv.y) * float2(aspect, 1.0);
            float focal = 1.28 * clamp(aspect / 1.6, 0.42, 1.0);
            float one = max(abs(dfdy(in.uv.y)), 1e-5);
            float px = one / focal;

            float3 dir = normalize(d.right.xyz * q.x + d.up.xyz * q.y + d.forward.xyz * focal);
            float3 miss = cross(d.at.xyz, dir);
            float b = length(miss);
            // Round the edge of the shadow the picture is finer than a pixel.
            if (abs(b - 2.72) < 0.30) {
                float3 sum = float3(0.0);
                float total = 0.0;
                const float2 tap[4] = { float2(-0.125, -0.375), float2(0.375, -0.125),
                                        float2(0.125, 0.375), float2(-0.375, 0.125) };
                for (int i = 0; i < 4; ++i) {
                    float2 k = q + tap[i] * one;
                    float3 c = follow(normalize(d.right.xyz * k.x + d.up.xyz * k.y
                                                + d.forward.xyz * focal), px, hist, d);
                    // One very bright sample in four is a jagged edge again.
                    float w = 1.0 / (1.0 + max(c.r, max(c.g, c.b)) * 0.5);
                    sum += c * w;
                    total += w;
                }
                return float4(sum / total, 1.0);
            }
            return float4(min(follow(dir, px, hist, d), 40.0), 1.0);
        }
        """
    }

    // MARK: - The lens

    private static var finishShader: String {
        """
        /// Catmull-Rom, which keeps edges that a plain stretch would soften, held
        /// within what is nearby so that bright threads do not get dark outlines.
        static inline float3 enlarge(texture2d<float> tex, float2 uv)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 size = float2(tex.get_width(), tex.get_height());
            float2 at = uv * size, mid = floor(at - 0.5) + 0.5, f = at - mid;
            float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
            float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
            float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
            float2 w3 = f * f * (-0.5 + 0.5 * f);
            float2 w12 = w1 + w2;
            float2 x[3] = { (mid - 1.0) / size, (mid + w2 / w12) / size, (mid + 2.0) / size };
            float2 w[3] = { w0, w12, w3 };
            float3 sum = float3(0.0), lo = float3(1e6), hi = float3(0.0);
            for (int j = 0; j < 3; ++j) {
                for (int i = 0; i < 3; ++i) {
                    float3 c = tex.sample(s, float2(x[i].x, x[j].y)).rgb;
                    sum += c * w[i].x * w[j].y;
                    lo = min(lo, c); hi = max(hi, c);
                }
            }
            return clamp(sum, lo, hi);
        }

        static inline float3 smear(texture2d<float> src, float2 uv, float step)
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float3 c = float3(0.0);
            float total = 0.0;
            for (int i = -7; i <= 7; ++i) {
                float w = exp(-float(i * i) * 0.045);
                c += src.sample(s, uv + float2(float(i) * step, 0.0)).rgb * w;
                total += w;
            }
            return c / total;
        }

        fragment float4 ehStreak0(VSOut in [[stage_in]], texture2d<float> src [[texture(2)]])
        {
            float3 c = smear(src, in.uv, 0.0055);
            return float4(max(c - 0.9, 0.0), 1.0);
        }

        fragment float4 ehStreak1(VSOut in [[stage_in]], texture2d<float> src [[texture(5)]])
        {
            return float4(smear(src, in.uv, 0.026), 1.0);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     texture2d<float> scene [[texture(0)]],
                                     texture2d<float> b0 [[texture(1)]],
                                     texture2d<float> b1 [[texture(2)]],
                                     texture2d<float> b2 [[texture(3)]],
                                     texture2d<float> b3 [[texture(4)]],
                                     texture2d<float> streak [[texture(6)]])
        {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float3 col = float(scene.get_height()) < u.resolution.y - 1.5
                       ? enlarge(scene, in.uv) : scene.sample(s, in.uv).rgb;
            float3 bloom = bicubic(b0, in.uv) * 0.32 + bicubic(b1, in.uv) * 0.28
                         + bicubic(b2, in.uv) * 0.23 + bicubic(b3, in.uv) * 0.17;
            // A lens spreads light over everything, but the hole has to stay the
            // darkest thing in the picture or it stops being one.
            float keep = 0.35 + 0.65 * smoothstep(0.0, 0.10, dot(col, float3(0.33)));
            col += bloom * keep * (0.13 + d.beat.x * 0.06);
            col += bicubic(streak, in.uv) * float3(0.42, 0.60, 1.0) * keep * (0.03 + 0.09 * d.forward.w);
            float2 q = in.uv - 0.5;
            col *= 1.0 - dot(q, q) * 0.62;

            // The same film as Mainstage and Beamwork, keeping the hue of the fire.
            col *= 1.15;
            float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
            float3 film = saturate((col * (2.51 * col + 0.03)) / (col * (2.43 * col + 0.59) + 0.14));
            float lit = saturate((luma * (2.51 * luma + 0.03)) / (luma * (2.43 * luma + 0.59) + 0.14));
            col = mix(film, saturate(col * (lit / max(luma, 1.0e-4))), 0.55);
            col = pow(col, float3(1.0 / 2.2));
            float n = hash2(in.position.xy + float2(fract(d.at.w) * 91.0, 0.0)) - 0.5;
            col = max(col + n / 255.0, 0.0);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
