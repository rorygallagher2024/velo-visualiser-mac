import Accelerate
import Foundation

/// Which key a track is in, worked out from the notes it plays.
///
/// The shared analyser cannot do this. Its window is 1024 samples, so its bins
/// are 47 Hz apart, and at the bottom of the piano whole chords fit inside one.
/// This takes a third of a second at a time, which separates neighbouring notes
/// from about 100 Hz up, and looks ten times a second because a key does not
/// change any faster than that.
///
/// Three steps. **Peaks, not bins**: drums are broad and notes are narrow, so
/// only narrow peaks are counted, each placed between bins by interpolation.
/// **Tuning**: a record pitched up two per cent has every note a third of a
/// semitone sharp, so how far notes sit from the piano, on average, is measured
/// and taken out. **Matching**: the balance of the twelve notes over the last
/// quarter minute is compared with what each of the 24 keys usually sounds like.
///
/// It is an estimate. A key and its relative (C major and A minor) use the same
/// seven notes, and a track that sits on one bass note may not settle which.
/// `confidence` is how far ahead the winner is.
final class KeyFinder {

    static let window = 16_384
    private static let hop: Float = 0.1

    /// The twelve notes right now, C first, 0...1.
    private(set) var notes = [Float](repeating: 0, count: 12)
    /// 0...11 major from C, 12...23 minor from C, or nil while undecided.
    private(set) var key: Int?
    private(set) var confidence: Float = 0
    /// The next best key, while it is too close to rule out.
    private(set) var runnerUp: Int?
    /// How far the track sits from concert pitch, in cents.
    private(set) var cents: Float = 0

    private let half = KeyFinder.window / 2
    private let log2n = vDSP_Length(14)
    private let fft: FFTSetup
    private var hann = [Float](repeating: 0, count: KeyFinder.window)
    private var frame = [Float](repeating: 0, count: KeyFinder.window)
    private var real = [Float](repeating: 0, count: KeyFinder.window / 2)
    private var imag = [Float](repeating: 0, count: KeyFinder.window / 2)
    private var mags = [Float](repeating: 0, count: KeyFinder.window / 2)

    private var target = [Float](repeating: 0, count: 12)
    private var total = [Float](repeating: 0, count: 12)
    private var heard: Float = 0
    private var quiet: Float = 0
    private var wait: Float = 0
    private var tuneX: Float = 0
    private var tuneY: Float = 0
    private var rival: Int?
    private var rivalFor: Float = 0

    /// How strongly each step of the scale turns up, root first.
    private static let major: [Float] =
        [6.6, 2.0, 3.5, 2.3, 4.6, 4.0, 2.5, 5.2, 2.4, 3.7, 2.3, 3.4]
    private static let minor: [Float] =
        [6.5, 2.7, 3.5, 5.4, 2.6, 3.5, 2.5, 5.2, 4.0, 2.7, 4.3, 3.2]

    init() {
        fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&hann, vDSP_Length(Self.window), Int32(vDSP_HANN_NORM))
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    /// Call every frame. `fill` is asked for the newest `window` samples only
    /// when it is time to look.
    func update(rate: Double, dt: Float, fill: (UnsafeMutablePointer<Float>) -> Void) {
        for i in 0..<12 {
            let speed: Float = target[i] > notes[i] ? 14 : 3.5
            notes[i] += (target[i] - notes[i]) * min(dt * speed, 1)
        }
        wait -= dt
        guard wait <= 0 else { return }
        wait = max(wait + Self.hop, 0)
        frame.withUnsafeMutableBufferPointer { fill($0.baseAddress!) }
        look(rate: Float(rate))
    }

    private func look(rate: Float) {
        var level: Float = 0
        vDSP_rmsqv(frame, 1, &level, vDSP_Length(Self.window))
        guard level > 0.001 else {
            for i in 0..<12 { target[i] = 0 }
            quiet += Self.hop
            // The next thing played is a different track.
            if quiet > 2.5 { forget() }
            return
        }
        quiet = 0
        spectrum()

        // Narrow peaks between about F2 and C7.
        let perBin = rate / Float(Self.window)
        let lo = max(Int(88 / perBin), 14)
        let hi = min(Int(2100 / perBin), half - 14)
        guard hi > lo else { return }
        var top: Float = 0
        for k in lo..<hi where mags[k] > top { top = mags[k] }
        guard top > 0 else { return }

        var sum: Float = 0
        for k in (lo - 12)...(lo + 12) { sum += mags[k] }
        let tuning = atan2f(tuneY, tuneX) / (2 * .pi)
        var found = [Float](repeating: 0, count: 12)
        var tx: Float = 0, ty: Float = 0
        for k in lo..<hi {
            if k > lo { sum += mags[k + 12] - mags[k - 13] }
            let m = mags[k]
            guard m > mags[k - 1], m >= mags[k + 1], m > top * 0.012, m > sum / 25 * 2.0
            else { continue }
            let a = logf(mags[k - 1] + 1e-9), b = logf(m + 1e-9), c = logf(mags[k + 1] + 1e-9)
            let shift = 0.5 * (a - c) / min(a - 2 * b + c, -1e-6)
            let hz = (Float(k) + min(max(shift, -0.5), 0.5)) * perBin
            let pitch = 69 + 12 * log2f(hz / 440)
            // The middle of the keyboard says most about the key.
            let octave = log2f(hz / 260)
            let weight = sqrtf(m / top) * expf(-octave * octave / 2.6)

            let off = (pitch - pitch.rounded()) * 2 * .pi
            tx += cosf(off) * weight
            ty += sinf(off) * weight
            let tuned = pitch - tuning
            let note = tuned.rounded()
            let miss = (tuned - note) / 0.22
            let pc = ((Int(note) % 12) + 12) % 12
            found[pc] += weight * expf(-miss * miss)
        }
        let keep = expf(-Self.hop / 6)
        tuneX = tuneX * keep + tx
        tuneY = tuneY * keep + ty
        cents = atan2f(tuneY, tuneX) / (2 * .pi) * 100

        let most = found.max() ?? 0
        guard most > 0 else { return }
        let fade = expf(-Self.hop / 15)
        let all = found.reduce(0, +)
        for i in 0..<12 {
            target[i] = found[i] / most
            total[i] = total[i] * fade + found[i] / all
        }
        heard += Self.hop
        decide()
    }

