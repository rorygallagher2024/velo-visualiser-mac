import Foundation
import Metal

/// "Ink Bloom" — ink in water, solved rather than faked.
///
/// This runs an actual incompressible fluid on a 128 x 72 grid: Stam's stable
/// solver, with semi-Lagrangian advection, a Jacobi pressure projection that
/// makes the velocity field divergence-free, and vorticity confinement to put
/// back the small curl that the advection step numerically eats. The audio does
/// not move the ink. The audio pushes fluid, and the ink goes where the fluid
/// takes it.
///
/// That distinction is the entire reason for the expense. Noise-based smoke
/// looks like smoke standing still — it shimmers in place, because every pixel
/// is an independent function of position and time. Real advection carries
/// history: a curl thrown off by a bass hit two seconds ago is still travelling,
/// still winding around itself, still interacting with what came after it. You
/// cannot get that from a hash function, and it is the thing the eye recognises
/// as fluid.
///
/// **Why it stays out of the middle.** Emitters sit on the left and right edges
/// and push inward, and dissipation is tuned so the ink thins out before it
/// reaches the centre. Over a camera feed that leaves the subject's face in the
/// clear while the frame's edges move.
///
/// **Why the projection matters.** Skip it and the velocity field has sources
/// and sinks in it — fluid appears and vanishes, and the result reads as
/// billowing noise. Twenty Jacobi iterations is enough to look right at this
/// grid size; the residual left over is smaller than a cell.
final class InkBloomScene: VeloScene {

    let name = "Ink Bloom"

    private static let nx = 128
    private static let ny = 72
    /// One cell of border on every side, which is what lets the interior loops
    /// read i±1 and j±1 without testing for the edge on every access.
    private static let w = nx + 2
    private static let h = ny + 2
    private static let cellCount = w * h

    /// Cells per unit height. The grid is 128 x 72 over a 16:9 domain, so cells
    /// are square and one spacing serves both axes.
    private static let n: Float = Float(ny)
    /// Pressure iterations. Twenty is the number usually quoted, but the
    /// residual it is chasing is already below a cell's worth by fourteen at
    /// this grid size, and the last six were costing more than they showed.
    private static let jacobiIterations = 14
    private static let step: Float = 1.0 / 60

    private var u = ScratchField<Float>(cellCount)
    private var v = ScratchField<Float>(cellCount)
    private var uPrev = ScratchField<Float>(cellCount)
    private var vPrev = ScratchField<Float>(cellCount)
    private var ink = ScratchField<Float>(cellCount)
    private var inkPrev = ScratchField<Float>(cellCount)
    private var pressure = ScratchField<Float>(cellCount)
    private var divergence = ScratchField<Float>(cellCount)
    private var curl = ScratchField<Float>(cellCount)
    private var forward = ScratchField<Float>(cellCount)
    private var backward = ScratchField<Float>(cellCount)

    private var gate = BandGate()
    private var accumulator: Float = 0
    private var clock: Float = 0
    private var beatKick: Float = 0
    private var lastBeat = 0

    private var field: MTLBuffer?
    var historyBuffer: MTLBuffer? { field }

    deinit {
        for f in [u, v, uPrev, vPrev, ink, inkPrev,
                  pressure, divergence, curl, forward, backward] {
            f.deallocate()
        }
    }

    func prepare(device: MTLDevice) {
        // float2 per interior cell: ink density, and flow speed for the rim.
        field = device.makeBuffer(
            length: Self.nx * Self.ny * 2 * MemoryLayout<Float>.stride,
            options: .storageModeShared)
    }

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt

        let bus = BeatBus.current
        if BeatBus.showBeatsOnVisuals, bus.beatCount != lastBeat { beatKick = 1 }
        lastBeat = bus.beatCount
        beatKick = max(0, beatKick - dt * 2.2)

