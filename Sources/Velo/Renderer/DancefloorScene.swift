import Foundation
import Metal

/// "Dancefloor" — a crowd of stick figures, in a real 3D world.
///
/// Everything here is a line drawn in three dimensions and projected through an
/// actual camera: a floor grid running to a horizon, fourteen skeletons dancing
/// on it, and their reflections in the floor. Nothing is faked with a 2D trick.
/// The camera orbits, so the crowd genuinely turns — figures at the back are
/// small and dim, the ones nearest the lens are large and bright, and a hand
/// thrown toward the camera foreshortens because it is closer, not because a
/// shader was told to make it look that way.
///
/// **The figures are rigged, not animated.** Each has a seventeen-joint skeleton
/// with real bone lengths, and its pose is solved every frame rather than played
/// back. The pelvis bounces and shifts weight on the beat; the feet stay where
/// they were put; and the knees are found by inverse kinematics from wherever
/// the pelvis has got to. That last part is what sells it — drive a skeleton
/// forwards from the hip and the feet slide along the floor like furniture,
/// which is the single thing that makes procedural dancing look wrong. Solving
/// backwards from planted feet means the knees bend because the body dropped.
///
/// Arms are solved the same way, from hand targets rather than joint angles, so
/// choreography is written as "hands overhead, wide" instead of as a list of
/// rotations. Four styles differ in where those targets go and how they move,
/// and every dancer carries a phase offset, so the crowd reads as a crowd of
/// people hearing the same track rather than as one dancer copy-pasted.
///
/// **Depth without a depth buffer.** The scene is additive and unsorted, which
/// for a wireframe world is the right answer rather than a compromise: lines
/// glowing through each other is how a vector display behaves, and it is the
/// look this is after. Distance is carried by size falloff and fog instead.
final class DancefloorScene: VeloScene {

    let name = "Dancefloor"

    // MARK: - Rig

    private static let joints = 17
    private enum J {
        static let pelvis = 0, spine = 1, chest = 2, neck = 3, head = 4
        static let shoulderL = 5, elbowL = 6, handL = 7
        static let shoulderR = 8, elbowR = 9, handR = 10
        static let hipL = 11, kneeL = 12, footL = 13
        static let hipR = 14, kneeR = 15, footR = 16
    }

    /// Bone list, as joint pairs. Sixteen segments make a stick figure that
    /// still reads as a body at the back of the room.
    private static let bones: [(Int, Int)] = [
        (J.pelvis, J.spine), (J.spine, J.chest), (J.chest, J.neck), (J.neck, J.head),
        (J.chest, J.shoulderL), (J.shoulderL, J.elbowL), (J.elbowL, J.handL),
        (J.chest, J.shoulderR), (J.shoulderR, J.elbowR), (J.elbowR, J.handR),
        (J.pelvis, J.hipL), (J.hipL, J.kneeL), (J.kneeL, J.footL),
        (J.pelvis, J.hipR), (J.hipR, J.kneeR), (J.kneeR, J.footR),
    ]

    private static let thigh: Float = 0.42
    private static let shin: Float = 0.42
    private static let upperArm: Float = 0.26
    private static let foreArm: Float = 0.24

    // MARK: - Scene budget

    private static let dancers = 19
    /// Sprites along each bone. A thigh is about sixty pixels at the front of
    /// the room, so sixteen keeps the spacing near the sprite width and the
    /// limb reads as a line rather than a dotted one.
    private static let boneSamples = 16
    private static let headRing = 12
    private static let bodyPoints = dancers * (bones.count * boneSamples + headRing)

    /// Floor: a field of dots rather than continuous lines.
    ///
    /// A drawn grid line has to be sampled densely enough to close up at the
    /// near edge of the room, and at this focal length that is several hundred
    /// sprites per line — tens of thousands of points to draw a floor nobody is
    /// looking at. A dot lattice gives the same ground plane and the same depth
    /// cue for a fraction of it, and it reads as plotted rather than rendered,
    /// which suits the figures standing on it.
    private static let gridSide = 64
    private static let floorPoints = gridSide * gridSide

    /// Floor, then the crowd, then the crowd again mirrored under the floor.
    /// The vertex shader tells them apart by index alone.
    private static let totalPoints = floorPoints + bodyPoints * 2

    let draw = SceneDraw.points(DancefloorScene.totalPoints)

    // MARK: - State

