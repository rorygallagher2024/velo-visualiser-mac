import Foundation
import Metal

/// "Abstract Waveform" — the last nine seconds, propagating outward.
///
/// The same nine-second, three-band history a DAW timeline would scroll left to
/// right, mapped instead onto radius: **distance from a source is time into the
/// past**. Every ring is a moment of the track still travelling outward, so a
/// kick three seconds ago is a shell of a particular size, and a steady four to
/// the floor lays down evenly spaced concentric rings — the bar structure of
/// the music, drawn as geometry.
///
/// One source per band, placed on a slowly turning triangle, so the three
/// wavefronts cross and interfere. Bass rings are broad and slow to fade, treble
/// rings are fine and short-lived, which is what those bands sound like.
///
/// Why this rather than the timeline it replaces: as a scrolling waveform this
/// was six antialiased hairlines a pixel and a half wide, three of them mirrored
/// about their own axis, with everything else black. The self-test had it at
/// 0.07% of the frame lit — it was reporting the scene as blank, and it was
/// right. The data underneath is far better than that: nine seconds of
/// Linkwitz-Riley split, auto-gained, committed on sample boundaries. It
/// deserved a form that uses it.
final class AbstractWaveformScene: VeloScene {

    let name = "Abstract Waveform"

    private let history = WaveHistory()
    var historyBuffer: MTLBuffer? { history.gpuBuffer }

    /// Band levels now; the sources' orbit is evaluated in the shader, which
    /// needs to know where each one was at arbitrary times in the past.
    private var level = [Float](repeating: 0, count: 3)
    private var tint = [(Float, Float, Float)](repeating: (1, 1, 1), count: 3)

    private var gate = BandGate()
    private var clock: Float = 0

    init() {
        // Colour from the geometric centre of each band, through the same
        // wavelength mapping Cymatics uses: the crossovers are at 200 Hz and
        // 2 kHz, so the bands centre near 63 Hz, 630 Hz and 6.3 kHz — deep red,
        // green, and violet. Physically derived rather than picked, and it
        // matches the colours the rest of the app now speaks in.
        tint[0] = SpectralColour.rgb(forHz: 63)
        tint[1] = SpectralColour.rgb(forHz: 632)
        tint[2] = SpectralColour.rgb(forHz: 6320)
    }

    func prepare(device: MTLDevice) { history.prepare(device: device) }

    func update(audio: AudioEngine, dt: Float) {
        history.consume(audio: audio)
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt

        level[0] = gate.level[0]
        level[1] = gate.level[2]
        level[2] = gate.level[3]
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: 28)
        p[0] = history.headFraction
        p[1] = history.dynamics
        p[2] = gate.presence
        p[3] = clock
        for b in 0..<3 {
            let o = 4 + b * 4
            p[o] = level[b]
            p[o + 1] = 0
            p[o + 2] = 0
            p[o + 3] = 0
        }
        for b in 0..<3 {
            let o = 16 + b * 4
            p[o] = tint[b].0
            p[o + 1] = tint[b].1
            p[o + 2] = tint[b].2
            p[o + 3] = 0
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)

        constant int   SLICES  = \(WaveHistory.slices);
        constant int   FIELDS  = \(WaveHistory.fields);
        constant float VISIBLE = \(WaveHistory.visible).0;

        /// Slices of history per unit of screen height.
        ///
        /// Set so the full nine seconds spans about one and a half screen
        /// heights, which puts the oldest audio just past the corners. At 128
        /// bpm that lands successive beats roughly a twelfth of the screen
        /// apart, so the bar grid is legible as rings without crowding.
        constant float SLICES_PER_UNIT = 2560.0;

        struct Data {
            float head;
            float dynamics;
            float presence;
            float clock;
            float4 source[3];   // x = current level for this band
            float4 tint[3];
        };

        constant float ORBIT_R    = 0.30;
        constant float ORBIT_SPIN = 0.22;
        /// Screen units the wave travels per second. The reciprocal of the
        /// slices-per-unit mapping and the column duration.
        constant float WAVE_SPEED = 1.0 / (SLICES_PER_UNIT * \(WaveHistory.sliceSeconds));

        /// Where band `b`'s source was at time `t`.
        static inline float2 sourceAt(float t, int b) {
            float a = t * ORBIT_SPIN + float(b) * 2.0943951;
            return float2(cos(a) * ORBIT_R, sin(a) * ORBIT_R * 0.82);
        }

