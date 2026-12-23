import Foundation
import Metal

/// "Murmuration" — a starling flock, simulated rather than drawn.
///
/// Fourteen hundred birds each following the three rules a flock actually runs
/// on — keep your distance, match your neighbours' heading, drift toward the
/// middle of them — and nothing else. The shapes that roll through it are not
/// authored: they are what those rules do when the weights move, and the audio
/// is what moves the weights. Mids tighten the cohesion until the flock balls
/// up; treble adds jitter, and the ball shears into filaments; a bass hit fires
/// a pressure front through the field and the whole thing splits and re-forms
/// the way a real flock does around a peregrine.
///
/// The reason this is a simulation rather than a noise field pretending to be
/// one is that the interesting part is emergent. A flock does not decide to
/// split — it splits because a hundred birds independently resolved the same
/// conflict between separation and cohesion, and that only happens if the birds
/// are actually there.
///
/// **The flock keeps out of the middle.** This is an overlay, and there is a
/// person there. Birds steer round an oval in the centre of the frame as they
/// would round a building, and the flock as a whole follows a slow path past it,
/// over the top from one side to the other. It is steering and not a mask, so
/// the flock parts and flows round instead of vanishing.
///
/// **Neighbour queries are the whole cost.** Naively every bird asks every other
/// bird, which is two million distance tests a frame and would not fit in the
/// budget. Instead the field is bucketed into a grid whose cell is exactly the
/// perception radius, so a bird only ever examines the nine cells around it —
/// about twenty birds rather than all of them. The bucketing itself is a
/// counting sort, which is a single pass and no allocation.
///
/// **The simulation runs on a fixed step.** Flocking is a feedback loop, and a
/// feedback loop integrated with whatever `dt` the display happened to hand over
/// does not merely run faster or slower — it converges differently, so the flock
/// would have one character at 60 Hz and another at 120.
final class MurmurationScene: VeloScene {

    let name = "Murmuration"

    private static let birds = 1400
    /// Points drawn per bird: the bird, then three fading trail samples.
    private static let trail = 6
    private static let points = birds * trail

    /// Half-width of the simulated field. Wider than 16:9 so the flock runs off
    /// both edges rather than visibly turning at an invisible wall — the wrap
    /// has to happen somewhere the audience cannot see it.
    private static let halfWidth: Float = 2.2

    /// Perception radius, and therefore the grid cell size. The two are the same
    /// number on purpose: a cell smaller than the radius means scanning more
    /// than nine cells, and a larger one means testing birds that were never
    /// candidates.
    private static let perception: Float = 0.125
    private static let separation: Float = 0.045

    private static let cols = Int(2 * halfWidth / perception) + 1
    private static let rows = Int(2 / perception) + 1
    private static let cells = cols * rows

    /// Sixty steps a second, not the display's rate.
    ///
    /// Velocity is renormalised every step, so the turn per second comes out the
    /// same either way — twice the steering across half as many steps — and the
    /// eye cannot tell them apart. Halving the step rate on its own did not move
    /// the measured cost, which is what sent the search for it to a profiler and
    /// found it in bounds checks instead; the fixed rate is kept because tying a
    /// feedback loop to the display's rate changes how it converges, not because
    /// it is where the time went.
    private static let step: Float = 1.0 / 60

    let draw = SceneDraw.points(MurmurationScene.points)

    private let px = ScratchField<Float>(birds)
    private let py = ScratchField<Float>(birds)
    private let vx = ScratchField<Float>(birds)
    private let vy = ScratchField<Float>(birds)
    /// Trail ring: `trail` most recent positions per bird, newest at `trailHead`.
    private let tx = ScratchField<Float>(points)
    private let ty = ScratchField<Float>(points)
    private var trailHead = 0

    /// Per-bird variation in preferred spacing and airspeed.
    ///
    /// Identical birds pack into a hexagonal lattice, because with one preferred
    /// spacing and one speed the lowest-energy arrangement is a crystal — and it
    /// looked like one: even rows, uniform gaps, nothing like a flock. Ten per
    /// cent of spread is enough to frustrate the packing and let density vary
    /// the way it does in a real murmuration.
    private let sepScale = ScratchField<Float>(birds, filled: 1)
    private let speedScale = ScratchField<Float>(birds, filled: 1)
    /// Neighbours seen last step, which drives colour.
    private let neighbours = ScratchField<Float>(birds)

    private let cellStart = ScratchField<Int32>(cells + 1)
    private let cellCount = ScratchField<Int32>(cells)
    private let order = ScratchField<Int32>(birds)

    private var gate = BandGate()
    private var kicks = KickFollower()
    private var kickCount = 0
    private var roam: Float = 2.6
    private var accumulator: Float = 0
    private var clock: Float = 0