    private var jx = ScratchField<Float>(dancers * joints)
    private var jy = ScratchField<Float>(dancers * joints)
    private var jz = ScratchField<Float>(dancers * joints)

    private var originX = [Float](repeating: 0, count: dancers)
    private var originZ = [Float](repeating: 0, count: dancers)
    private var facing = [Float](repeating: 0, count: dancers)
    private var style = [Int](repeating: 0, count: dancers)
    private var offset = [Float](repeating: 0, count: dancers)
    private var stature = [Float](repeating: 1, count: dancers)
    private var hueOf = [Float](repeating: 0, count: dancers)

    private var gate = BandGate()
    private var clock: Float = 0

    /// Free-running beat phase, snapped by the detector.
    ///
    /// Snapped rather than driven, so the crowd keeps dancing through a passage
    /// the detector does not fire on — a floor that freezes between kicks looks
    /// broken, and half a bar of silence is normal in a mix.
    private var beatPhase: Float = 0
    private var beatPeriod: Float = 0.5
    private var barBeat = 0
    private var lastBeat = 0
    private var lastBeatAt: Float = 0
    private var pulse: Float = 0

    private var camAngle: Float = 0.7
    private var camPos = (x: Float(0), y: Float(0), z: Float(0))
    private var camRight = (x: Float(1), y: Float(0), z: Float(0))
    private var camUp = (x: Float(0), y: Float(1), z: Float(0))
    private var camFwd = (x: Float(0), y: Float(0), z: Float(1))

    private var rng = Rng(seed: 0xDA_9CE_F10)
    private var pointBuffer: MTLBuffer?
    var historyBuffer: MTLBuffer? { pointBuffer }

    deinit {
        jx.deallocate(); jy.deallocate(); jz.deallocate()
    }

    init() {
        // Loose rings rather than a lattice: a grid of dancers reads as a
        // chessboard the moment the camera lines up with one of its axes.
        for d in 0..<Self.dancers {
            let ring = d < 5 ? 0 : (d < 12 ? 1 : 2)
            let inRing: Float = ring == 0 ? 5 : (ring == 1 ? 7 : 7)
            let indexInRing = Float(ring == 0 ? d : (ring == 1 ? d - 5 : d - 12))
            let radius: Float = [1.5, 3.2, 5.0][ring]
            let a = indexInRing / inRing * 2 * .pi + Float(ring) * 0.7
            originX[d] = cos(a) * radius + (rng.next() - 0.5) * 0.5
            originZ[d] = sin(a) * radius + (rng.next() - 0.5) * 0.5
            // Everyone faces roughly inward, the way a floor actually forms.
            facing[d] = atan2(-originZ[d], -originX[d]) + (rng.next() - 0.5) * 0.9
            style[d] = Int(rng.next() * 4) % 4
            offset[d] = rng.next()
            stature[d] = 1.02 + rng.next() * 0.22
            hueOf[d] = rng.next()
        }
    }

    func prepare(device: MTLDevice) {
        let buffer = device.makeBuffer(
            length: Self.totalPoints * 4 * MemoryLayout<Float>.stride,
            options: .storageModeShared)
        pointBuffer = buffer
        if let buffer { writeFloor(buffer) }
    }

    // MARK: - Frame

    func update(audio: AudioEngine, dt: Float) {
        gate.update(bands: audio.currentBands(), dt: dt)
        clock += dt
        advanceBeat(dt: dt)
        moveCamera(dt: dt)
        for d in 0..<Self.dancers { pose(dancer: d) }
        publish()
    }

    func writeData(into pointer: UnsafeMutableRawPointer) {
        let f = pointer.bindMemory(to: Float.self, capacity: 24)
        // Camera basis, as vectors rather than a matrix: the shader needs three
        // dot products, and building a 4x4 to do the same work would only add
        // somewhere for a transpose bug to hide.
        f[0] = camPos.x;   f[1] = camPos.y;   f[2] = camPos.z;   f[3] = 0
        f[4] = camRight.x; f[5] = camRight.y; f[6] = camRight.z; f[7] = 0
        f[8] = camUp.x;    f[9] = camUp.y;    f[10] = camUp.z;   f[11] = 0
        f[12] = camFwd.x;  f[13] = camFwd.y;  f[14] = camFwd.z;  f[15] = 0
        f[16] = gate.presence
        f[17] = gate.level[3]
        f[18] = gate.level[0]
        f[19] = pulse
        f[20] = clock
        f[21] = Float(Self.floorPoints)
        f[22] = Float(Self.floorPoints + Self.bodyPoints)
        f[23] = beatPhase
    }