    private func spectrum() {
        vDSP_vmul(frame, 1, hann, 1, &frame, 1, vDSP_Length(Self.window))
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                frame.withUnsafeBufferPointer { src in
                    src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
            }
        }
    }

    private func decide() {
        var best = 0, bestScore: Float = -2
        var scores = [Float](repeating: 0, count: 24)
        for k in 0..<24 {
            scores[k] = Self.match(total, k < 12 ? Self.major : Self.minor, root: k % 12)
            if scores[k] > bestScore { bestScore = scores[k]; best = k }
        }
        guard heard > 2.5 else { return }
        if key == nil { key = best }
        if let now = key {
            // A challenger has to be clearly ahead, and stay there.
            if best != now, bestScore > scores[now] + 0.015 {
                rivalFor = rival == best ? rivalFor + Self.hop : 0
                rival = best
                if rivalFor > 1.5 { key = best; rival = nil; rivalFor = 0 }
            } else {
                rival = nil
                rivalFor = 0
            }
        }
        guard let now = key else { return }
        var next = now == 0 ? 1 : 0
        for k in 0..<24 where k != now && scores[k] > scores[next] { next = k }
        let lead = max(scores[now] - scores[next], 0)
        // Major or minor is settled by one note, the third. Plenty of techno never
        // plays it, and then the answer is half a guess whatever the scores say.
        let root = now % 12
        let third = max(total[(root + 3) % 12], total[(root + 4) % 12])
        let told = min(third / max(total[root] * 0.22, 1e-6), 1)
        if told < 0.5 { next = now < 12 ? now + 12 : now - 12 }

        // Two thresholds, so it does not flicker between them.
        if lead < 0.045 || told < 0.5 { runnerUp = next } else if lead > 0.075, told > 0.7 { runnerUp = nil }
        let sure = min(max(lead / 0.10, 0), 1) * min(max((scores[now] - 0.35) / 0.35, 0), 1)
            * min(heard / 8, 1) * (0.35 + 0.65 * told)
        confidence += (sure - confidence) * 0.12
    }

    /// Correlation of what was heard with one key's usual balance.
    private static func match(_ x: [Float], _ profile: [Float], root: Int) -> Float {
        let mx = x.reduce(0, +) / 12, my = profile.reduce(0, +) / 12
        var xy: Float = 0, xx: Float = 0, yy: Float = 0
        for i in 0..<12 {
            let a = x[(i + root) % 12] - mx, b = profile[i] - my
            xy += a * b; xx += a * a; yy += b * b
        }
        return xx > 1e-9 ? xy / sqrtf(xx * yy) : 0
    }

    private func forget() {
        for i in 0..<12 { total[i] = 0 }
        heard = 0; confidence = 0; key = nil; runnerUp = nil
        tuneX = 0; tuneY = 0; cents = 0
        rival = nil; rivalFor = 0
    }

    // MARK: - Names

    /// Position on the mixing wheel, 1...12. One step round is a fifth, which is
    /// one note different, so neighbours blend. A minor and C major are both 8.
    static func number(_ key: Int) -> Int {
        let major = key < 12 ? key : (key - 12 + 3) % 12
        return (major * 7 + 7) % 12 + 1
    }

    static func isMinor(_ key: Int) -> Bool { key >= 12 }

    /// The mixing code: number, then A for minor or B for major.
    static func code(_ key: Int) -> String { "\(number(key))\(isMinor(key) ? "A" : "B")" }

    /// Spelled the way each key usually is.
    static func title(_ key: Int) -> String {
        let major = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        let minor = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "G#", "A", "Bb", "B"]
        return isMinor(key) ? minor[key - 12] + " minor" : major[key] + " major"
    }

    /// Whether one track in each key will sound right played together: the same
    /// place on the wheel, one step round, or straight across.
    static func blends(_ a: Int, _ b: Int) -> Bool {
        let step = abs(number(a) - number(b))
        return isMinor(a) == isMinor(b) ? min(step, 12 - step) <= 1 : step == 0
    }
}
