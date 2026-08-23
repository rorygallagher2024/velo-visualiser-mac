import Foundation

/// "Chromatic Dots" — five classes of particle in a lens's depth of field.
///
/// Bass, mid, high, loudness and beat each get their own class, colour and
/// drift speed, so the field reads as a live breakdown of what is playing:
/// a class vanishes when its element is quiet and swells when it is loud.
///
/// What is new is that the field has depth and is seen through a real lens.
/// Particles sit at different distances, the focal plane drifts through them,
/// and whatever is off it spreads into a rimmed aperture disc and dims as it
/// spreads. Wavelengths separate toward the edge of the frame. See
/// `ChromaticLens` for the model; this file decides only where the particles
/// are.
///
/// **The field is an annulus, not a disc.** The original placed particles by
/// multiplying two uniform draws, which piles them up at the origin — so the
/// densest, brightest part of the picture sat exactly in the middle of frame,
/// which for something in the Overlays group is the one place it must not be.
/// Radius now runs from a third of the way out to past the corners, with the
/// square root that makes a draw uniform by area rather than by radius.
final class ChromaticDotsScene: VeloScene {

    let name = "Chromatic Dots"

    /// Fewer than the fifteen thousand this used to draw. An out-of-focus
    /// particle covers a hundred times the area of a sharp one, so the bokeh
    /// costs far more fill than flat discs did; at the old count a loud passage
    /// was drawing the frame over many times.
    private static let dots = 7000

    let draw = SceneDraw.points(ChromaticDotsScene.dots)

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

            float3 h = hash31(float(vid) + 3.0);
            float ang = h.x * 6.2831853;
            // sqrt for a draw that is uniform by area, offset so the middle of
            // frame stays open.
            float rad = 0.34 + 0.92 * sqrt(h.y);
            float2 s = float2(cos(ang) * rad * aspect, sin(ang) * rad);

            float speed = classSpeed(cls);
            s += curl(s * 1.7 + L.clock * speed * 0.30) * 0.055 * (0.5 + energy);

            // Bass throws its class outward, beat pulls its own inward. Two
            // opposed motions on the same field is what stops it reading as one
            // cloud breathing.
            if (cls < 0.5) { s *= 1.0 + energy * 0.30; }
            else if (cls > 3.5) { s *= 1.0 - energy * 0.22; }

            float z = 0.62 + h.z * 1.78;
            // A slow dolly. Near particles slide further than far ones, which is
            // parallax, and it is the only cue that tells the eye the field has
            // real depth rather than sorted blur.
            float2 pan = float2(sin(L.clock * 0.13) * 0.26,
                                cos(L.clock * 0.097) * 0.15);
            float3 world = float3(s.x * z / 1.35 + pan.x,
                                  s.y * z / 1.35 + pan.y,
                                  z);

            float baseSize = 1.5 + hash11(float(vid) * 0.371) * 3.2;
            Lensed lp = lensProject(world, baseSize * (0.5 + energy * 1.5),
                                    aspect, u.resolution, L);

            out.position = float4(lp.clip, 0.0, 1.0);
            out.size = lp.visible ? lp.size : 0.0;
            out.softness = lp.softness;
            out.disp = lp.disp;
            out.gain = lp.gain * energy * (0.85 + L.beat * 0.55);
            if (!lp.visible) { out.position = float4(1e6, 1e6, 0.0, 1.0); }
            return out;
        }
        """
    }
}
