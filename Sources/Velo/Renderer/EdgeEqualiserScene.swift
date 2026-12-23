import Foundation

/// "Edge Equaliser" — the spectrum wrapped around the frame, centre left clear.
///
/// An analyser that doubles as a border: one fine line of light round the edge of
/// the frame, pushed inward wherever the music has energy.
///
/// It used to be a row of bars with white heads. In a loud passage every bar
/// reached full length at once, which made a thick white frame that covered a
/// quarter of the picture and had stopped saying anything about the spectrum. So
/// the levels are now scaled to the loudest part of the mix rather than to
/// silence, which keeps a shape in the line however hard the track is, and the
/// line itself is a couple of pixels wide.
///
/// Three things about the geometry are worth stating, because the obvious way
/// to build this gets all three wrong and it is why the first version looked
/// the way it did.
///
/// **The path is a rounded rectangle, and pixels are placed on it by arc
/// length.** Picking the nearest of four straight edges instead splits the
/// frame along its diagonals, and those show up as hard seams. Around a rounded
/// path the inward direction turns continuously and the line simply follows the
/// corner.
///
/// **Everything is measured in units of screen height, not in UV.** Depth
/// expressed as a fraction of each axis makes a peak on the side 1.8x longer
/// than the same peak on the bottom at 16:9, which is what made the old one look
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

    private var columns = ColumnBallistics(count: EdgeEqualiserScene.bins)
    private var target = [Float](repeating: 0, count: EdgeEqualiserScene.bins)
    private var gate = BandGate()
    private var kicks = KickFollower()
    /// The loudest bin lately. Levels are measured down from here.
    private var ceiling: Float = 0.6
    private var body: Float = 0

    init() {
        columns.attackRate = 26
        columns.releaseRate = 6
    }

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        body += (gate.presence - body) * min(dt * (gate.presence > body ? 3 : 1.4), 1)

        let bins = audio.currentBins()
        guard bins.count == Self.bins else { return }
        let loudest = bins.max() ?? 0
        ceiling += (max(loudest, 0.45) - ceiling) * min(dt * (loudest > ceiling ? 6 : 0.35), 1)
        // A spectrum falls away toward the top, so the range tilts with it or
        // the hats would never move the line.
        for i in 0..<Self.bins {
            let tilt = Float(i) / Float(Self.bins - 1) * 0.16
            let above = 1 - (ceiling - tilt - bins[i]) / 0.40
            target[i] = min(max(above, 0), 1) * gate.presence
        }
        columns.update(targets: target, dt: dt)
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 4 + Self.bins)
        p[0] = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
        p[1] = body
        p[2] = 0
        p[3] = 0
        for i in 0..<Self.bins { p[4 + i] = columns.level[i] }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)
        \(OverlayShaders.common)

        constant int   BINS    = \(Self.bins);
        constant float INSET   = 0.022;
        constant float CORNER  = 0.110;
        /// How far in a full-scale peak pushes the line.
        constant float MAXLEN  = 0.070;
        /// Nothing is drawn past this depth, and the glow is faded to nothing by
        /// it: interior pixels resolve to a nearest-path point that is
        /// meaningless for them, and light reaching that far drew faint vertical
        /// lines down the frame where the corners meet the straight edges.
        constant float REACH   = 0.125;
        constant float PI_     = 3.14159265;

        struct EqData {
            float swell;
            float body;
            float pad0;
            float pad1;
            float level[BINS];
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

        /// The spectrum as a curve: seven bins under a bell, and its slope.
        static inline float2 curveAt(float x, constant EqData &s) {
            float at = x * float(BINS - 1);
            int mid = int(round(at));
            float sum = 0.0, lean = 0.0, weight = 0.0, leanWeight = 0.0;
            for (int k = -3; k <= 3; k++) {
                int i = clamp(mid + k, 0, BINS - 1);
                float d = float(mid + k) - at;
                float w = exp(-d * d * 0.42);
                sum += s.level[i] * w;
                weight += w;
                float dw = 0.84 * d * w;
                lean += s.level[i] * dw;
                leanWeight += dw;
            }
            float value = sum / weight;
            return float2(value, (lean - value * leanWeight) / weight * float(BINS - 1));
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant EqData &s [[buffer(1)]])
        {
            if (s.body < 0.003) { return float4(0.0, 0.0, 0.0, 1.0); }
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y)
                        / u.resolution;
            // Height units: one unit tall, `aspect` units wide. Every length
            // below is in these, so a peak is the same size on every edge.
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
            if (depth > REACH) { return float4(0.0, 0.0, 0.0, 1.0); }

            float halfPerimeter = 2.0 * inner.x + 2.0 * inner.y + PI_ * radius;
            float arc = arcPosition(p, q, inner, radius);
            float t = clamp(arc / halfPerimeter, 0.0, 1.0);

            float2 curve = curveAt(t, s);
            float px = 1.0 / u.resolution.y;

            // Distance to the line itself, not straight in from the edge, so it
            // stays one width as it climbs the side of a peak.
            float len = curve.x * MAXLEN;
            float slope = curve.y * MAXLEN / halfPerimeter;
            float off = (depth - len) / sqrt(1.0 + slope * slope);
            float wide = max(0.0013, px * 0.9);
            float line = exp(-off * off / (wide * wide)) * min(0.0013 / wide, 1.0);

            // Light spills from the line back toward the edge, a little, so a
            // peak has some body to it. Almost none goes inward.
            float back = depth < len ? exp(-(len - depth) * 30.0) : 0.0;
            float glow = exp(-abs(off) * 85.0);
            float fade = (1.0 - smoothstep(REACH * 0.6, REACH, depth))
                       * smoothstep(-0.014, 0.0, depth);

            // Blue at the bottom through cyan to a warm top end.
            float3 lowC = float3(0.16, 0.36, 1.00);
            float3 midC = float3(0.14, 0.86, 0.88);
            float3 hiC  = float3(1.00, 0.66, 0.34);
            float3 base = (t < 0.55) ? mix(lowC, midC, t / 0.55)
                                     : mix(midC, hiC, (t - 0.55) / 0.45);

            float lift = 0.75 + s.swell * 0.45;
            float3 col = mix(base, float3(1.0), 0.30) * line * (0.42 + curve.x * 0.75) * lift;
            col += base * (glow * 0.17 + back * 0.15) * (0.25 + curve.x) * lift;
            col *= fade * s.body;
            return finishOverlay(col, vs.position.xy, 0.85, u);
        }
        """
    }
}