    /// The pressure front a bass transient fires off, as a radius that expands
    /// and fades. Birds inside the shell are pushed out of it.
    private var frontRadius: Float = 0
    private var frontLife: Float = 0
    private var frontX: Float = 0
    private var frontY: Float = 0

    private var rng = Rng(seed: 0x5741_524D)
    private var pointBuffer: MTLBuffer?
    var historyBuffer: MTLBuffer? { pointBuffer }

    deinit {
        for f in [px, py, vx, vy, tx, ty, sepScale, speedScale, neighbours] {
            f.deallocate()
        }
        cellStart.deallocate()
        cellCount.deallocate()
        order.deallocate()
    }

    init() {
        for i in 0..<Self.birds {
            px[i] = (rng.next() * 2 - 1) * Self.halfWidth
            py[i] = rng.next() * 2 - 1
            let a = rng.next() * 2 * .pi
            vx[i] = cos(a) * 0.35
            vy[i] = sin(a) * 0.35
            sepScale[i] = 0.86 + rng.next() * 0.30
            speedScale[i] = 0.84 + rng.next() * 0.34
            for t in 0..<Self.trail {
                tx[i * Self.trail + t] = px[i]
                ty[i * Self.trail + t] = py[i]
            }
        }
    }

    func prepare(device: MTLDevice) {
        pointBuffer = device.makeBuffer(
            length: Self.points * 4 * MemoryLayout<Float>.stride,
            options: .storageModeShared)
    }

    func update(audio: AudioEngine, dt: Float) {
        let bands = audio.currentBands()
        gate.update(bands: bands, dt: dt)
        kicks.update(bands: bands, open: gate.level[0] > 0.05, dt: dt)
        clock += dt

        // Every eighth kick. On every one the flock never has time to re-form,
        // and it is the re-forming that is worth watching.
        if kicks.landed, BeatBus.showBeatsOnVisuals {
            kickCount += 1
            if kickCount % 8 == 0 { fireFront() }
        }

        // Fixed-step integration, with a ceiling on catch-up so a stall does not
        // turn into a burst of steps that flings the flock apart.
        accumulator = min(accumulator + dt, Self.step * 6)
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
        f[3] = BeatBus.showBeatsOnVisuals ? kicks.swell : 0.3
    }

    private func fireFront() {
        // From inside the flock, so that it opens like a hand.
        let i = Int(rng.next() * Float(Self.birds - 1))
        frontX = px[i]
        frontY = py[i]
        frontRadius = 0.05
        frontLife = 1
    }

    /// Bucket every bird into its cell with a counting sort.
    private func bucket() {
        for i in 0..<Self.cells { cellCount[i] = 0 }
        for i in 0..<Self.birds {
            cellCount[Int(cellIndex(px[i], py[i]))] += 1
        }
        var running: Int32 = 0
        for c in 0..<Self.cells {
            cellStart[c] = running
            running += cellCount[c]
            cellCount[c] = 0
        }
        cellStart[Self.cells] = running
        for i in 0..<Self.birds {
            let c = Int(cellIndex(px[i], py[i]))
            order[Int(cellStart[c] + cellCount[c])] = Int32(i)
            cellCount[c] += 1
        }
    }

    private func cellIndex(_ x: Float, _ y: Float) -> Int32 {
        let cx = min(max(Int((x + Self.halfWidth) / Self.perception), 0), Self.cols - 1)
        let cy = min(max(Int((y + 1) / Self.perception), 0), Self.rows - 1)
        return Int32(cy * Self.cols + cx)
    }