    private func advanceBeat(dt: Float) {
        let bus = BeatBus.current
        if BeatBus.showBeatsOnVisuals, bus.beatCount != lastBeat {
            let since = clock - lastBeatAt
            // Only believe intervals that could plausibly be a beat: 40 to 200
            // bpm. A double-trigger would otherwise halve the tempo estimate and
            // the whole floor would start dancing at twice the speed.
            if since > 0.3, since < 1.5 {
                beatPeriod += (since - beatPeriod) * 0.25
            }
            lastBeatAt = clock
            lastBeat = bus.beatCount
            beatPhase = 0
            barBeat = (barBeat + 1) % 4
            pulse = 1
        }
        pulse = max(0, pulse - dt * 3.2)
        beatPhase += dt / max(beatPeriod, 0.15)
        if beatPhase >= 1 {
            beatPhase -= 1
            barBeat = (barBeat + 1) % 4
        }
    }

    private func moveCamera(dt: Float) {
        camAngle += dt * (0.055 + gate.presence * 0.075)
        let radius = 10.4 - gate.presence * 1.7
        let height = 2.55 + sin(clock * 0.11) * 0.55 + gate.level[0] * 0.25
        camPos = (cos(camAngle) * radius, height, sin(camAngle) * radius)

        // Look at the middle of the floor, a little above the ground so the
        // horizon sits high and the crowd is seen slightly from above.
        let target = (x: Float(0), y: Float(0.70), z: Float(0))
        var fx = target.x - camPos.x, fy = target.y - camPos.y, fz = target.z - camPos.z
        let fl = sqrt(fx * fx + fy * fy + fz * fz) + 1e-6
        fx /= fl; fy /= fl; fz /= fl
        camFwd = (fx, fy, fz)
        // Right = forward x worldUp with worldUp = (0,1,0), which reduces to
        // (-fz, 0, fx). Getting the sign wrong here negates right, that negates
        // up along with it, and the world arrives upside down and mirrored.
        var rx = -fz
        var ry: Float = 0
        var rz = fx
        let rl = sqrt(rx * rx + ry * ry + rz * rz) + 1e-6
        rx /= rl; ry /= rl; rz /= rl
        camRight = (rx, ry, rz)
        // Up = right x forward. Orthogonal by construction, so no drift.
        camUp = (ry * fz - rz * fy, rz * fx - rx * fz, rx * fy - ry * fx)
    }

    // MARK: - Pose

    private func set(_ d: Int, _ j: Int, _ x: Float, _ y: Float, _ z: Float) {
        let i = d * Self.joints + j
        jx[i] = x; jy[i] = y; jz[i] = z
    }

    private func get(_ d: Int, _ j: Int) -> (Float, Float, Float) {
        let i = d * Self.joints + j
        return (jx[i], jy[i], jz[i])
    }

    /// Solve the whole figure for this frame.
    private func pose(dancer d: Int) {
        let s = stature[d]
        let phase = beatPhase + offset[d]
        let wrapped = phase - floor(phase)
        let energy = 0.25 + gate.presence * 0.75
        let low = gate.level[0]
        let mid = gate.level[2]
        let high = gate.level[3]

        let sinF = sin(facing[d]), cosF = cos(facing[d])
        // Body axes on the floor: "forward" is where the dancer looks, "side" is
        // their left. Everything below is written in those terms and rotated
        // out, so a style does not have to know which way the dancer is turned.
        let fwd = (x: cosF, z: sinF)
        let side = (x: -sinF, z: cosF)

        // Weight shift is a two-beat cycle: bar-length sway is what separates
        // dancing from bouncing.
        let sway = sin((wrapped + Float(barBeat % 2)) * .pi) * 0.5
        // A dip on each beat, sharper than a sine so it lands rather than floats.
        let drop = powf(max(0, sin(wrapped * .pi)), 0.6)
        let bounce = (0.055 + low * 0.075) * energy

        let hipY = (0.86 - drop * bounce * 2.2) * s
        let hipX = originX[d] + side.x * sway * 0.10 * energy
        let hipZ = originZ[d] + side.z * sway * 0.10 * energy
        set(d, J.pelvis, hipX, hipY, hipZ)

        poseLegs(d, s: s, sway: sway, energy: energy, wrapped: wrapped,
                 fwd: fwd, side: side)
        let chest = poseTorso(d, s: s, sway: sway, drop: drop, high: high,
                              fwd: fwd, side: side)
        poseArms(d, s: s, chest: chest, wrapped: wrapped, energy: energy,
                 mid: mid, high: high, fwd: fwd, side: side)
    }

