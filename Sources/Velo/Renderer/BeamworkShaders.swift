import Foundation

/// The picture behind ``BeamworkScene``.
///
/// 0. `bwSurface`. The hall and everything bolted to it, ray traced
///    analytically, in linear light, with distance in alpha.
/// 1. `bwAir`, half size. Beams, laser sheets and tunnels, and the haze.
/// 2. `bwMirror`, a third. The same hall and the same air seen from under the
///    floor. A real reflection, not the frame flipped over, so a beam sweeping
///    toward you sweeps the other way in the wet concrete. It can be small
///    because concrete is never a perfect mirror.
/// 3. `bwSmear`, a sixth. That reflection as damp, rather than standing, water
///    gives it back.
/// 4. `bwComposite`. Air over surfaces, the floor's reflection, and the things
///    too fine for half size: laser lines and lens flares.
/// 5. `bwBloom0…3`, then `veloFragment` exposes and grades.
///
/// **The laser sheets are the point of it.** A scanner drawing a line fast
/// enough stands in the smoke as a surface, and what you see is a slice through
/// the smoke: every curl in it, moving. That is one intersection per sheet and
/// a few looks at the noise, which is far cheaper than it looks.
extension BeamworkScene {

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.commonShader)
        \(RigShaders.canvas)
        \(RigShaders.camera)
        \(RigShaders.noise)
        \(RigShaders.solids)
        \(RigShaders.truss)
        \(RigShaders.air)
        \(RigShaders.lens)
        \(Self.hallShader)
        \(Self.airShader)
        \(Self.passShader)
        \((0..<4).map(Self.bloomPass).joined(separator: "\n"))
        """
    }

    private static func bloomPass(_ level: Int) -> String {
        """
        fragment float4 bwBloom\(level)(VSOut in [[stage_in]],
                                 texture2d<float> src [[texture(\(level + 4))]])
        {
            return float4(downsample(src, in.uv, \(level == 0 ? "true" : "false")), 1.0);
        }
        """
    }

    private static var commonShader: String {
        """
        constant int HEADS = \(heads);
        constant int ROWS = \(rows);
        constant int FIGURES = \(figures);
        constant int LINES = \(lines);
        constant float FOCAL = \(focal);
        constant float BAY = \(bay);
        constant float ROW0 = \(firstRow);
        constant float BIG = 1.0e9;

        // The hall, in metres.
        constant float WALL = 9.0;
        constant float ROOF = 8.4;
        constant float BACK = -22.0;
        constant float COLUMN = 0.55;      // how far columns stand off the wall
        constant float DECK_IN = 6.9;      // inner edge of the gantries
        constant float DECK_LO = 3.52;
        constant float DECK_HI = 3.66;

        struct Data {
            float4 camPos;     // xyz, clock
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float4 audio;      // presence, kick, mid, treble
            float4 timing;     // pulse, haze, beatPhase, beatIndex
            float4 show;       // energy, dropness, strobe, line lasers
            float4 colA;
            float4 colB;
            float4 lineCol;
            float4 head[HEADS * 4];
            float4 figure[FIGURES * 4];
            float4 ray[LINES];
        };
        """
    }

    // MARK: - The hall

    private static var hallShader: String {
        """
        constant int K_FLOOR = 1, K_WALL = 2, K_COLUMN = 3, K_ROOF = 4, K_BACK = 5,
                     K_DECK = 6, K_HEAD = 7, K_LENS = 8, K_BOX = 9;

        static inline void take(thread Hit &h, float t, float3 n, int kind, float3 q)
        {
            if (t > 0.0 && t < h.t) { h.t = t; h.n = n; h.kind = kind; h.q = q; h.id = 0.0; }
        }

        /// Base, yoke and barrel, all following the beam.
        static inline void addHeads(float3 ro, float3 rd, constant Data &d, thread Hit &h)
        {
            const float3 M = float3(0, 1, 0);
            for (int i = 0; i < HEADS; ++i) {
                float3 P = d.head[i * 4].xyz;
                float3 toP = P - ro;
                float along = dot(toP, rd);
                if (along > h.t + 0.7 || dot(toP, toP) - along * along > 0.36) { continue; }
                float3 D = d.head[i * 4 + 1].xyz;
                float3 X = cross(D, M);
                float xl = length(X);
                X = xl > 0.02 ? X / xl : float3(1, 0, 0);
                float3 Z = cross(X, M);
                float4 b = cylinderHit(ro, rd, P - D * 0.20, P + D * 0.24, 0.165);
                if (b.x > 0.0 && b.x < h.t) {
                    h.t = b.x; h.n = b.yzw; h.id = float(i);
                    h.q = ro + rd * b.x - P;
                    h.kind = dot(b.yzw, D) > 0.9 ? K_LENS : K_HEAD;
                }
                addObb(-toP - (X * 0.205 + M * 0.13), rd, X, M, Z,
                       float3(0.028, 0.20, 0.075), K_HEAD, h);
                addObb(-toP - (X * -0.205 + M * 0.13), rd, X, M, Z,
                       float3(0.028, 0.20, 0.075), K_HEAD, h);
                addObb(-toP - M * 0.40, rd, X, M, Z, float3(0.235, 0.085, 0.17), K_HEAD, h);
            }
        }

        static inline void addHall(float3 ro, float3 rd, float3 inv, constant Data &d,
                                   thread Hit &h)
        {
            float t = ((rd.y < 0.0 ? 0.0 : ROOF) - ro.y) * inv.y;
            take(h, t, float3(0, -sign(rd.y), 0), rd.y < 0.0 ? K_FLOOR : K_ROOF, ro + rd * t);
            if (rd.z < 0.0) {
                t = (BACK - ro.z) * inv.z;
                take(h, t, float3(0, 0, 1), K_BACK, ro + rd * t);
            }
            // One side wall, the one this ray is heading for, and its columns.
            // They repeat, so the ray is asked which column it would meet
            // first, rather than each column whether it was met.
            float s = rd.x < 0.0 ? -1.0 : 1.0;
            float tFace = (s * (WALL - COLUMN) - ro.x) * inv.x;
            float tWall = (s * WALL - ro.x) * inv.x;
            take(h, tWall, float3(-s, 0, 0), K_WALL, ro + rd * tWall);
            if (tFace > 0.0 && tFace < h.t) {
                float z = ro.z + rd.z * tFace;
                float c = round((z - ROW0) / BAY) * BAY + ROW0;
                if (abs(z - c) < 0.20) {
                    take(h, tFace, float3(-s, 0, 0), K_COLUMN, ro + rd * tFace);
                } else {
                    float dir = rd.z < 0.0 ? -1.0 : 1.0;
                    float next = (dir < 0.0 ? floor((z - ROW0) / BAY) : ceil((z - ROW0) / BAY))
                               * BAY + ROW0;
                    float tSide = (next - dir * 0.20 - ro.z) * inv.z;
                    if (tSide < tWall) {
                        take(h, tSide, float3(0, 0, -dir), K_COLUMN, ro + rd * tSide);
                    }
                }
            }
            // Gantries down both sides.
            addBox(ro, rd, float3(s > 0.0 ? DECK_IN : -WALL, DECK_LO, BACK),
                   float3(s > 0.0 ? WALL : -DECK_IN, DECK_HI, 14.0), K_DECK, h);
            // Scanner housings on their shelf at the far end.
            if (boxMaybe(ro, inv, float3(-5.6, 4.4, -21.4), float3(5.6, 5.5, -20.6), h.t)) {
                addBox(ro, rd, float3(-5.5, 5.02, -21.2), float3(-4.9, 5.38, -20.65), K_BOX, h);
                addBox(ro, rd, float3(4.9, 5.02, -21.2), float3(5.5, 5.38, -20.65), K_BOX, h);
                addBox(ro, rd, float3(-0.3, 4.52, -21.2), float3(0.3, 4.88, -20.85), K_BOX, h);
            }
            if (boxMaybe(ro, inv, float3(-5.9, 4.9, -15.6), float3(5.9, 5.95, 5.6), h.t)) {
                addHeads(ro, rd, d, h);
            }
        }

        /// What the heads put on a surface: every cone it falls inside.
        static inline float3 headLight(float3 p, float3 n, constant Data &d)
        {
            float3 e = float3(0.0);
            for (int i = 0; i < HEADS; ++i) {
                float4 p0 = d.head[i * 4];
                if (p0.w < 0.01) { continue; }
                float4 p1 = d.head[i * 4 + 1];
                float3 v = p - p0.xyz;
                float s = dot(v, p1.xyz);
                if (s < 0.3) { continue; }
                float R = 0.085 + p1.w * s;
                float q = (dot(v, v) - s * s) / (R * R);
                float3 c = d.head[i * 4 + 2].xyz * p0.w;
                // The spot itself, and the light it bounces round itself.
                e += c * (saturate(-dot(n, p1.xyz)) * smoothstep(1.2, 0.5, q) / (R * R + 0.06)
                          * 0.9 + 0.10 / (1.0 + (dot(v, v) - s * s) * 2.0) / (1.0 + s * 0.12));
            }
            return e;
        }

        /// A tube on every column: level along its length, and down the hall.
        static inline float3 tubeColour(float z, float y, constant Data &d)
        {
            float row = (ROW0 - z) / BAY;
            // The same trip down the hall the chase makes, so a kick is seen
            // leaving the back wall and arriving.
            float d1 = (1.0 - d.timing.z) * 8.0 - 1.0 - row;
            float run = exp(-d1 * d1 * 0.9);
            float fill = smoothstep(0.02, -0.02, y / 7.4 - d.audio.y * 1.1);
            float on = smoothstep(0.02, 0.22, d.show.x);
            float3 c = mix(d.colB.xyz, d.colA.xyz, saturate(y / 7.4));
            return c * on * (0.035 + run * (0.30 + d.audio.y * 0.9) + fill * 0.16);
        }

        static inline float3 roomLight(float3 p, float3 n, constant Data &d)
        {
            // Nearest tube, and the general spill of the show on the haze.
            float c = round((p.z - ROW0) / BAY) * BAY + ROW0;
            float s = p.x < 0.0 ? -1.0 : 1.0;
            float3 to = float3(s * (WALL - COLUMN - 0.10), clamp(p.y, 0.4, 7.4), c) - p;
            float r2 = dot(to, to);
            float lam = 0.35 + 0.65 * saturate(dot(n, to) / sqrt(r2 + 1.0e-4));
            float3 e = tubeColour(c, 1.4, d) * lam * 0.42 / (0.25 + r2);
            e += (d.colA.xyz + d.colB.xyz) * (d.show.x * 0.020 + d.audio.y * d.show.x * 0.030);
            e += float3(0.8, 0.9, 1.0) * d.show.z * 0.05;
            // The windows at the far end, moonlit.
            float3 w = float3(clamp(p.x, -4.5, 4.5), 4.5, BACK) - p;
            float w2 = dot(w, w);
            e += float3(0.10, 0.17, 0.30) * saturate(dot(n, w) / sqrt(w2 + 0.01) * 0.8 + 0.2)
               * 3.0 / (8.0 + w2);
            return e + float3(0.0016, 0.0022, 0.0038);
        }

        static inline float3 shade(thread const Hit &h, float3 ro, float3 rd, constant Data &d)
        {
            float3 p = ro + rd * h.t;
            if (h.kind == K_LENS) {
                int i = int(h.id);
                float3 D = d.head[i * 4 + 1].xyz;
                float r = length(h.q - D * dot(h.q, D)) / 0.165;
                float into = pow(saturate(-dot(D, rd)), 3.0);
                float3 c = d.head[i * 4 + 2].xyz * d.head[i * 4].w;
                return float3(0.006) + c * smoothstep(0.92, 0.70, r)
                     * (3.0 + 26.0 * into * exp(-r * r * 2.5));
            }
            float3 e = headLight(p, h.n, d) + roomLight(p, h.n, d);
            float3 a = float3(0.10);
            if (h.kind == K_FLOOR) {
                // Poured slabs, stained, with the joints between them. The wet
                // is added later, by the pass that has the reflection.
                float n = vnoise(float3(p.xz * 0.55, 1.0)) * 0.6
                        + vnoise(float3(p.xz * 2.7, 4.0)) * 0.28
                        + vnoise(float3(p.xz * 11.0, 7.0)) * 0.12;
                a = float3(0.105, 0.100, 0.094) * (0.45 + 0.95 * n);
                float2 j = abs(fract(p.xz / float2(4.5, 4.0) + float2(0.0, 0.25)) - 0.5)
                         * float2(4.5, 4.0);
                j = float2(2.25, 2.0) - j;
                float w = 0.012 + h.t * 0.0012;
                a *= 1.0 - 0.6 * smoothstep(w * 1.6, w * 0.4, min(j.x, j.y)) / (1.0 + h.t * 0.05);
                // A walkway line down each side, worn through in places.
                float lane = abs(abs(p.x) - 6.2) - 0.05;
                float worn = smoothstep(0.34, 0.52, vnoise(float3(p.xz * 6.0, 2.0)));
                a = mix(a, float3(0.34, 0.24, 0.045), smoothstep(w, 0.0, lane) * worn * 0.75);
            } else if (h.kind == K_WALL) {
                // Painted brick to shoulder height, bare above.
                float2 b = float2(p.z / 0.24, p.y / 0.085);
                b.x += 0.5 * fmod(floor(b.y), 2.0);
                float tone = hash2(b);
                float2 g = abs(fract(b) - 0.5);
                float far = saturate(1.4 - h.t * 0.07);
                float mortar = smoothstep(0.40, 0.48, max(g.x + 0.03, g.y)) * far;
                float grime = vnoise(float3(p.zy * 0.7, 3.0)) * 0.7
                            + vnoise(float3(p.z * 3.0, p.y * 0.5, 9.0)) * 0.3;
                float3 brick = mix(float3(0.120, 0.062, 0.046), float3(0.150, 0.092, 0.070), tone);
                brick = mix(brick, float3(0.090, 0.098, 0.102), smoothstep(2.12, 2.06, p.y));
                a = brick * (0.35 + 0.95 * grime) * (1.0 - 0.45 * mortar);
            } else if (h.kind == K_COLUMN) {
                float web = abs(h.n.x) > 0.5 ? 1.0 : 0.6;
                float rust = vnoise(float3(p.z * 2.0, p.y * 1.3, p.x * 2.0));
                a = mix(float3(0.075, 0.080, 0.084), float3(0.120, 0.058, 0.030),
                        smoothstep(0.55, 0.80, rust)) * web;
            } else if (h.kind == K_ROOF) {
                // Corrugated sheet over purlins, nearly lost in the dark.
                float rib = 0.6 + 0.4 * cos(p.x * 18.0) * saturate(1.3 - h.t * 0.08);
                float beam = smoothstep(0.24, 0.20, abs(fract((p.z - ROW0) / BAY + 0.5) - 0.5) * BAY);
                a = float3(0.030, 0.032, 0.036) * rib * (1.0 - 0.6 * beam);
            } else if (h.kind == K_BACK) {
                a = float3(0.080, 0.070, 0.064) * (0.5 + 0.8 * vnoise(float3(p.xy * 1.1, 2.0)));
                // Three tall steel windows, small panes, some of them out.
                float bay3 = clamp(round(p.x / 3.7), -1.0, 1.0);
                float2 q = float2(p.x - bay3 * 3.7, p.y - 4.55);
                float2 b = abs(q) - float2(1.45, 2.35);
                float arch = length(float2(q.x, max(q.y - 1.6, 0.0) * 1.9)) - 1.45;
                if (max(max(b.x, b.y), arch) < 0.0) {
                    float2 cell = q / float2(0.483, 0.47);
                    float2 g = abs(fract(cell) - 0.5);
                    float frame = smoothstep(0.445, 0.475, max(g.x, g.y));
                    float pane = hash2(floor(cell) + bay3 * 31.0 + 50.0);
                    float dirt = 0.4 + 0.6 * vnoise(float3(p.xy * 2.1, 5.0));
                    float3 sky = mix(float3(0.030, 0.052, 0.095), float3(0.060, 0.090, 0.150),
                                     saturate(q.y * 0.2 + 0.5));
                    // On a drop there is somebody outside with a very large
                    // lamp. There always is.
                    float3 out_ = sky * (pane > 0.93 ? 2.0 : 0.35 + 0.65 * pane) * dirt
                                + mix(d.colB.xyz, float3(1.0), 0.15)
                                * (d.show.y * (0.04 + 0.16 * d.timing.x)) * dirt * (0.6 + 0.4 * pane);
                    return mix(out_, float3(0.002), frame);
                }
            } else if (h.kind == K_DECK) {
                a = float3(0.070, 0.073, 0.078) * (0.7 + 0.3 * step(0.5, fract(p.z * 0.5)));
            } else {
                a = float3(0.030, 0.031, 0.034);
                e += pow(saturate(1.0 + dot(rd, h.n)), 4.0) * 0.5 * (d.colA.xyz + d.colB.xyz)
                   * d.show.x * 0.4;
            }
            return a * e;
        }

        /// Everything thin enough to need coverage rather than a hit: tubes,
        /// handrails and truss, nearest first.
        static inline void addFine(float3 ro, float3 rd, float3 inv, float px, float tMax,
                                   constant Data &d,
                                   thread float3 &col, thread float &T, thread float &tFirst)
        {
            float s = rd.x < 0.0 ? -1.0 : 1.0;
            // Handrail along the gantry.
            float t = (s * DECK_IN - ro.x) * inv.x;
            if (t > 0.0 && t < tMax + 0.02) {
                float3 p = ro + rd * t;
                // A strip of light let into the edge, the length of the hall.
                float strip = saturate(0.5 - (abs(p.y - 3.59) - 0.028) / (px * t));
                if (strip > 0.004) {
                    float on = smoothstep(0.02, 0.20, d.show.x);
                    col += d.colA.xyz * on * (0.14 + 1.1 * d.timing.x * d.show.x) * strip * T;
                    T *= 1.0 - strip;
                    if (T < 0.5) { tFirst = min(tFirst, t); }
                }
                float y = p.y - DECK_HI;
                if (y > -0.05 && y < 1.15) {
                    float rail = min(abs(y - 1.05), abs(y - 0.55)) - 0.022;
                    float post = abs(fract(p.z * 0.5) - 0.5) * 2.0 - 0.020;
                    float w = px * t / max(abs(rd.x), 0.12);
                    float cov = saturate(0.5 - min(rail, post) / w) * step(y, 1.075);
                    float3 c = roomLight(p, float3(-s, 0, 0), d) * 0.14;
                    col += c * cov * T; T *= 1.0 - cov;
                    if (T < 0.5) { tFirst = min(tFirst, t); }
                }
            }
            // Tubes on the columns.
            t = (s * (WALL - COLUMN - 0.04) - ro.x) * inv.x;
            if (t > 0.0 && t < tMax) {
                float3 p = ro + rd * t;
                float c = round((p.z - ROW0) / BAY) * BAY + ROW0;
                float seg = p.y < DECK_LO ? abs(p.y - 1.85) - 1.45 : abs(p.y - 5.75) - 1.75;
                float w = px * t;
                float dist = max((abs(p.z - c) - 0.034) * max(abs(rd.x), 0.10), seg);
                float cov = saturate(0.5 - dist / w);
                if (cov > 0.004) {
                    float y = floor(p.y / 0.10) * 0.10;
                    col += (tubeColour(c, y, d) * 4.2 + float3(0.010)) * cov * T;
                    T *= 1.0 - cov;
                    if (T < 0.5) { tFirst = min(tFirst, t); }
                }
            }
            if (rd.y < -0.15 && ro.y < 5.0) { return; }
            float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
            float3 lit = mixed * d.show.x * (0.020 + d.audio.y * 0.035)
                       + float3(0.0035, 0.0050, 0.0085)
                       + float3(0.8, 0.9, 1.0) * d.show.z * 0.05;
            float on = smoothstep(0.02, 0.25, d.show.x);
            for (int i = 0; i < 2; ++i) {
                float x = i == 0 ? -6.8 : 6.8;
                addTruss(ro, rd, inv, float3(x - 0.2, 5.92, -21.0), float3(x + 0.2, 6.32, 9.0),
                         2, px, tMax, lit, d.colB.xyz * on * 0.10, col, T, tFirst);
            }
            for (int k = 0; k < ROWS; ++k) {
                float z = ROW0 - float(k) * BAY;
                float3 tone = (k & 1) == 0 ? d.colA.xyz : d.colB.xyz;
                addTruss(ro, rd, inv, float3(-6.6, 5.92, z - 0.2), float3(6.6, 6.32, z + 0.2),
                         0, px, tMax, lit, tone * on * (0.10 + d.audio.y * 0.12), col, T, tFirst);
            }
        }

        /// The hall along one ray, and how far away it was.
        static inline float4 hall(float3 ro, float3 rd, float px, constant Data &d)
        {
            rd = select(rd, float3(1.0e-5), abs(rd) < 1.0e-5);
            float3 inv = 1.0 / rd;
            Hit h; h.t = 80.0; h.n = float3(0); h.q = float3(0); h.kind = 0; h.id = 0.0;
            addHall(ro, rd, inv, d, h);
            float3 col = float3(0.0);
            float T = 1.0, tFirst = h.t;
            addFine(ro, rd, inv, px, h.t, d, col, T, tFirst);
            if (T > 0.01 && h.kind != 0) { col += shade(h, ro, rd, d) * T; }
            return float4(min(col, 60.0), tFirst);
        }
        """
    }

    // MARK: - Air

    private static var airShader: String {
        """
        /// Smoke seen in section. Noise fed through itself, which is what turns
        /// clouds into curls.
        static inline float smoke(float3 p, float t, float size)
        {
            float3 q = p * float3(0.62, 1.05, 0.50) + float3(t * 0.10, t * 0.03, t * 0.26);
            float w = vnoise(q);
            float v = vnoise(q * 1.9 + float3(w * 2.6, -w * 1.7, t * 0.09));
            float f = vnoise(q * 5.2 + float3(v * 3.0, w * 2.0, v * 2.2 - t * 0.2));
            float n = w * 0.30 + v * 0.46 + f * 0.24;
            // Seen nearly edge on, a pixel covers metres of it. Settle on the
            // average there instead of sparkling.
            return mix(0.20 + 1.35 * smoothstep(0.34, 0.74, n), 0.85, saturate(size * 2.2 - 0.25));
        }

        /// One scanner figure, seen through the smoke it stands in.
        static inline float3 figureLight(float3 ro, float3 rd, float tMax, float px, int i,
                                         constant Data &d)
        {
            float4 g0 = d.figure[i * 4];
            if (g0.w < 0.004) { return float3(0.0); }
            float4 g1 = d.figure[i * 4 + 1], g2 = d.figure[i * 4 + 2], g3 = d.figure[i * 4 + 3];
            float3 w = ro - g0.xyz;
            float2 ts = float2(-1.0), glance = float2(0.0);
            if (g3.w < 0.5) {
                float3 n = normalize(cross(g1.xyz, g2.xyz));
                float dn = dot(rd, n);
                ts.x = -dot(w, n) / (abs(dn) < 1.0e-5 ? 1.0e-5 : dn);
                glance.x = abs(dn);
            } else {
                float c = cos(g1.w), c2 = c * c;
                float db = dot(rd, g1.xyz), wb = dot(w, g1.xyz);
                float A = db * db - c2, B = db * wb - c2 * dot(w, rd), C = wb * wb - c2 * dot(w, w);
                float disc = B * B - A * C;
                if (disc <= 0.0) { return float3(0.0); }
                float s = sqrt(disc);
                if (abs(A) < 1.0e-5) { A = 1.0e-5; }
                ts = float2((-B - s) / A, (-B + s) / A);
            }
            float sum = 0.0;
            for (int k = 0; k < 2; ++k) {
                float t = ts[k];
                if (t <= 0.05 || t >= tMax + 2.0) { continue; }
                float3 p = ro + rd * t;
                float3 v = p - g0.xyz;
                float along = dot(v, g1.xyz);
                if (along < 0.05) { continue; }
                float r = length(v);
                float shape;
                if (g3.w < 0.5) {
                    float a = atan2(dot(v, normalize(g2.xyz - g1.xyz * dot(g2.xyz, g1.xyz))), along);
                    float u = a / g1.w;
                    if (abs(u) > 1.02) { continue; }
                    // Bright at the ends of the scan, where the mirror turns.
                    float ends = 1.0 + 1.6 * smoothstep(0.90, 0.99, abs(u));
                    // Blanked in places, and the gaps travel.
                    float gap = smoothstep(-0.55, -0.25, cos(a * 13.0 + g2.w * 1.7));
                    shape = smoothstep(1.02, 0.985, abs(u)) * ends * (0.30 + 0.70 * gap);
                } else {
                    float3 n = g1.xyz - (v / r) * cos(g1.w);
                    glance[k] = abs(dot(rd, normalize(n)));
                    float3 X = normalize(cross(g1.xyz, float3(0, 1, 0)));
                    float3 Y = cross(X, g1.xyz);
                    float a = atan2(dot(v, Y), dot(v, X));
                    // Drawn as so many lines round a circle, each as thin as a
                    // laser is, with a faint wall of light between them.
                    const float each = 6.2831853 / 28.0;
                    float u = a + g2.w * 0.12;
                    float off = (u - round(u / each) * each) * r * sin(g1.w);
                    float wide = max(0.022, px * t * 1.1);
                    float arc = smoothstep(-0.70, -0.25, cos(a * 2.0 - g2.w * 1.6));
                    shape = (0.14 + 2.2 * exp(-off * off / (wide * wide)) * 0.022 / wide * 1.6)
                          * (0.10 + 0.90 * arc);
                }
                // A thin surface is brighter seen edge on, up to a point.
                float path = 1.0 / max(glance[k], 0.055);
                float size = px * t * path;
                float cut = saturate((tMax - t) / max(size, 0.02) + 0.5);
                // Smoke throws light mostly onward, so a sheet coming at you
                // is far brighter than one going away.
                float toward = saturate(-dot(rd, v / r));
                float phase = 0.30 + 1.9 * pow(toward, 5.0);
                sum += cut * shape * path * phase * smoke(p, d.camPos.w, size)
                     * exp(-r * 0.018) / (0.9 + r * 0.16) * smoothstep(0.05, 1.6, t)
                     / (1.0 + size * size * 1.5);
            }
            return g3.xyz * g0.w * min(sum, 40.0) * 0.16;
        }

        /// The fans: lines a hair wide, and the spots where they land.
        static inline float3 lineLight(float3 ro, float3 rd, float tHit, float px,
                                       constant Data &d)
        {
            if (d.show.w < 0.01) { return float3(0.0); }
            float3 end = ro + rd * tHit;
            float sum = 0.0;
            for (int i = 0; i < LINES; ++i) {
                float4 l = d.ray[i];
                float3 apex = float3(i < LINES / 2 ? -5.2 : 5.2, 5.2, -20.6);
                float g = laserLine(ro, rd, tHit, apex, l.xyz, px);
                if (g > 1.0e-3) {
                    // Haze drifting through a line this thin makes it sparkle.
                    g *= 0.55 + 0.9 * vnoise(float3(
                        dot(rd, d.camRight.xyz) * 40.0, rd.y * 40.0 - d.camPos.w * 0.4,
                        float(i) + d.camPos.w * 0.7));
                }
                float3 v = end - apex;
                float s = dot(v, l.xyz);
                float off2 = dot(v, v) - s * s;
                g += exp(-off2 * 900.0) * 3.0 + 0.035 / (1.0 + off2 * 22.0);
                sum += g * l.w;
            }
            return d.lineCol.xyz * sum * 1.1;
        }

        /// All the light the air sends back along one ray.
        static inline float3 airLight(float3 ro, float3 rd, float tHit, float px, int steps,
                                      constant Data &d)
        {
            float clock = d.camPos.w, haze = d.timing.y;
            float3 col = float3(0.0);
            for (int i = 0; i < HEADS; ++i) {
                float4 p0 = d.head[i * 4];
                if (p0.w < 0.004) { continue; }
                float4 p1 = d.head[i * 4 + 1];
                float3 lens = p0.xyz + p1.xyz * 0.24;
                float a, b;
                if (!coneSpan(ro, rd, tHit, lens, p1.xyz, 40.0, 0.085, p1.w, a, b)) { continue; }
                float dt = (b - a) / float(steps);
                float sum = 0.0;
                for (int k = 0; k < steps; ++k) {
                    float3 p = ro + rd * (a + (float(k) + 0.5) * dt);
                    float3 v = p - lens;
                    float s = max(dot(v, p1.xyz), 0.0);
                    float R = 0.085 + p1.w * s;
                    float q = (dot(v, v) - s * s) / (R * R);
                    float body = smoothstep(1.0, 0.0, q);
                    float h = hazeAt(p * 1.9, clock * 1.4);
                    sum += body * (0.30 + 0.70 * body * body * body) * h * (0.35 + 0.75 * h)
                         * exp(-s * 0.055) / (R * R + 0.004);
                }
                float toward = saturate(-dot(rd, p1.xyz));
                col += d.head[i * 4 + 2].xyz
                     * (p0.w * sum * dt * (0.50 + 2.4 * pow(toward, 6.0)));
            }
            col *= haze * 0.130;

            for (int i = 0; i < FIGURES; ++i) { col += figureLight(ro, rd, tHit, px, i, d) * haze; }

            // The room's own haze: whatever is on, on average, thicker with
            // distance and never even.
            float3 mixed = (d.colA.xyz + d.colB.xyz) * 0.5;
            float3 body = mixed * d.show.x * (0.0015 + 0.009 * d.audio.y)
                        + float3(0.8, 0.9, 1.0) * d.show.z * 0.012;
            float reach = min(tHit, 34.0);
            float bank = 0.0;
            for (int k = 0; k < 3; ++k) {
                float3 p = ro + rd * reach * (float(k) + 0.6) * 0.31;
                float low = exp(-max(p.y, 0.0) * 0.20);
                // Moonlight reaching in from the far windows.
                float m = 1.0 / (1.0 + 0.02 * dot(p - float3(0, 4.5, BACK), p - float3(0, 4.5, BACK)));
                float n = vnoise(p * float3(0.30, 0.55, 0.30) + float3(clock * 0.07, 0.0, clock * 0.11));
                float w = (0.25 + 1.5 * n * n) * reach / 34.0;
                bank += w * (0.5 + low);
                col += float3(0.012, 0.021, 0.038) * w * m * 0.60;
            }
            return min(col + body * bank * haze, 60.0);
        }
        """
    }

    // MARK: - Passes

    private static var passShader: String {
        """
        fragment float4 bwSurface(VSOut in [[stage_in]],
                                  constant Uniforms &u [[buffer(0)]],
                                  constant Data &d [[buffer(1)]])
        {
            return hall(d.camPos.xyz, viewRay(in.uv, u, d), 2.0 / (u.resolution.y * FOCAL), d);
        }

        fragment float4 bwAir(VSOut in [[stage_in]],
                              constant Uniforms &u [[buffer(0)]],
                              constant Data &d [[buffer(1)]],
                              texture2d<float> surface [[texture(0)]])
        {
            uint2 at = min(uint2(in.position.xy) * 2,
                           uint2(surface.get_width() - 1, surface.get_height() - 1));
            return float4(airLight(d.camPos.xyz, viewRay(in.uv, u, d),
                                   surface.read(at).a, 4.0 / (u.resolution.y * FOCAL), 4, d), 1.0);
        }

        /// The hall from under the floor. Drawn everywhere the floor could be,
        /// whether or not something stands in front of it, so the composite can
        /// smear it about without finding holes.
        fragment float4 bwMirror(VSOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]],
                                 constant Data &d [[buffer(1)]])
        {
            float3 rd = viewRay(in.uv, u, d);
            if (rd.y > -0.004) { return float4(0.0); }
            float3 ro = d.camPos.xyz;
            float t = -ro.y / rd.y;
            float3 p = ro + rd * t;
            p.x = clamp(p.x, 0.1 - WALL, WALL - 0.1);
            p.z = max(p.z, BACK + 0.1);
            p.y = 0.001;
            rd.y = -rd.y;
            float4 s = hall(p, rd, 9.0 / (u.resolution.y * FOCAL), d);
            // Lamps are brighter than wet concrete can give back cleanly.
            float3 c = min(s.rgb, 9.0) * exp(-s.a * 0.020) + airLight(p, rd, s.a, 6.0 / (u.resolution.y * FOCAL), 2, d)
                     + lineLight(p, rd, s.a, 6.0 / (u.resolution.y * FOCAL), d);
            return float4(c, 1.0);
        }

        /// The reflection as damp concrete gives it back: rough at the scale of
        /// a grain, which at this angle smears lights along the line of sight
        /// far more than across it.
        fragment float4 bwSmear(VSOut in [[stage_in]],
                                texture2d<float> mirror [[texture(2)]])
        {
            constexpr sampler lin(filter::linear, address::clamp_to_edge);
            float3 c = float3(0.0);
            float total = 0.0;
            for (int k = -8; k <= 8; ++k) {
                for (int j = -1; j <= 1; ++j) {
                    float w = exp(-float(k * k) * 0.045 - float(j * j) * 0.6);
                    c += mirror.sample(lin, in.uv + float2(float(j) * 0.0022,
                                                           float(k) * 0.0062)).rgb * w;
                    total += w;
                }
            }
            return float4(c / total, 1.0);
        }

        fragment float4 bwComposite(VSOut in [[stage_in]],
                                    constant Uniforms &u [[buffer(0)]],
                                    constant Data &d [[buffer(1)]],
                                    texture2d<float> surface [[texture(0)]],
                                    texture2d<float> air [[texture(1)]],
                                    texture2d<float> mirror [[texture(2)]],
                                    texture2d<float> smear [[texture(3)]])
        {
            float4 s = surface.read(uint2(in.position.xy));
            float3 rd = viewRay(in.uv, u, d);
            float3 ro = d.camPos.xyz;
            float3 col = s.rgb;

            // --- wet concrete ------------------------------------------------
            float tFloor = rd.y < -1.0e-4 ? -ro.y / rd.y : BIG;
            if (abs(tFloor - s.a) < 0.01 + s.a * 0.001) {
                float3 p = ro + rd * tFloor;
                float n = vnoise(float3(p.xz * 0.38, 11.0)) * 0.68
                        + vnoise(float3(p.xz * 1.6, 13.0)) * 0.24
                        + vnoise(float3(p.xz * 6.0, 17.0)) * 0.08;
                float pool = smoothstep(0.50, 0.66, n);
                float damp = smoothstep(0.30, 0.52, n);
                float graze = pow(1.0 - saturate(-rd.y), 4.0);
                // Standing water keeps the picture whole. Damp concrete has
                // dragged it out toward you, a pass earlier.
                float3 r = mix(bicubic(smear, in.uv), bicubic(mirror, in.uv), pool);
                float wet = mix(0.05 + 0.16 * damp, 0.62, pool) * (0.30 + 0.70 * graze);
                col = col * (1.0 - 0.55 * pool - 0.20 * damp) + r * wet;
            }

            // --- air over it -------------------------------------------------
            float2 vs = float2(air.get_width(), air.get_height());
            float2 vp = in.uv * vs - 0.5;
            float2 f = fract(vp);
            int2 base = int2(floor(vp));
            float3 haze = float3(0.0);
            float total = 0.0;
            for (int k = 0; k < 4; ++k) {
                int2 o = int2(k & 1, k >> 1);
                uint2 q = uint2(clamp(base + o, int2(0), int2(vs) - 1));
                uint2 sq = min(q * 2, uint2(surface.get_width() - 1, surface.get_height() - 1));
                float z = surface.read(sq).a;
                float w = mix(1.0 - f.x, f.x, float(o.x)) * mix(1.0 - f.y, f.y, float(o.y));
                w = (w + 0.01) / (0.02 + abs(z - s.a) / min(z, s.a));
                haze += air.read(q).rgb * w;
                total += w;
            }
            col = col * exp(-s.a * 0.020) + haze / total;

            col += lineLight(ro, rd, s.a, 2.0 / (u.resolution.y * FOCAL), d);

            // --- glare off the lenses ----------------------------------------
            float aspect = u.resolution.x / u.resolution.y;
            float2 ndc = (float2(in.uv.x, 1.0 - in.uv.y) * 2.0 - 1.0) * float2(aspect, 1.0);
            for (int i = 0; i < HEADS; ++i) {
                float4 p0 = d.head[i * 4];
                if (p0.w < 0.02) { continue; }
                float4 p2 = d.head[i * 4 + 2];
                float2 c = float2(p2.w, d.head[i * 4 + 3].x);
                float2 q = ndc - c;
                float r2 = dot(q, q);
                if (r2 > 0.055) { continue; }
                float3 dir = d.head[i * 4 + 1].xyz;
                float3 rel = p0.xyz + dir * 0.26 - ro;
                float dist = length(rel);
                float into = pow(saturate(dot(dir, -rel / dist)), 20.0);
                if (into < 0.01 && r2 > 0.004) { continue; }
                float2 suv = float2(c.x / aspect, c.y) * 0.5 + 0.5;
                suv.y = 1.0 - suv.y;
                if (any(suv < 0.0) || any(suv > 1.0)) { continue; }
                float zs = surface.read(uint2(suv * (float2(surface.get_width(),
                                                            surface.get_height()) - 1.0))).a;
                if (zs < dist - 0.6) { continue; }
                float r = sqrt(r2);
                float spikes = exp(-abs(q.y) * 420.0) * exp(-abs(q.x) * 11.0)
                             + 0.5 * exp(-abs(q.x) * 420.0) * exp(-abs(q.y) * 26.0);
                col += mix(p2.xyz, float3(1.0), 0.25) * p0.w * smoothstep(0.234, 0.12, r)
                     * (exp(-r2 * 5200.0) * (0.4 + 5.0 * into) + spikes * into * 1.3);
            }
            return float4(min(col, 60.0), 1.0);
        }

        fragment float4 veloFragment(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     texture2d<float> scene [[texture(4)]],
                                     texture2d<float> b0 [[texture(5)]],
                                     texture2d<float> b1 [[texture(6)]],
                                     texture2d<float> b2 [[texture(7)]],
                                     texture2d<float> b3 [[texture(8)]])
        {
            float3 col = antialias(scene, in.uv);
            float3 bloom = bicubic(b0, in.uv) * 0.34 + bicubic(b1, in.uv) * 0.28
                         + bicubic(b2, in.uv) * 0.22 + bicubic(b3, in.uv) * 0.16;
            col = mix(col, bloom, 0.18) + bloom * 0.08;
            float2 q = in.uv - 0.5;
            col *= 1.0 - dot(q, q) * 0.7;

            // Mainstage's film response, held closer to the gel: lamps burn through their gel
            // to white, and deep colours keep their hue.
            col *= 1.7;
            float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
            float3 film = saturate((col * (2.51 * col + 0.03))
                                   / (col * (2.43 * col + 0.59) + 0.14));
            float lit = saturate((luma * (2.51 * luma + 0.03))
                                 / (luma * (2.43 * luma + 0.59) + 0.14));
            col = mix(film, saturate(col * (lit / max(luma, 1.0e-4))), 0.72);
            col = pow(col, float3(1.0 / 2.2));
            col *= 1.0 + 0.7 * smoothstep(3.0, 16.0, luma);

            float n = hash2(in.position.xy + float2(d.timing.w * 3.0, 0.0)) - 0.5;
            col = max(col + n / 255.0, 0.0);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