        static inline int wrapSlice(int si) {
            int t = si % SLICES;
            return t < 0 ? t + SLICES : t;
        }

        /// One band's envelope at a fractional slice, linearly interpolated.
        static inline float bandAt(device const float *h, float s, int field) {
            float fl = floor(s);
            float f = s - fl;
            int a = wrapSlice(int(fl)) * FIELDS + field;
            int b = wrapSlice(int(fl) + 1) * FIELDS + field;
            return mix(h[a], h[b], f);
        }

        /// The same, averaged over one pixel's worth of history.
        ///
        /// At 1080p a pixel spans about 2.4 columns, and a single tap through
        /// that footprint is undersampling: the envelope's own detail beats
        /// against the pixel grid and lays a stipple of vertical dashes over the
        /// rings. Three taps across the footprint is a box prefilter, and it is
        /// the difference between rings that are clean at any resolution and
        /// rings that shimmer at some of them.
        static inline float bandAvg(device const float *h, float s, int field,
                                    float span) {
            return (bandAt(h, s - span * 0.34, field)
                  + bandAt(h, s, field)
                  + bandAt(h, s + span * 0.34, field)) * (1.0 / 3.0);
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     device const float *h [[buffer(2)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y)
                        / u.resolution;
            float2 p = (uv - 0.5) * float2(aspect, 1.0);

            // One pixel, in the same units the history is measured in. Used to
            // set the ridge width, so the rings stay a constant thickness on
            // screen instead of thinning out at 4K.
            float sliceStep = SLICES_PER_UNIT / u.resolution.y;

            float3 col = float3(0.0);

            for (int b = 0; b < 3; ++b) {
                // Retarded time. The ring passing through this pixel left the
                // source when the source was somewhere else, so the distance
                // that sets its age depends on where the source was — which
                // depends on that distance. Solved by iterating: guess with the
                // present position, use it to find the emission time, look up
                // where the source was then, repeat.
                //
                // This is what makes the wavefronts genuinely Doppler-shifted
                // rather than a concentric pattern sliding around. The rings
                // bunch ahead of each orbiting source and stretch out behind
                // it, and no two are concentric with each other.
                float dist = length(p - sourceAt(d.clock, b));
                for (int it = 0; it < 2; ++it) {
                    float emitted = d.clock - dist / WAVE_SPEED;
                    dist = length(p - sourceAt(emitted, b));
                }
                float s = d.head - dist * SLICES_PER_UNIT;

                // Older than the history holds: nothing to draw, and reading
                // there would wrap round to the newest audio and paint a false
                // ring at a fixed radius.
                if (d.head - s > VISIBLE) { continue; }

                float env = bandAvg(h, s, b, sliceStep);

                // A ridge filter along the radius. The envelope alone gives
                // soft blobs; subtracting its neighbours leaves the leading and
                // trailing edges, which is what turns a transient into a ring
                // rather than a smear. Bass is filtered wider than treble,
                // because a kick occupies more time than a hat does.
                float w = sliceStep * (9.5 - float(b) * 2.4);
                float inner = bandAvg(h, s - w, b, sliceStep);
                float outer = bandAvg(h, s + w, b, sliceStep);
                float ridge = max(env - 0.5 * (inner + outer), 0.0);

                // Two-dimensional spreading, softened near the source so the
                // middle does not blow out.
                float spread = 1.0 / sqrt(0.16 + dist * 2.2);
                // The oldest rings fade rather than stopping at a hard edge.
                float age = (d.head - s) / VISIBLE;
                float fade = 1.0 - age * age;

                float body = env * 0.11;
                float edge = ridge * (4.2 + float(b) * 2.8);
                col += d.tint[b].xyz * (body + edge) * spread * fade;

                // The emitter itself, pulsing with that band right now.
                // The emitter is drawn at where it is now, not at the
                // retarded distance, which is why this uses its own measure.
                float here = length(p - sourceAt(d.clock, b));
                float core = exp(-here * here * 210.0);
                col += d.tint[b].xyz * core * (0.14 + d.source[b].x * 0.85);
            }

            col *= 0.42 + d.presence * 0.72;
            // Three sets of rings crossing add up fast, and without this every
            // intersection clips to white — losing exactly the interference the
            // scene exists to show.
            col = col / (1.0 + col * 0.80);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
