import Foundation
import Metal

/// "Cymatics" — sand on a vibrating plate, one figure per frequency.
///
/// Nine grains-of-sand fields share a plate. Each is driven by one peak in the
/// spectrum, and each settles into that peak's own Chladni figure: the standing
/// wave a plate develops when it is driven at a resonance, with the sand
/// collecting along the lines where the plate is not moving. Every colour in
/// the picture is therefore one frequency, and the shape that colour draws is
/// the shape that frequency genuinely makes.
///
/// **The grains are not placed on the pattern, they find it.** A grain sitting
/// on an antinode is thrown into the air on every cycle and lands somewhere
/// else; a grain on a nodal line is not thrown at all, so it stays. Run that
/// and the sand migrates on its own, which is the whole reason Chladni's
/// experiment is beautiful — nobody draws the figure, it precipitates. Here the
/// jitter is scaled by the local displacement, so grains bounce hard where the
/// plate is moving and go still where it is not, and a sustained note visibly
/// crystallises out of a haze over about a second.
///
/// **Mode number comes from frequency, as it does in the physics.** A plate's
/// resonances rise with the number of nodal lines, so the mode table is walked
/// in order of m^2 + n^2 and indexed by where the peak sits in the audible
/// range. Bass draws a few broad lines, treble draws a fine lattice. Nothing
/// about that is a stylistic choice; it is what the plate does.
///
/// **Colour is wavelength, not hue.** See `SpectralColour`: the peak's
/// frequency is mapped by octave onto 380-700 nm and pushed through the CIE
/// colour matching functions, so a kick lands at deep red and a hi-hat at
/// violet, and the mid-range is brilliant because that is where the eye is.
final class CymaticsScene: VeloScene {

    let name = "Cymatics"

    private static let slots = 9
    private static let perSlot = 1500
    private static let grains = slots * perSlot

    let draw = SceneDraw.points(CymaticsScene.grains)

    // Grain state, in plate coordinates on [0,1] x [0,1].
    private let gx = ScratchField<Float>(grains)
    private let gy = ScratchField<Float>(grains)
    private let gvx = ScratchField<Float>(grains)
    private let gvy = ScratchField<Float>(grains)
    /// How still a grain is, eased. Settled grains are the ones that draw the
    /// figure, so this is what brightness is built from.
    private let settle = ScratchField<Float>(grains)

    /// Mode numbers per slot, and the drive behind them.
    private var modeM = [Float](repeating: 1, count: slots)
    private var modeN = [Float](repeating: 2, count: slots)
    private var amp = [Float](repeating: 0, count: slots)
    /// Per-slot drive phase and symmetry, both drifting.
    ///
    /// The plain antisymmetric Chladni combination has a property that is
    /// invisible in the algebra and glaring on screen: A(x, x) is identically
    /// zero for every mode, so the main diagonal is a nodal line for all of
    /// them, always. Nine colours therefore piled sand along the same corner-
    /// to-corner line and it never moved — which is ugly, and on an OLED panel
    /// it is a burn-in risk rather than merely ugly. The anti-diagonal does the
    /// same whenever m and n share parity.
    ///
    /// Two changes break it. The blend below runs the second term's sign
    /// continuously from -1 to +1 instead of fixing it at -1, and at anything
    /// other than -1 the diagonal is no longer a node. And each term gets its
    /// own slowly drifting phase, which both translates the figure across the
    /// plate and morphs it, so no line has a fixed home to burn into.
    private var phaseAX = [Float](repeating: 0, count: slots)
    private var phaseAY = [Float](repeating: 0, count: slots)
    private var phaseBX = [Float](repeating: 0, count: slots)
    private var phaseBY = [Float](repeating: 0, count: slots)
    private var blend = [Float](repeating: -1, count: slots)
    private var tint = [(Float, Float, Float)](repeating: (1, 1, 1), count: slots)

    /// Every (m, n) with m < n, in the order a plate reaches them.
    private let modes: [(Float, Float)] = {
        var pairs: [(Int, Int)] = []
        for n in 2...10 {
            for m in 1..<n { pairs.append((m, n)) }
        }
        pairs.sort { $0.0 * $0.0 + $0.1 * $0.1 < $1.0 * $1.0 + $1.1 * $1.1 }
        return pairs.map { (Float($0.0), Float($0.1)) }
    }()

    private var floorLearn = SpectrumFloor(count: AudioEngine.binCount)
    private var gate = BandGate()
    private var clock: Float = 0
    private var accumulator: Float = 0
    private static let step: Float = 1.0 / 60

    private var rng = Rng(seed: 0xC17A_D17)
    private var buffer: MTLBuffer?
    var historyBuffer: MTLBuffer? { buffer }

    deinit {
        gx.deallocate(); gy.deallocate()
        gvx.deallocate(); gvy.deallocate()
        settle.deallocate()
    }