    private func simulate(dt: Float) {
        bucket()

        // Audio drives the weights, not the positions. Cohesion is what makes
        // the flock a body rather than a cloud, so mids tightening it is what
        // reads as the music pulling the shape together.
        let mids = gate.level[2]
        let treble = gate.level[3]
        let presence = gate.presence
        let cohesionW: Float = 1.3 + mids * 3.8
        let alignW: Float = 4.5 + mids * 3.5
        let separateW: Float = 6.0
        let jitter: Float = 0.012 + treble * 0.18
        let speed: Float = 0.28 + presence * 0.42

        if frontLife > 0 {
            frontLife -= dt * 1.6
            frontRadius += dt * 1.9
        }

        // Where the whole flock is, not just each bird's neighbours.
        //
        // Local cohesion can only pull a bird toward the birds it can already
        // see, which at uniform density is a no-op — every bird is already at
        // its neighbourhood's centre, so the field stays evenly spread and
        // reads as texture rather than as a flock. A weak pull toward the
        // global centroid is what gives it a body and leaves empty sky around
        // it, and tying its strength to the mids is what makes the flock draw
        // itself in as the track fills out.
        var mx: Float = 0, my: Float = 0
        for i in 0..<Self.birds { mx += px[i]; my += py[i] }
        mx /= Float(Self.birds)
        my /= Float(Self.birds)
        let flockW: Float = 0.30 + mids * 0.75
        // Where the flock is headed: back and forth over the person's head,
        // dipping low at either side.
        roam += dt * (0.11 + presence * 0.07)
        let goalX = 1.22 * cos(roam)
        let goalY = 0.62 * abs(sin(roam)) - 0.12 + 0.16 * sin(roam * 2.7)
        let goalW: Float = 0.55

        let r2 = Self.perception * Self.perception

        for i in 0..<Self.birds {
            let x = px[i], y = py[i]
            var sx: Float = 0, sy: Float = 0        // separation
            var ax: Float = 0, ay: Float = 0        // alignment
            var cx: Float = 0, cy: Float = 0        // cohesion
            var n: Float = 0
            var sn: Float = 0
            let sepRadius = Self.separation * sepScale[i]
            let s2 = sepRadius * sepRadius

            let gx = min(max(Int((x + Self.halfWidth) / Self.perception), 0), Self.cols - 1)
            let gy = min(max(Int((y + 1) / Self.perception), 0), Self.rows - 1)

            var oy = -1
            while oy <= 1 {
                let ny = gy + oy
                oy += 1
                guard ny >= 0, ny < Self.rows else { continue }
                var ox = -1
                while ox <= 1 {
                    let nx = gx + ox
                    ox += 1
                    guard nx >= 0, nx < Self.cols else { continue }
                    let c = ny * Self.cols + nx
                    var k = Int(cellStart[c])
                    let end = Int(cellStart[c + 1])
                    while k < end {
                        let j = Int(order[k])
                        k += 1
                        if j == i { continue }
                        let dx = px[j] - x
                        let dy = py[j] - y
                        let d2 = dx * dx + dy * dy
                        if d2 >= r2 || d2 <= 1e-9 { continue }
                        n += 1
                        ax += vx[j]; ay += vy[j]
                        cx += px[j]; cy += py[j]
                        if d2 < s2 {
                            // Linear falloff to zero at the separation radius,
                            // not inverse-square. Inverse-square is the textbook
                            // form and it is unbounded: two birds that happen to
                            // pass within a hundredth of a unit generate a force
                            // a thousand times every other term, the pair fires
                            // apart, and the flock never organises because it is
                            // permanently being blown up from the inside.
                            let d = sqrt(d2)
                            let falloff = (sepRadius - d) / sepRadius
                            sx -= dx / d * falloff
                            sy -= dy / d * falloff
                            sn += 1
                        }
                    }
                }
            }

            var fx: Float = 0, fy: Float = 0
            if n > 0 {
                let inv = 1 / n
                fx += (ax * inv - vx[i]) * alignW
                fy += (ay * inv - vy[i]) * alignW
                fx += (cx * inv - x) * cohesionW
                fy += (cy * inv - y) * cohesionW
            }
            if sn > 0 {
                fx += sx / sn * separateW
                fy += sy / sn * separateW
            }

            fx += (mx - x) * flockW
            fy += (my - y) * flockW
            fx += (goalX - mx) * goalW
            fy += (goalY - my) * goalW

            // Round the middle. The turn begins well outside the oval, and part
            // of it is sideways, so birds go past and do not bounce.
            let ex = x / 0.62, ey = (y + 0.12) / 0.74
            let e = sqrt(ex * ex + ey * ey) + 1e-4
            if e < 1.45 {
                let push = min(1.45 - e, 1) * 7.5
                fx += ex / e * push
                fy += ey / e * push
            }
            // And back from the edges, so the flock turns in the frame rather
            // than leaving at the top and coming in at the bottom.
            if y > 0.78 { fy -= (y - 0.78) * 16 }
            if y < -0.80 { fy -= (y + 0.80) * 16 }
            if abs(x) > 1.62 { fx -= (abs(x) - 1.62) * (x > 0 ? 12 : -12) }

            if frontLife > 0 {
                let dx = x - frontX, dy = y - frontY
                let d = sqrt(dx * dx + dy * dy) + 1e-5
                // A shell, not a point source: the push is strongest at the
                // front's radius and falls off either side, so the flock parts
                // around a travelling ring instead of everything fleeing centre.
                let band = exp(-powf((d - frontRadius) * 6, 2)) * frontLife * 9
                fx += dx / d * band
                fy += dy / d * band
            }

            fx += (rng.next() * 2 - 1) * jitter * 8
            fy += (rng.next() * 2 - 1) * jitter * 8

            var nvx = vx[i] + fx * dt
            var nvy = vy[i] + fy * dt
            // Constant airspeed: birds steer, they do not throttle. Normalising
            // rather than clamping is what keeps the flock coherent — a clamp
            // lets the slow ones fall out of the group and the shape frays.
            let sp = sqrt(nvx * nvx + nvy * nvy) + 1e-6
            let own = speed * speedScale[i]
            nvx = nvx / sp * own
            nvy = nvy / sp * own
            vx[i] = nvx
            vy[i] = nvy
            neighbours[i] = n

            var nx2 = x + nvx * dt
            var ny2 = y + nvy * dt
            var wrapped = false
            if nx2 > Self.halfWidth { nx2 -= 2 * Self.halfWidth; wrapped = true }
            if nx2 < -Self.halfWidth { nx2 += 2 * Self.halfWidth; wrapped = true }
            if ny2 > 1 { ny2 -= 2; wrapped = true }
            if ny2 < -1 { ny2 += 2; wrapped = true }
            px[i] = nx2
            py[i] = ny2

            if wrapped {
                // Collapse the trail onto the new position, or it draws a streak
                // straight across the canvas from the edge the bird left.
                for t in 0..<Self.trail {
                    tx[i * Self.trail + t] = nx2
                    ty[i * Self.trail + t] = ny2
                }
            }
        }

        trailHead = (trailHead + 1) % Self.trail
        for i in 0..<Self.birds {
            tx[i * Self.trail + trailHead] = px[i]
            ty[i * Self.trail + trailHead] = py[i]
        }
    }