        accumulator = min(accumulator + dt, Self.step * 4)
        while accumulator >= Self.step {
            accumulator -= Self.step
            simulate(dt: Self.step)
        }
        publish()
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let f = pointer.bindMemory(to: Float.self, capacity: 4)
        f[0] = gate.presence
        f[1] = gate.level[3]
        f[2] = clock
        f[3] = beatKick
    }

    private static func index(_ i: Int, _ j: Int) -> Int { i + w * j }

    // MARK: - Solver

    private func simulate(dt: Float) {
        inject(dt: dt)
        buoyancy(dt: dt)
        confineVorticity(dt: dt)

        project()
        swap(&u, &uPrev)
        swap(&v, &vPrev)
        // Velocity self-advects through the field as it was, not as it is
        // becoming: tracing u through a u that is halfway through being
        // rewritten mixes two timesteps and the curl decays wrongly.
        advect(u, uPrev, velU: uPrev, velV: vPrev, dt: dt)
        advect(v, vPrev, velU: uPrev, velV: vPrev, dt: dt)
        project()

        swap(&ink, &inkPrev)
        advectInk(ink, inkPrev, dt: dt)
        dissipate(dt: dt)
    }

    /// Emitters on the side walls, one per band, drifting slowly up and down so
    /// the plumes never settle into a fixed pattern.
    private func inject(dt: Float) {
        let bands = [gate.level[0], gate.level[1], gate.level[2], gate.level[3]]
        for (slot, amount) in bands.enumerated() {
            guard amount > 0.01 else { continue }
            let phase = clock * (0.11 + Float(slot) * 0.043) + Float(slot) * 1.7
            let drift = sin(phase) * 0.34 + sin(phase * 0.63 + 1.1) * 0.14
            // Alternate sides, so the two walls do not pulse in unison.
            let leftSide = slot % 2 == 0
            let jc = Int((0.5 + drift * 0.92) * Float(Self.ny - 10)) + 5
            let ic = leftSide ? 4 : Self.nx - 3
            // Bass is a wide slow plume; treble a narrow fast one. That mapping
            // is what makes the low end read as weight and the top end as spray.
            let radius = 7 - slot
            let push = (leftSide ? 1 : -1) * (0.55 + Float(slot) * 0.45) * (0.4 + amount)
            let density = amount * (0.95 - Float(slot) * 0.14) * (1 + beatKick * 0.7)
            emit(ic: ic, jc: jc, radius: radius, push: push,
                 density: density, slot: slot, dt: dt)
        }
    }

    private func emit(ic: Int, jc: Int, radius: Int, push: Float,
                      density: Float, slot: Int, dt: Float) {
        let r2 = Float(radius * radius)
        for dj in -radius...radius {
            let j = jc + dj
            guard j >= 1, j <= Self.ny else { continue }
            for di in -radius...radius {
                let i = ic + di
                guard i >= 1, i <= Self.nx else { continue }
                let d2 = Float(di * di + dj * dj)
                guard d2 <= r2 else { continue }
                let falloff = 1 - d2 / r2
                let k = Self.index(i, j)
                ink[k] = min(ink[k] + density * falloff * dt * 8, 1.4)
                u[k] += push * falloff * dt * 34
                // A little vertical scatter, or every plume is a flat jet.
                let tilt = sin(clock * 0.7 + Float(slot) * 2.1 + Float(dj) * 0.3)
                v[k] += tilt * falloff * dt * 15
            }
        }
    }

    /// A slight lift where the ink is densest.
    ///
    /// Kept very small deliberately. Buoyancy is a *persistent* force, so with
    /// only the velocity damping to oppose it the field settles at a terminal
    /// updraft — which at anything like a physical strength crossed the grid in
    /// under two seconds and pinned every plume against the top of the frame.
    /// What is wanted here is a lean, not a chimney: the plumes are supposed to
    /// cross the frame, which is the emitters' job, not gravity's.
    private func buoyancy(dt: Float) {
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                v[k] += ink[k] * 0.02 * dt
            }
        }
    }

    /// Put back the curl that semi-Lagrangian advection loses.
    ///
    /// Advection is unconditionally stable, which is why the whole method works,
    /// but it pays for that by being diffusive: every step smooths the field a
    /// little, and small vortices — the detail that makes fluid look like fluid
    /// rather than like fog — die first. This finds what rotation survives and
    /// pushes energy back into it.
    private func confineVorticity(dt: Float) {
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                curl[k] = 0.5 * ((v[k + 1] - v[k - 1]) - (u[k + Self.w] - u[k - Self.w]))
            }
        }
        let strength: Float = 5.2
        for j in 2..<Self.ny {
            for i in 2..<Self.nx {
                let k = Self.index(i, j)
                let dx = 0.5 * (abs(curl[k + 1]) - abs(curl[k - 1]))
                let dy = 0.5 * (abs(curl[k + Self.w]) - abs(curl[k - Self.w]))
                let len = sqrt(dx * dx + dy * dy) + 1e-5
                u[k] += strength * dt * (dy / len) * curl[k]
                v[k] -= strength * dt * (dx / len) * curl[k]
            }
        }
    }

    /// Make the velocity field divergence-free.
    private func project() {
        let h = 1 / Self.n
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                divergence[k] = -0.5 * h
                    * ((u[k + 1] - u[k - 1]) + (v[k + Self.w] - v[k - Self.w]))
                pressure[k] = 0
            }
        }
        openBoundary(divergence)
        openBoundary(pressure)

        for _ in 0..<Self.jacobiIterations {
            for j in 1...Self.ny {
                for i in 1...Self.nx {
                    let k = Self.index(i, j)
                    pressure[k] = (divergence[k] + pressure[k - 1] + pressure[k + 1]
                        + pressure[k - Self.w] + pressure[k + Self.w]) * 0.25
                }
            }
            openBoundary(pressure)
        }

        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                u[k] -= 0.5 * (pressure[k + 1] - pressure[k - 1]) / h
                v[k] -= 0.5 * (pressure[k + Self.w] - pressure[k - Self.w]) / h
            }
        }
        openBoundary(u)
        openBoundary(v)
    }

    /// Carry `src` along the velocity field into `dst`.
    ///
    /// The velocity is passed in rather than read from the scene's own fields,
    /// because `dst` is frequently one of those fields — and taking it `inout`
    /// while the body also read it is an exclusivity violation that Swift traps
    /// on, correctly.
    private func advect(_ dst: ScratchField<Float>, _ src: ScratchField<Float>,
                        velU: ScratchField<Float>, velV: ScratchField<Float>, dt: Float) {
        let dt0 = dt * Self.n
        let maxX = Float(Self.nx) + 0.5
        let maxY = Float(Self.ny) + 0.5
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                // Trace this cell's contents back to where they came from, then
                // read there. Backwards rather than forwards because a backward
                // trace always lands somewhere, so nothing can be left unfilled.
                var x = Float(i) - dt0 * velU[k]
                var y = Float(j) - dt0 * velV[k]
                x = min(max(x, 0.5), maxX)
                y = min(max(y, 0.5), maxY)
                let i0 = Int(x), j0 = Int(y)
                let i1 = i0 + 1, j1 = j0 + 1
                let s1 = x - Float(i0), s0 = 1 - s1
                let t1 = y - Float(j0), t0 = 1 - t1
                dst[k] = s0 * (t0 * src[Self.index(i0, j0)] + t1 * src[Self.index(i0, j1)])
                    + s1 * (t0 * src[Self.index(i1, j0)] + t1 * src[Self.index(i1, j1)])
            }
        }
        openBoundary(dst)
    }

    /// Second-order advection for the ink, by MacCormack correction.
    ///
    /// Plain semi-Lagrangian advection is first-order, and its error is purely
    /// diffusive: every step the scalar is resampled through a bilinear filter,
    /// and a bilinear filter is a blur. Over a few hundred steps a filament of
    /// ink is smeared into a haze whatever the velocity field is doing, and the
    /// result loses the one thing that made it worth simulating. The tuning
    /// options either side of that are both bad — dissipate hard and the ink
    /// dies before it travels anywhere, dissipate gently and the haze fills the
    /// frame.
    ///
    /// So advect forward, then advect that result *backward*. If the scheme were
    /// exact the round trip would land on the original, and whatever it misses
    /// by is the error — which can then simply be subtracted off. That leaves a
    /// second-order scheme for three cheap passes instead of one, and filaments
    /// survive long enough to be carried somewhere.
    ///
    /// The correction has to be clamped to the values the forward trace actually
    /// sampled. Unclamped it overshoots at sharp fronts, and negative ink shows
    /// up as hard black notches punched through the middle of a plume.
    private func advectInk(_ dst: ScratchField<Float>, _ src: ScratchField<Float>, dt: Float) {
        advect(forward, src, velU: u, velV: v, dt: dt)
        clearBoundary(forward)
        advect(backward, forward, velU: u, velV: v, dt: -dt)
        clearBoundary(backward)

        let dt0 = dt * Self.n
        let maxX = Float(Self.nx) + 0.5
        let maxY = Float(Self.ny) + 0.5
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                var x = Float(i) - dt0 * u[k]
                var y = Float(j) - dt0 * v[k]
                x = min(max(x, 0.5), maxX)
                y = min(max(y, 0.5), maxY)
                let i0 = Int(x), j0 = Int(y)
                let a = src[Self.index(i0, j0)]
                let b = src[Self.index(i0 + 1, j0)]
                let c = src[Self.index(i0, j0 + 1)]
                let d = src[Self.index(i0 + 1, j0 + 1)]
                let lo = min(min(a, b), min(c, d))
                let hi = max(max(a, b), max(c, d))
                let corrected = forward[k] + 0.5 * (src[k] - backward[k])
                dst[k] = min(max(corrected, lo), hi)
            }
        }
        clearBoundary(dst)
    }

    /// Ink that reaches an edge is gone.
    ///
    /// Copying the interior outward is right for velocity but wrong for a
    /// scalar: the duplicated edge row is what the backward trace reads when it
    /// clamps, so ink arriving at the boundary is handed straight back to the
    /// cell it came from. It pools against the top of the frame and never
    /// leaves, which is exactly what it was doing. Zero means the domain has an
    /// outside for the ink to go to.
    private func clearBoundary(_ x: ScratchField<Float>) {
        for j in 0...(Self.ny + 1) {
            x[Self.index(0, j)] = 0
            x[Self.index(Self.nx + 1, j)] = 0
        }
        for i in 0...(Self.nx + 1) {
            x[Self.index(i, 0)] = 0
            x[Self.index(i, Self.ny + 1)] = 0
        }
    }

    /// Open edges: copy the interior outward, so fluid leaves the domain instead
    /// of bouncing off a wall the audience cannot see.
    private func openBoundary(_ x: ScratchField<Float>) {
        for j in 1...Self.ny {
            x[Self.index(0, j)] = x[Self.index(1, j)]
            x[Self.index(Self.nx + 1, j)] = x[Self.index(Self.nx, j)]
        }
        for i in 0...(Self.nx + 1) {
            x[Self.index(i, 0)] = x[Self.index(i, 1)]
            x[Self.index(i, Self.ny + 1)] = x[Self.index(i, Self.ny)]
        }
    }

    private func dissipate(dt: Float) {
        // Faster in the middle than at the edges, which is what keeps the centre
        // of frame clear enough to composite over.
        let midpoint = Float(Self.nx) * 0.5
        for j in 1...Self.ny {
            for i in 1...Self.nx {
                let k = Self.index(i, j)
                let centreness = 1 - abs(Float(i) - midpoint) / midpoint
                let rate = 0.22 + centreness * centreness * 0.72
                ink[k] = max(0, ink[k] - ink[k] * rate * dt)
                u[k] *= 1 - 0.35 * dt
                v[k] *= 1 - 0.35 * dt
            }
        }
    }

    private func publish() {
        guard let field else { return }
        let p = field.contents().bindMemory(
            to: Float.self, capacity: Self.nx * Self.ny * 2)
        for j in 0..<Self.ny {
            for i in 0..<Self.nx {
                let k = Self.index(i + 1, j + 1)
                let o = (j * Self.nx + i) * 2
                p[o] = ink[k]
                p[o + 1] = sqrt(u[k] * u[k] + v[k] * v[k])
            }
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)
        \(Self.fullscreenVertexShader)

        constant int NX = \(Self.nx);
        constant int NY = \(Self.ny);

        struct Data { float presence; float treble; float clock; float kick; };

        struct Cell { float ink; float speed; };

        /// Bilinear read of the solver's grid. The grid is coarse on purpose —
        /// the fluid does not need to be per-pixel to look right, and the cost
        /// of the solver is quadratic in resolution — so the interpolation here
        /// is what turns 9216 cells into something that reads as continuous.
        static inline Cell fetchInk(device const float2 *grid, float2 g) {
            float2 c = clamp(g, float2(0.0), float2(NX - 1, NY - 1));
            int i0 = int(c.x), j0 = int(c.y);
            int i1 = min(i0 + 1, NX - 1), j1 = min(j0 + 1, NY - 1);
            float fx = c.x - float(i0), fy = c.y - float(j0);
            // Hermite the interpolation fractions. Bilinear is C0: its
            // derivative jumps at every cell boundary, and on a grid this
            // coarse that shows up as stair-stepped facets along any sharp
            // front. Smoothstepping the fractions makes the reconstruction C1
            // for the cost of two multiplies.
            fx = fx * fx * (3.0 - 2.0 * fx);
            fy = fy * fy * (3.0 - 2.0 * fy);
            float2 a = mix(grid[j0 * NX + i0], grid[j0 * NX + i1], fx);
            float2 b = mix(grid[j1 * NX + i0], grid[j1 * NX + i1], fx);
            float2 r = mix(a, b, fy);
            Cell out;
            out.ink = r.x;
            out.speed = r.y;
            return out;
        }

        fragment float4 veloFragment(VSOut vs [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     constant Data &d [[buffer(1)]],
                                     device const float2 *grid [[buffer(2)]])
        {
            float2 uv = float2(vs.position.x, u.resolution.y - vs.position.y) / u.resolution;
            float2 g = float2(uv.x * float(NX - 1), uv.y * float(NY - 1));

            Cell c = fetchInk(grid, g);
            if (c.ink < 0.085) { return float4(0.0); }

            // A second, offset read gives the gradient, and the gradient is what
            // the eye reads as an edge in smoke. Without it the ink is a soft
            // blob; with it, it has skin.
            float2 e = float2(1.1, 0.0);
            float gx = fetchInk(grid, g + e.xy).ink - fetchInk(grid, g - e.xy).ink;
            float gy = fetchInk(grid, g + e.yx).ink - fetchInk(grid, g - e.yx).ink;
            float edge = clamp(length(float2(gx, gy)) * 1.6, 0.0, 1.0);

            float dens = c.ink;
            float t = clamp(dens, 0.0, 1.4);

            // Ink, not fire. The ramp stays saturated all the way up: an earlier
            // one passed through a pale blue midpoint, and since most of the
            // frame sits at middling density most of the frame came out grey.
            float3 deep = float3(0.03, 0.06, 0.22);
            float3 mid  = float3(0.04, 0.34, 0.68);
            float3 hot  = float3(0.48, 0.88, 1.00);
            float3 col = mix(deep, mid, smoothstep(0.02, 0.42, t));
            col = mix(col, hot, smoothstep(0.55, 1.05, t));

            // Fast-moving ink runs warm, so a fresh plume reads hotter than the
            // slack it leaves behind.
            col = mix(col, float3(1.0, 0.68, 0.42), clamp(c.speed * 0.06, 0.0, 0.5) * t);
            // Treble picks out the skin rather than lifting the whole field.
            col += edge * (0.10 + d.treble * 0.55) * float3(0.55, 0.85, 1.0);

            // A knee, not an exponential.
            //
            // 1 - exp(-k*dens) never reaches zero, so once advection had smeared
            // a trace of ink across the whole grid — which it does, because
            // semi-Lagrangian advection is diffusive by construction — every
            // pixel in the frame carried a faint navy wash. An overlay that
            // tints the entire shot is worse than useless. Below the knee is
            // black, and stays black.
            float alpha = smoothstep(0.085, 0.72, dens);
            col *= alpha * (0.50 + d.presence * 0.95) * (1.0 + d.kick * 0.45);
            return float4(themeGrade(col, u) * u.dim, 1.0);
        }
        """
    }
}
