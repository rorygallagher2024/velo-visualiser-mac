import Foundation

/// "Chromatic Frame" — the same particle classes, held in a border with depth.
///
/// The edge-strip counterpart to Chromatic Dots: the centre of frame stays
/// clear for a camera feed, and everything happens around it. Both scenes run
/// the lens in `ChromaticLens`, so the bokeh, the dispersion and the audio
/// mapping are shared and cannot drift apart; this file places particles and
/// nothing else.
///
/// **The border is a volume, not a strip.** Particles are scattered through a
/// shell around the frame that has genuine thickness in depth, so the focal
/// plane sweeping through it leaves some of the border sharp and the rest
/// spread into aperture discs, and the slow dolly gives the near ones more
/// travel than the far ones. A flat strip of discs — which is what this was —
/// has nothing for the lens to work with.
///
/// **Placement is by perimeter arc, not by picking an edge.** Choosing one of
/// four edges and a position along it double-counts the corners, because two
/// edges both reach into the same region; the old version showed this as
/// obvious clumping at all four corners with the middles of the edges left
/// thin. Walking a single perimeter, corners included, distributes evenly.
final class ChromaticFrameScene: VeloScene {

    let name = "Chromatic Frame"

    private static let dots = 7000

    let draw = SceneDraw.points(ChromaticFrameScene.dots)

    private var lens = ChromaticLens()

    func update(audio: AudioEngine, dt: Float) {
        lens.update(audio: audio, dt: dt)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        lens.write(into: pointer)
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(ChromaticLens.shaderCommon)

        /// A point at arc position `t` around a rectangle of half-extent
        /// `ext`, together with the outward normal there.
        ///
        /// One parameter for the whole perimeter, so density is even all the
        /// way round and the corners are not visited twice.
        static inline void perimeter(float t, float2 ext,
                                     thread float2 &pos, thread float2 &normal)
        {
            float w = 2.0 * ext.x;
            float h = 2.0 * ext.y;
            float total = 2.0 * (w + h);
            float d = fract(t) * total;

            if (d < w) {
                pos = float2(-ext.x + d, -ext.y);
                normal = float2(0.0, -1.0);
                return;
            }
            d -= w;
            if (d < h) {
                pos = float2(ext.x, -ext.y + d);
                normal = float2(1.0, 0.0);
                return;
            }
            d -= h;
            if (d < w) {
                pos = float2(ext.x - d, ext.y);
                normal = float2(0.0, 1.0);
                return;
            }
            d -= w;
            pos = float2(-ext.x, ext.y - d);
            normal = float2(-1.0, 0.0);
        }

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant LensData &L [[buffer(1)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float cls = float(vid % 5u);
            float energy = classEnergy(cls, L);

            VSOut out;
            out.tint = classTint(cls);

            if (energy < 0.015) {
                out.position = float4(1e6, 1e6, 0.0, 1.0);
                out.size = 0.0;
                out.softness = 0.0;
                out.disp = 0.0;
                out.gain = 0.0;
                return out;
            }

            float3 h = hash31(float(vid) + 11.0);
            float2 ext = float2(aspect, 1.0) * 0.96;

            float2 base;
            float2 normal;
            perimeter(h.x, ext, base, normal);

            // Depth into the frame, squared so the band is dense at the edge
            // and thins toward the middle. Signed, so a little of it spills
            // outside the frame and the border has no hard outer line.
            float inward = h.y * h.y * 0.46 - 0.06;
            float2 s = base - normal * inward;

            float speed = classSpeed(cls);
            s += curl(s * 1.9 + L.clock * speed * 0.30) * 0.05 * (0.5 + energy);

            // Bass pushes the border out past the edge; beat draws it in.
            if (cls < 0.5) { s += normal * energy * 0.26; }
            else if (cls > 3.5) { s *= 1.0 - energy * 0.14; }

            float z = 0.62 + h.z * 1.78;
            float2 pan = float2(sin(L.clock * 0.13) * 0.24,
                                cos(L.clock * 0.097) * 0.14);
            float3 world = float3(s.x * z / 1.35 + pan.x,
                                  s.y * z / 1.35 + pan.y,
                                  z);

            // Fade the ones that stray furthest in, so the border has a soft
            // inner boundary rather than a cut edge.
            float fade = 1.0 - smoothstep(0.16, 0.44, max(inward, 0.0));

            float baseSize = 1.5 + hash11(float(vid) * 0.371) * 3.0;
            Lensed lp = lensProject(world, baseSize * (0.5 + energy * 1.5),
                                    aspect, u.resolution, L);

            out.position = float4(lp.clip, 0.0, 1.0);
            out.size = lp.visible ? lp.size : 0.0;
            out.softness = lp.softness;
            out.disp = lp.disp;
            out.gain = lp.gain * energy * fade * (0.85 + L.beat * 0.55);
            if (!lp.visible) { out.position = float4(1e6, 1e6, 0.0, 1.0); }
            return out;
        }
        """
    }
}