    /// Pack into the buffer the vertex shader reads: x, y, brightness, hue.
    private func publish() {
        guard let pointBuffer else { return }
        let p = pointBuffer.contents().bindMemory(
            to: Float.self, capacity: Self.points * 4)
        let presence = gate.presence
        let bright = presence
        for i in 0..<Self.birds {
            // Colour by how crowded a bird is, with a little heading mixed in.
            //
            // Heading alone was the first attempt and it is self-defeating: the
            // whole point of alignment is that neighbours end up pointing the
            // same way, so a settled flock came out one flat colour. Density is
            // the opposite — it is highest exactly where the flock is doing
            // something — so the warm cores mark the dense knots and stragglers
            // stay cold.
            let heading = atan2(vy[i], vx[i])
            let crowd = min(neighbours[i] / 14, 1)
            let hue = crowd * 0.82 + (0.5 + 0.5 * sin(heading)) * 0.18
            for t in 0..<Self.trail {
                // Distance BACK from the newest sample. Written the other way
                // round, the ring is walked forwards, and the bright end of the
                // streak leads the bird instead of trailing it.
                let age = Float((trailHead - t + Self.trail) % Self.trail) / Float(Self.trail)
                let idx = i * Self.trail + t
                let o = idx * 4
                p[o] = tx[idx]
                p[o + 1] = ty[idx]
                p[o + 2] = bright * (1 - age) * (1 - age)
                p[o + 3] = hue
            }
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)

        \(OverlayShaders.common)

        constant float HALF_W = \(Self.halfWidth);

        struct Data { float presence; float treble; float clock; float swell; };

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float  bright;
            float  hue;
        };

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant Data &d [[buffer(1)]],
                                device const float4 *pts [[buffer(2)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float dpi = max(u.resolution.y / 1080.0, 1.0);
            float4 p = pts[vid];

            VSOut out;
            if (p.z <= 0.002) {
                out.position = float4(1e6, 1e6, 0.0, 1.0);
                out.size = 0.0;
                out.bright = 0.0;
                out.hue = 0.0;
                return out;
            }
            // World is y in [-1,1] and x in [-HALF_W, HALF_W]; dividing x by the
            // aspect is what keeps a turn circular rather than elliptical.
            out.position = float4(p.x / aspect, p.y, 0.0, 1.0);
            out.size = mix(1.4, 3.3, p.z) * dpi;
            // A bird that does cut the corner goes dim while it does.
            out.bright = p.z * mix(0.12, 1.0, clearOfMiddle(p.xy * 0.5, 0.17, 0.34));
            out.hue = p.w;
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
            float glow = exp(-r2 * 3.0);

            // Deliberately narrow: a flock read as a full rainbow looks like
            // confetti. Heading maps across a cold blue to a warm amber, which
            // is close enough to a real murmuration catching low sun.
            float3 cold = float3(0.16, 0.42, 0.95);
            float3 warm = float3(1.00, 0.62, 0.26);
            float3 col = mix(cold, warm, clamp(vs.hue, 0.0, 1.0));
            // Treble lifts the whole field toward white, which is what makes
            // hats and air read as shimmer across the flock rather than as a
            // brightness pump.
            col = mix(col, float3(1.0), d.treble * 0.18);

            float e = vs.bright * glow;
            col *= e * (0.95 + d.swell * 0.55);
            return finishOverlay(col, vs.position.xy, 0.80, u);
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
