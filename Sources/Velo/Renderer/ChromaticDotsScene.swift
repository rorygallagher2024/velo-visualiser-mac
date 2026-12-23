import Foundation

/// "Chromatic Dots" — soft discs of light adrift around the shot.
///
/// The lamps at the back of a dark room, seen by a lens focused on whoever is in
/// front of them, with a little dust in the air. Bass, mid, high and loudness
/// each bring up their own colour, so what is lit is a slow reading of what is
/// playing, and the warm ones swell with the kick.
///
/// See `ChromaticLens` for the lens and the behaviour of a light; this file
/// decides only where they are.
///
/// **The field is an annulus, not a disc.** Radius runs from a third of the way
/// out to past the corners, with the square root that makes a draw uniform by
/// area rather than by radius, so nothing gathers in the middle of frame.
final class ChromaticDotsScene: VeloScene {

    let name = "Chromatic Dots"

    private static let lamps = 90
    private static let dust = 420

    let draw = SceneDraw.points(ChromaticDotsScene.lamps + ChromaticDotsScene.dust)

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

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant LensData &L [[buffer(1)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            bool dust = vid >= \(Self.lamps)u;
            Life life = lifeOf(vid, L.clock);

            float3 h = hash31(life.seed);
            float ang = h.x * 6.2831853;
            // sqrt for a draw that is uniform by area, offset so the middle of
            // frame stays open.
            float rad = 0.40 + 0.80 * sqrt(h.y);
            float2 s = float2(cos(ang) * rad * aspect, sin(ang) * rad);
            // It rises as it goes, and the air stirs it.
            s.y += (life.age - 0.5) * (dust ? 0.30 : 0.14);
            s += curl(s * 1.3 + L.clock * 0.05) * (dust ? 0.07 : 0.03);
            return lightAt(vid, dust, s, life, h.z, aspect, u.resolution, L);
        }
        """
    }
}