    private func poseLegs(_ d: Int, s: Float, sway: Float, energy: Float,
                          wrapped: Float,
                          fwd: (x: Float, z: Float), side: (x: Float, z: Float)) {
        let (hx, hy, hz) = get(d, J.pelvis)
        let stance = 0.17 * s

        for isLeft in [true, false] {
            let sign: Float = isLeft ? 1 : -1
            let hipJ = isLeft ? J.hipL : J.hipR
            let kneeJ = isLeft ? J.kneeL : J.kneeR
            let footJ = isLeft ? J.footL : J.footR

            let hipPx = hx + side.x * stance * sign
            let hipPz = hz + side.z * stance * sign
            set(d, hipJ, hipPx, hy - 0.05 * s, hipPz)

            // Feet stay where they were put. The one carrying less weight lifts
            // a little on the off-beat, which is what a person actually does.
            let unweighted = (sway * sign) < 0
            let lift = unweighted
                ? max(0, sin(wrapped * .pi * 2)) * 0.055 * energy * s
                : 0
            let footX = originX[d] + side.x * stance * sign * 1.05
            let footZ = originZ[d] + side.z * stance * sign * 1.05
            set(d, footJ, footX, lift, footZ)

            // Knees point forward and slightly outward, which is the pole the
            // solver needs to pick one of the two valid bends.
            let poleX = fwd.x * 0.85 + side.x * sign * 0.35
            let poleZ = fwd.z * 0.85 + side.z * sign * 0.35
            let knee = solveIK(
                rootX: hipPx, rootY: hy - 0.05 * s, rootZ: hipPz,
                tipX: footX, tipY: lift, tipZ: footZ,
                upper: Self.thigh * s, lower: Self.shin * s,
                poleX: poleX, poleY: 0.12, poleZ: poleZ)
            set(d, kneeJ, knee.0, knee.1, knee.2)
        }
    }

    private func poseTorso(_ d: Int, s: Float, sway: Float, drop: Float,
                           high: Float,
                           fwd: (x: Float, z: Float),
                           side: (x: Float, z: Float)) -> (Float, Float, Float) {
        let (hx, hy, hz) = get(d, J.pelvis)
        // The torso leans against the weight shift and nods into the beat.
        let leanSide = -sway * 0.09
        let leanFwd = 0.05 + drop * 0.07
        let spineLen = 0.16 * s, chestLen = 0.20 * s
        let neckLen = 0.12 * s, headLen = 0.14 * s

        let sx = hx + (side.x * leanSide + fwd.x * leanFwd) * 0.5
        let sz = hz + (side.z * leanSide + fwd.z * leanFwd) * 0.5
        set(d, J.spine, sx, hy + spineLen, sz)

        let cx = sx + side.x * leanSide + fwd.x * leanFwd
        let cz = sz + side.z * leanSide + fwd.z * leanFwd
        let cy = hy + spineLen + chestLen
        set(d, J.chest, cx, cy, cz)

        let nx = cx + side.x * leanSide * 0.4
        let nz = cz + side.z * leanSide * 0.4
        set(d, J.neck, nx, cy + neckLen, nz)

        // The head bobs on the beat and turns with the sway, and the top end of
        // a stick figure is where the eye looks first.
        let bob = drop * 0.035 * s
        let hxx = nx + (side.x * sway * 0.05 + fwd.x * (0.03 + high * 0.05))
        let hzz = nz + (side.z * sway * 0.05 + fwd.z * (0.03 + high * 0.05))
        set(d, J.head, hxx, cy + neckLen + headLen - bob, hzz)
        return (cx, cy, cz)
    }

