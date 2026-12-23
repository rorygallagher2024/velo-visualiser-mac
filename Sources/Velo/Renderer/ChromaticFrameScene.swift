import Foundation

/// "Chromatic Frame" — the same lights, held in a border with depth.
///
/// The edge-strip counterpart to Chromatic Dots: the centre of frame stays
/// clear for a camera feed, and everything happens around it. Both scenes run
/// the lens in `ChromaticLens`, so the bokeh, the dispersion and the audio
/// mapping are shared and cannot drift apart; this file places lights and
/// nothing else.
///
/// **The border is a volume, not a strip.** Lights are scattered through a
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

    private static let lamps = 100
    private static let dust = 620

    let draw = SceneDraw.points(ChromaticFrameScene.lamps + ChromaticFrameScene.dust)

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
            bool dust = vid >= \(Self.lamps)u;
            Life life = lifeOf(vid, L.clock);

            float3 h = hash31(life.seed + 11.0);
            float2 ext = float2(aspect, 1.0) * 0.97;
            // It creeps along the border over its life, all of them the same
            // way round, so the frame turns very slowly instead of milling.
            float2 base;
            float2 normal;
            perimeter(h.x + life.age * (dust ? 0.030 : 0.014), ext, base, normal);

            // Depth into the frame, squared so the band is dense at the edge
            // and thins toward the middle. Signed, so a little of it spills
            // outside the frame and the border has no hard outer line.
            float inward = h.y * h.y * (dust ? 0.40 : 0.26) - 0.06;
            float2 s = base - normal * inward;
            s += curl(s * 1.5 + L.clock * 0.05) * (dust ? 0.05 : 0.02);
            return lightAt(vid, dust, s, life, h.z, aspect, u.resolution, L);
        }
        """
    }
}
