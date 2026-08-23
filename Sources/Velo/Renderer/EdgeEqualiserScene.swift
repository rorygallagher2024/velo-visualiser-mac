import Foundation

/// "Edge Equaliser" — the spectrum wrapped around the frame, centre left clear.
///
/// An analyser that doubles as a border: bars grow inward from a rounded
/// rectangle hugging the screen edge, so a camera feed or any other content
/// sits inside it untouched.
///
/// Three things about the geometry are worth stating, because the obvious way
/// to build this gets all three wrong and it is why the first version looked
/// the way it did.
///
/// **The path is a rounded rectangle, and pixels are placed on it by arc
/// length.** Picking the nearest of four straight edges instead splits the
/// frame along its diagonals, and since bars on the bottom run vertically while
/// bars on the side run horizontally, those diagonals show up as hard seams
/// with a wedge of mismatched bars either side. Around a rounded path the
/// inward direction turns continuously and the bars simply fan through the
/// corner.
///
/// **Everything is measured in units of screen height, not in UV.** Depth
/// expressed as a fraction of each axis makes a bar on the side 1.8x longer
/// than the same bar on the bottom at 16:9, which is what made the old one look
/// lopsided — the value was honest, the geometry was not.
///
/// **The spectrum is mirrored rather than wrapped.** Running bins 0 to 127 once
/// around the perimeter puts the top bin next to the bottom bin at one corner,
/// and that discontinuity is visible as a step in both height and colour. Bass
/// at the bottom centre rising to treble at the top centre, the same on both
/// sides, has no seam anywhere and reads as something designed rather than
/// something wrapped.
final class EdgeEqualiserScene: VeloScene {

    let name = "Edge Equaliser"

    private static let bins = AudioEngine.binCount

    /// Learned per-bin quiet level. Without it the bars never reach zero,
    /// because a silent room reads about a third of full scale on this scale.
    private var floor = SpectrumFloor(count: EdgeEqualiserScene.bins)
    /// Shared bar physics: fast attack, slow release, and a peak that hangs
    /// then falls under gravity.
    private var columns = ColumnBallistics(count: EdgeEqualiserScene.bins)
    private var gate = BandGate()