    init() {
        for i in 0..<Self.grains {
            gx[i] = rng.next()
            gy[i] = rng.next()
        }
    }

    func prepare(device: MTLDevice) {
        buffer = device.makeBuffer(
            length: Self.grains * 4 * MemoryLayout<Float>.stride,
            options: .storageModeShared)
    }

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        floorLearn.update(bins: audio.currentBins(), dt: dt)
        clock += dt

        driftSymmetry()
        pickPeaks(dt: dt)

        accumulator = min(accumulator + dt, Self.step * 4)
        while accumulator >= Self.step {
            accumulator -= Self.step
            shake(dt: Self.step)
        }
        publish()
    }

    /// Walk each slot's phase and symmetry.
    ///
    /// Periods of a minute or two: fast enough that nothing sits still long
    /// enough to burn in, slow enough that a figure still reads as settling
    /// rather than being dragged around.
    private func driftSymmetry() {
        for slot in 0..<Self.slots {
            let f = Float(slot)
            phaseAX[slot] = 0.19 * sin(clock * 0.047 + f * 1.7)
            phaseAY[slot] = 0.19 * sin(clock * 0.039 + f * 2.9)
            phaseBX[slot] = 0.19 * sin(clock * 0.053 + f * 0.8)
            phaseBY[slot] = 0.19 * sin(clock * 0.043 + f * 3.7)
            blend[slot] = sin(clock * 0.061 + f * 1.1)
        }
    }

    /// Centre frequency of an analyser bin.
    ///
    /// The bins are laid out geometrically from 20 Hz across three decades, so
    /// this is the inverse of that placement rather than a linear index.
    private static func hz(ofBin b: Int) -> Float {
        20 * powf(1000, (Float(b) + 0.5) / Float(AudioEngine.binCount))
    }

    /// The strongest, well-separated peaks in the spectrum, one per slot.
    ///
    /// Separation matters more than strength. Neighbouring bins of one loud
    /// note would otherwise take every slot, and the plate would show nine
    /// copies of nearly the same figure in nearly the same colour — which is
    /// both less informative and much less interesting to look at than nine
    /// parts of the spectrum.
    private func pickPeaks(dt: Float) {
        let values = floorLearn.value
        var taken = [Bool](repeating: false, count: values.count)
        let separation = 7

        for slot in 0..<Self.slots {
            var bestBin = -1
            var bestValue: Float = 0.035
            for b in values.indices where !taken[b] {
                if values[b] > bestValue { bestValue = values[b]; bestBin = b }
            }

            let target: Float
            if bestBin >= 0 {
                for b in max(0, bestBin - separation)...min(values.count - 1, bestBin + separation) {
                    taken[b] = true
                }
                let f = Self.hz(ofBin: bestBin)
                let position = SpectralColour.position(ofHz: f)
                let index = min(Int(position * Float(modes.count - 1)), modes.count - 1)
                // The mode only changes while the slot is quiet. Swapping the
                // figure under a set of settled grains mid-note reads as a
                // glitch; letting it change as the note dies reads as the plate
                // being re-driven.
                if amp[slot] < 0.12 {
                    modeM[slot] = modes[index].0
                    modeN[slot] = modes[index].1
                    tint[slot] = SpectralColour.rgb(forHz: f)
                }
                target = bestValue
            } else {
                target = 0
            }

            let rate: Float = target > amp[slot] ? 6 : 1.6
            amp[slot] += (target - amp[slot]) * min(rate * dt, 1)
        }
    }

    /// One step of the plate.
    private func shake(dt: Float) {
        let pi = Float.pi
        for slot in 0..<Self.slots {
            let a = amp[slot]
            let m = modeM[slot]
            let n = modeN[slot]
            let ax = phaseAX[slot], ay = phaseAY[slot]
            let bx = phaseBX[slot], by = phaseBY[slot]
            let phi = blend[slot]
            let start = slot * Self.perSlot

            // Nothing driving this slot: let its grains coast to a stop rather
            // than freezing them, so a figure decays instead of switching off.
            let drive = a
            let jitterScale = 0.55 * drive
            let driftScale = 1.35 * drive
            let damp = expf(-5.5 * dt)

            for k in 0..<Self.perSlot {
                let i = start + k
                let x = gx[i], y = gy[i]

                let ux = x + ax, uy = y + ay
                let vx0 = x + bx, vy0 = y + by
                let cnx = cos(n * pi * ux), cmy = cos(m * pi * uy)
                let cmx = cos(m * pi * vx0), cny = cos(n * pi * vy0)
                let displacement = cnx * cmy + phi * cmx * cny

                let snx = sin(n * pi * ux), smy = sin(m * pi * uy)
                let smx = sin(m * pi * vx0), sny = sin(n * pi * vy0)
                var dAdx = -n * pi * snx * cmy - phi * m * pi * smx * cny
                var dAdy = -m * pi * cnx * smy - phi * n * pi * cmx * sny
                let glen = sqrt(dAdx * dAdx + dAdy * dAdy) + 1e-5
                dAdx /= glen
                dAdy /= glen

                // Downhill on |displacement|, toward the nearest nodal line.
                let sign: Float = displacement >= 0 ? 1 : -1
                var vx = gvx[i] - sign * dAdx * driftScale * dt
                var vy = gvy[i] - sign * dAdy * driftScale * dt

                // Thrown about in proportion to how hard the plate is moving
                // here. This is the part that does the sorting: it is violent on
                // the antinodes and nothing at all on the nodes.
                let agitation = abs(displacement) * jitterScale
                vx += (rng.next() * 2 - 1) * agitation * dt * 8
                vy += (rng.next() * 2 - 1) * agitation * dt * 8

                vx *= damp
                vy *= damp

                var nx = x + vx * dt
                var ny = y + vy * dt
                if nx < 0 { nx = -nx; vx = -vx }
                if nx > 1 { nx = 2 - nx; vx = -vx }
                if ny < 0 { ny = -ny; vy = -vy }
                if ny > 1 { ny = 2 - ny; vy = -vy }

                gx[i] = nx
                gy[i] = ny
                gvx[i] = vx
                gvy[i] = vy

                let speed = sqrt(vx * vx + vy * vy)
                let still = 1 / (1 + speed * 26)
                settle[i] += (still - settle[i]) * min(4 * dt, 1)
            }
        }
    }

    private func publish() {
        guard let buffer else { return }
        let p = buffer.contents().bindMemory(
            to: Float.self, capacity: Self.grains * 4)
        for slot in 0..<Self.slots {
            let start = slot * Self.perSlot
            let a = amp[slot]
            for k in 0..<Self.perSlot {
                let i = start + k
                let o = i * 4
                p[o] = gx[i]
                p[o + 1] = gy[i]
                // Settled grains carry the figure, so they are what gets lit.
                p[o + 2] = a * (0.34 + settle[i] * 0.86)
                p[o + 3] = Float(slot)
            }
        }
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let p = pointer.bindMemory(to: Float.self, capacity: Self.slots * 4 + 4)
        for slot in 0..<Self.slots {
            let o = slot * 4
            p[o] = tint[slot].0
            p[o + 1] = tint[slot].1
            p[o + 2] = tint[slot].2
            p[o + 3] = amp[slot]
        }
        let g = Self.slots * 4
        p[g] = gate.presence
        p[g + 1] = BeatBus.current.visualEnvelope
        p[g + 2] = clock
        p[g + 3] = 0
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)

        constant int SLOTS = \(Self.slots);

        struct Data {
            float4 slot[SLOTS];
            float4 globals;   // presence, beat, clock, unused
        };

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float3 tint;
            float  bright;
        };

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant Data &d [[buffer(1)]],
                                device const float4 *grains [[buffer(2)]])
        {
            float px = max(u.resolution.y / 1080.0, 1.0);
            float4 g = grains[vid];

            VSOut out;
            if (g.z < 0.006) {
                out.position = float4(1e6, 1e6, 0.0, 1.0);
                out.size = 0.0;
                out.tint = float3(0.0);
                out.bright = 0.0;
                return out;
            }

            int slot = clamp(int(g.w), 0, SLOTS - 1);
            // The plate fills the frame. A rectangular plate is as real as a
            // square one, and the figures stretch with it exactly as they would.
            out.position = float4(g.x * 2.0 - 1.0, g.y * 2.0 - 1.0, 0.0, 1.0);
            // Settled grains draw slightly finer, which sharpens the nodal
            // lines as they form instead of thickening them.
            out.size = clamp((3.5 - g.z * 0.9) * px, 1.4, 6.5);
            out.tint = d.slot[slot].xyz;
            out.bright = g.z;
            return out;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     float2 pc [[point_coord]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]])
        {
            float2 c = pc * 2.0 - 1.0;
            float r2 = dot(c, c);
            if (r2 > 1.0) { discard_fragment(); }

            float core = exp(-r2 * 5.0);
            float halo = exp(-r2 * 1.5) * 0.28;

            float beat = d.globals.y;
            float3 col = vs.tint * (core + halo) * vs.bright
                       * (3.1 + beat * 0.8);

            // Grains pile up on the nodal lines and their sprites overlap many
            // deep, so the lines would clip to white without this and the
            // spectral colour — the entire point of the scene — would be lost
            // exactly where the figure is sharpest.
            col = col / (1.0 + col * 0.55);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}

/// Deterministic, so the self-test's signal and silence renders differ only
/// because of the audio.
private struct Rng {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 24)
    }
}