    /// Arms are choreographed as hand positions, not joint angles.
    ///
    /// "Both hands overhead, swaying" is a sentence about where the hands are;
    /// expressed as shoulder and elbow rotations it is four coupled curves that
    /// have to be kept in agreement, and any drift between them reads as a
    /// broken puppet. Solving the elbow from the hand keeps the intent in one
    /// place.
    private func poseArms(_ d: Int, s: Float, chest: (Float, Float, Float),
                          wrapped: Float, energy: Float, mid: Float, high: Float,
                          fwd: (x: Float, z: Float), side: (x: Float, z: Float)) {
        let (cx, cy, cz) = chest
        let shoulderSpan = 0.19 * s
        let beat = wrapped * 2 * .pi

        for isLeft in [true, false] {
            let sign: Float = isLeft ? 1 : -1
            let shoulderJ = isLeft ? J.shoulderL : J.shoulderR
            let elbowJ = isLeft ? J.elbowL : J.elbowR
            let handJ = isLeft ? J.handL : J.handR

            let sx = cx + side.x * shoulderSpan * sign
            let sz = cz + side.z * shoulderSpan * sign
            let sy = cy
            set(d, shoulderJ, sx, sy, sz)

            let target = handTarget(
                style: style[d], sign: sign, beat: beat, energy: energy,
                mid: mid, high: high, s: s,
                sx: sx, sy: sy, sz: sz, fwd: fwd, side: side)

            // Elbows hang down and out; that pole is what keeps them from
            // inverting through the torso.
            let poleX = side.x * sign * 0.7 - fwd.x * 0.4
            let poleZ = side.z * sign * 0.7 - fwd.z * 0.4
            let elbow = solveIK(
                rootX: sx, rootY: sy, rootZ: sz,
                tipX: target.0, tipY: target.1, tipZ: target.2,
                upper: Self.upperArm * s, lower: Self.foreArm * s,
                poleX: poleX, poleY: -0.9, poleZ: poleZ)
            set(d, elbowJ, elbow.0, elbow.1, elbow.2)
            set(d, handJ, target.0, target.1, target.2)
        }
    }

    /// Where this dancer's hand wants to be, by style.
    private func handTarget(style: Int, sign: Float, beat: Float, energy: Float,
                            mid: Float, high: Float, s: Float,
                            sx: Float, sy: Float, sz: Float,
                            fwd: (x: Float, z: Float),
                            side: (x: Float, z: Float)) -> (Float, Float, Float) {
        let reach = (Self.upperArm + Self.foreArm) * s * 0.94
        let wobble = sin(beat + (sign > 0 ? 0 : .pi))
        var up: Float, out: Float, ahead: Float

        switch style {
        case 0:
            // Hands in the air, waving on the beat.
            up = 0.80 + wobble * 0.18 * energy
            out = 0.30 + wobble * 0.22
            ahead = 0.05
        case 1:
            // Wide and low, rolling with the sway.
            up = -0.10 + wobble * 0.30 * energy
            out = 0.86
            ahead = wobble * 0.18
        case 2:
            // Pumping: elbows in, fists driving down on the beat.
            up = 0.30 - abs(wobble) * 0.72 * energy
            out = 0.32
            ahead = 0.42 + high * 0.2
        default:
            // Loose groove, hands around the hips.
            up = -0.45 + wobble * 0.16
            out = 0.48 + mid * 0.20
            ahead = 0.20 + wobble * 0.12
        }

        let ux = side.x * out * sign + fwd.x * ahead
        let uz = side.z * out * sign + fwd.z * ahead
        let len = sqrt(ux * ux + up * up + uz * uz) + 1e-5
        let k = reach / len
        return (sx + ux * k, sy + up * k, sz + uz * k)
    }