    init() {
        columns.attackRate = 42
        columns.releaseRate = 9
        columns.peakHoldSec = 0.75
        columns.peakGravity = 0.55
    }

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        floor.update(bins: audio.currentBins(), dt: dt)
        columns.update(targets: floor.value, dt: dt)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 4 + Self.bins * 2)
        p[0] = BeatBus.current.visualEnvelope
        p[1] = gate.presence
        p[2] = 0
        p[3] = 0
        for i in 0..<Self.bins {
            p[4 + i] = columns.level[i]
            p[4 + Self.bins + i] = columns.peak[i]
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)

        constant int   BINS    = \(Self.bins);
        constant float INSET   = 0.012;
        constant float CORNER  = 0.160;
        constant float MAXLEN  = 0.092;
        /// Drawn bars. Fewer than there are bins, and the bins are sampled
        /// across them: 128 around the half-perimeter is finer than the eye can
        /// read and turns to moire where the corners fan.
        constant int   BARS    = 96;
        /// Nothing is drawn past this depth, and the spill is faded to nothing
        /// by it. Both numbers matter: interior pixels resolve to a nearest-path
        /// point that is meaningless for them, and letting the spill reach that
        /// far drew two faint vertical lines down the frame where the corner
        /// arcs give way to the straight edges.
        constant float REACH   = 0.092 * 1.45;
        constant float PI_     = 3.14159265;

        struct EqData {
            float envelope;
            float presence;
            float pad0;
            float pad1;
            float level[BINS];
            float peak[BINS];
        };

        /// Signed distance to a rounded rectangle, negative inside.
        static inline float roundRectSD(float2 q, float2 extent, float radius) {
            float2 e = q - extent;
            return length(max(e, 0.0)) + min(max(e.x, e.y), 0.0) - radius;
        }

        /// Arc length from the bottom centre to the nearest point on the path.
        ///
        /// Walks the half-perimeter in order — bottom straight, bottom corner,
        /// side straight, top corner, top straight — accumulating the lengths
        /// already passed. Mirrored in x, so the left and right halves of the
        /// frame return the same value and carry the same part of the spectrum.
        static inline float arcPosition(float2 p, float2 q, float2 inner,
                                        float radius)
        {
            if (q.x > inner.x && q.y > inner.y) {
                float psi = atan2(q.y - inner.y, q.x - inner.x);   // pi/2 .. 0
                if (p.y < 0.0) {
                    return inner.x + radius * (PI_ * 0.5 - psi);
                }
                return inner.x + radius * PI_ * 0.5 + 2.0 * inner.y + radius * psi;
            }
            if (q.x > inner.x) {
                return inner.x + radius * PI_ * 0.5 + (p.y + inner.y);
            }
            if (p.y < 0.0) { return q.x; }
            return inner.x + radius * PI_ + 2.0 * inner.y + (inner.x - q.x);
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant EqData &s [[buffer(1)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y)
                        / u.resolution;
            // Height units: one unit tall, `aspect` units wide. Every length
            // below is in these, so a bar is the same size on every edge.
            float2 p = (uv - 0.5) * float2(aspect, 1.0);
            float2 q = abs(p);

            // Not named `half`: that is a type in MSL, and using it as a
            // variable fails to compile at runtime, where a build says nothing.
            float2 extent = float2(aspect * 0.5 - INSET, 0.5 - INSET);
            float radius = min(CORNER, min(extent.x, extent.y) * 0.7);
            float2 inner = extent - radius;

            float depth = -roundRectSD(q, inner, radius);
            // Nothing to draw well inside the frame. The early-out is most of
            // the picture, and it is what keeps this at a fifth of a
            // millisecond.
            if (depth > REACH) { return float4(0.0); }

            float halfPerimeter = 2.0 * inner.x + 2.0 * inner.y + PI_ * radius;
            float arc = arcPosition(p, q, inner, radius);
            float t = clamp(arc / halfPerimeter, 0.0, 1.0);

            float fbar = t * float(BARS);
            int barIdx = clamp(int(fbar), 0, BARS - 1);
            float cell = fbar - float(barIdx);
            int idx = clamp(int((float(barIdx) + 0.5)
                                / float(BARS) * float(BINS)), 0, BINS - 1);

            float level = s.level[idx];
            float peak = s.peak[idx];
            float len = level * MAXLEN;

            float px = 1.0 / u.resolution.y;
            float aa = 1.6 * px;

            // Bar body, from the path inward to its length.
            float body = smoothstep(-aa, aa, depth)
                       * (1.0 - smoothstep(len - aa, len + aa, depth));

            // Gap between neighbours, in cell fraction rather than in pixels so
            // it stays proportional as bars fan through a corner.
            float gapW = 0.17;
            float gap = smoothstep(0.0, gapW, cell)
                      * (1.0 - smoothstep(1.0 - gapW, 1.0, cell));

            // Shade each bar across its width as a cylinder rather than a flat
            // strip. Costs one sine and is the difference between a row of
            // rectangles and a row of lit rods — and because the profile is
            // computed in cell fraction rather than in pixels, it survives the
            // corners, where the bars are wedges and a pixel-space highlight
            // would drift off centre.
            float across = sin(cell * PI_);
            float rod = 0.42 + 0.58 * pow(max(across, 0.0), 0.55);

            // The hot tip. A real analyser's bar is brightest at its head, and
            // it is what lets you read the shape at a glance.
            float capW = 0.010;
            float cap = exp(-pow((depth - len) / capW, 2.0)) * step(0.004, level);

            // Peak hold, falling under gravity.
            float pk = peak * MAXLEN;
            float mark = exp(-pow((depth - pk) / (0.7 * capW), 2.0))
                       * step(0.02, peak);

            // Spill past the head, and a little bloom outside the path so the
            // frame has a soft outer edge rather than a cut line.
            float spill = exp(-max(depth - len, 0.0) * 26.0) * level
                        * (1.0 - smoothstep(REACH * 0.55, REACH, depth));
            float outer = exp(-max(-depth, 0.0) * 60.0);

            // Deep blue at the bottom through cyan to a warm top end. Restrained
            // on purpose: this sits over somebody's camera feed, and a full
            // rainbow border competes with whatever is inside it.
            float3 lowC = float3(0.10, 0.32, 1.00);
            float3 midC = float3(0.12, 0.95, 0.88);
            float3 hiC  = float3(1.00, 0.72, 0.32);
            float3 base = (t < 0.55) ? mix(lowC, midC, t / 0.55)
                                     : mix(midC, hiC, (t - 0.55) / 0.45);

            float beat = s.envelope;
            // The body is deliberately dim and the head is bright. A bar lit
            // evenly along its length reads as a filled block, and a border of
            // filled blocks is a wall — which is the opposite of what an overlay
            // is for.
            float3 col = base * (body * gap * rod * (0.22 + level * 0.46)
                                 + spill * 0.26 * outer);
            col += float3(1.0, 0.98, 0.94) * cap * gap * rod
                 * (0.34 + level * 1.05);
            col += base * mark * gap * 1.25;
            col *= 1.0 + beat * 0.45;
            col *= 0.30 + 0.70 * s.presence;

            // Tone map. The old one multiplied a saturated colour by up to 2.2
            // and clipped, so every loud bar turned into a white slab and the
            // colour was lost exactly where the eye was looking.
            col = col / (1.0 + col * 0.62);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