    /// Two-bone inverse kinematics.
    ///
    /// Given where a limb starts and where its end has to be, there are exactly
    /// two elbow positions that satisfy both bone lengths — mirror images across
    /// the root-to-tip line. The pole vector chooses between them, which is why
    /// knees end up in front and elbows behind rather than the limb folding
    /// through the body at random.
    private func solveIK(rootX: Float, rootY: Float, rootZ: Float,
                         tipX: Float, tipY: Float, tipZ: Float,
                         upper: Float, lower: Float,
                         poleX: Float, poleY: Float, poleZ: Float)
        -> (Float, Float, Float)
    {
        var dx = tipX - rootX, dy = tipY - rootY, dz = tipZ - rootZ
        var dist = sqrt(dx * dx + dy * dy + dz * dz)
        // Never let the target sit at or past full extension: at exactly the
        // reach the two solutions coincide and the joint's position becomes
        // undefined, which shows up as a limb snapping straight and flickering.
        let reach = (upper + lower) * 0.995
        if dist > reach {
            let k = reach / max(dist, 1e-5)
            dx *= k; dy *= k; dz *= k
            dist = reach
        }
        dist = max(dist, 1e-4)
        let ux = dx / dist, uy = dy / dist, uz = dz / dist

        let along = (upper * upper - lower * lower + dist * dist) / (2 * dist)
        let outward = sqrt(max(upper * upper - along * along, 0))

        // Project the pole perpendicular to the limb axis.
        var px = poleX, py = poleY, pz = poleZ
        let dotAxis = px * ux + py * uy + pz * uz
        px -= ux * dotAxis; py -= uy * dotAxis; pz -= uz * dotAxis
        var pl = sqrt(px * px + py * py + pz * pz)
        if pl < 1e-4 {
            // Degenerate: the pole was parallel to the limb. Any perpendicular
            // will do, and world up is the least surprising one.
            px = -uy * 1; py = ux * 1; pz = 0
            pl = sqrt(px * px + py * py + pz * pz) + 1e-5
        }
        px /= pl; py /= pl; pz /= pl

        return (rootX + ux * along + px * outward,
                rootY + uy * along + py * outward,
                rootZ + uz * along + pz * outward)
    }

    // MARK: - Publish

    /// The floor never moves, so it is written once and left alone.
    private func writeFloor(_ buffer: MTLBuffer) {
        let p = buffer.contents().bindMemory(to: Float.self, capacity: Self.totalPoints * 4)
        let extent: Float = 14
        var index = 0
        for row in 0..<Self.gridSide {
            for col in 0..<Self.gridSide {
                let x = (Float(col) / Float(Self.gridSide - 1) * 2 - 1) * extent
                let z = (Float(row) / Float(Self.gridSide - 1) * 2 - 1) * extent
                let o = index * 4
                p[o] = x
                p[o + 1] = 0
                p[o + 2] = z
                // Fade toward the edges so the floor dissolves into the dark
                // rather than ending at a visible square border.
                let r = sqrt(x * x + z * z) / extent
                p[o + 3] = max(0, 1 - r * r)
                index += 1
            }
        }
    }

    private func publish() {
        guard let pointBuffer else { return }
        let p = pointBuffer.contents().bindMemory(
            to: Float.self, capacity: Self.totalPoints * 4)
        var index = Self.floorPoints

        for d in 0..<Self.dancers {
            for (a, b) in Self.bones {
                let (ax, ay, az) = get(d, a)
                let (bx, by, bz) = get(d, b)
                for k in 0..<Self.boneSamples {
                    let f = Float(k) / Float(Self.boneSamples - 1)
                    let o = index * 4
                    p[o] = ax + (bx - ax) * f
                    p[o + 1] = ay + (by - ay) * f
                    p[o + 2] = az + (bz - az) * f
                    p[o + 3] = hueOf[d]
                    index += 1
                }
            }
            writeHead(p, dancer: d, at: &index)
        }

        // Reflections: the same points, flipped through the floor. Written on
        // the CPU rather than derived in the shader so the mirrored figure can
        // be squashed slightly, which is what stops it reading as a second crowd
        // standing upside down in a basement.
        let bodyStart = Self.floorPoints
        for i in 0..<Self.bodyPoints {
            let src = (bodyStart + i) * 4
            let dst = (bodyStart + Self.bodyPoints + i) * 4
            p[dst] = p[src]
            p[dst + 1] = -p[src + 1] * 0.82
            p[dst + 2] = p[src + 2]
            p[dst + 3] = p[src + 3]
        }
    }

    /// A ring for the head, turned to face the camera.
    ///
    /// Built from the camera's own right and up vectors, so it is a circle from
    /// wherever it is seen. A ring fixed in world space would flatten to a line
    /// every time the orbit passed its edge, and a stick figure whose head
    /// vanishes twice a revolution looks like a bug because it is one.
    private func writeHead(_ p: UnsafeMutablePointer<Float>, dancer d: Int,
                           at index: inout Int) {
        let (hx, hy, hz) = get(d, J.head)
        let radius = 0.085 * stature[d]
        for k in 0..<Self.headRing {
            let a = Float(k) / Float(Self.headRing) * 2 * .pi
            let ca = cos(a) * radius, sa = sin(a) * radius
            let o = index * 4
            p[o] = hx + camRight.x * ca + camUp.x * sa
            p[o + 1] = hy + camRight.y * ca + camUp.y * sa
            p[o + 2] = hz + camRight.z * ca + camUp.z * sa
            p[o + 3] = hueOf[d]
            index += 1
        }
    }

    var shaderSource: String {
        """
        \(Self.shaderPreamble)

        struct Data {
            float4 camPos;
            float4 camRight;
            float4 camUp;
            float4 camFwd;
            float  presence;
            float  treble;
            float  bass;
            float  pulse;
            float  clock;
            float  floorEnd;
            float  bodyEnd;
            float  beatPhase;
        };

        struct VSOut {
            float4 position [[position]];
            float  size     [[point_size]];
            float  shade;
            float  hue;
            float  kind;   // 0 floor, 1 dancer, 2 reflection
        };

        vertex VSOut veloVertex(uint vid [[vertex_id]],
                                constant Uniforms &u [[buffer(0)]],
                                constant Data &d [[buffer(1)]],
                                device const float4 *pts [[buffer(2)]])
        {
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float4 p = pts[vid];

            float kind = 0.0;
            if (float(vid) >= d.bodyEnd)      kind = 2.0;
            else if (float(vid) >= d.floorEnd) kind = 1.0;

            VSOut out;

            // World into camera space by three dot products against the camera's
            // own axes. Same result as a view matrix, fewer places to be wrong.
            float3 rel = p.xyz - d.camPos.xyz;
            float3 cam = float3(dot(rel, d.camRight.xyz),
                                dot(rel, d.camUp.xyz),
                                dot(rel, d.camFwd.xyz));

            // Behind the lens, or close enough to it that the divide explodes.
            if (cam.z < 0.20) {
                out.position = float4(1e6, 1e6, 0.0, 1.0);
                out.size = 0.0;
                out.shade = 0.0;
                out.hue = 0.0;
                out.kind = kind;
                return out;
            }

            // A 52 degree vertical field of view. The perspective divide is left
            // to the hardware by putting the depth in w.
            float focal = 1.0 / tan(0.4538);
            out.position = float4(cam.x * focal / aspect, cam.y * focal, 0.0, cam.z);

            // A sprite's world radius projects to `r * focal / z` in clip
            // space, and clip space spans two units across the viewport — so
            // pixels need the extra factor of half the framebuffer height.
            // Without it every sprite in the scene came out exactly one pixel
            // and the whole world was a faint dust of dots.
            float worldR = (kind == 0.0) ? 0.017 : 0.017;
            out.size = clamp(worldR * focal / cam.z * u.resolution.y,
                             1.2, 34.0);

            // Aerial perspective: everything fades with distance, and the
            // reflections fade faster so the floor reads as polished rather than
            // as a mirror.
            float fog = exp(-cam.z * 0.115);
            float shade = fog * 1.45;
            if (kind == 0.0) shade *= 1.15 * p.w * (0.45 + d.presence * 0.80);
            else if (kind == 2.0) shade *= 0.30 * exp(-cam.z * 0.05);

            out.shade = shade;
            out.hue = p.w;
            out.kind = kind;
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

            // Tight core plus a soft halo: one gaussian gives a line either
            // hard-edged or mushy, and a vector display has both at once.
            float core = exp(-r2 * 9.0);
            float halo = exp(-r2 * 1.8) * 0.32;

            float3 col;
            if (vs.kind == 0.0) {
                // The floor stays cold and stays out of the way.
                col = float3(0.16, 0.42, 0.78);
            } else {
                // Each dancer keeps a colour; the beat pushes the whole crowd
                // toward white together, which is what makes them read as
                // hearing the same track.
                float t = vs.hue;
                float3 a = float3(0.20, 0.85, 1.00);
                float3 b = float3(1.00, 0.32, 0.72);
                float3 e = float3(0.55, 1.00, 0.55);
                col = mix(a, b, t);
                col = mix(col, e, 0.35 * max(0.0, sin(6.2831853 * (t + 0.25))));
                col = mix(col, float3(1.0), d.pulse * 0.35 + d.treble * 0.15);
            }

            col *= vs.shade * (core + halo);
            // Dancers are allowed to bloom past white; the floor is not.
            if (vs.kind == 1.0) col *= 1.0 + d.bass * 1.4;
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
