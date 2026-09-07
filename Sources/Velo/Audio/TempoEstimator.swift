import Foundation
import QuartzCore

/// What the BPM readout shows, and where the number came from.
///
/// Two sources already know the tempo, and both are switched off by default:
/// Ableton Link is told it, and the 4/4 tracker derives it by autocorrelation.
/// With neither running there was no tempo anywhere in the app — a BPM counter
/// wired straight to them would have read nothing in the configuration most
/// people are actually in.
///
/// So this falls back to timing the beats the reactive detector is already
/// producing. That detector fires on transients rather than on a grid, so its
/// intervals are noisy and include hits that are not beats; a mean of them is
/// worthless. A median is not, because it ignores the outliers entirely, and
/// the spread around it is a usable confidence.
struct TempoEstimator {

    struct Snapshot: Equatable {
        enum Source: Equatable {
            case none, link, grid, detected

            var label: String {
                switch self {
                case .none: return "listening"
                case .link: return "ableton link"
                case .grid: return "4/4 grid"
                case .detected: return "detected"
                }
            }
        }

        var bpm: Float = 0
        var confidence: Float = 0
        var source: Source = .none

        /// Whether the tempo is known precisely enough to print a decimal.
        ///
        /// Only when Link tells us: there the number is transmitted, not
        /// measured. Everything else here is derived from the timing of
        /// detected onsets, and a millisecond of jitter on a 480 ms beat is a
        /// quarter of a BPM — so a tenth of a BPM is below the noise. Printing
        /// one anyway would be claiming a precision that does not exist, which
        /// is worse than printing less.
        var precise: Bool { source == .link }

        /// Whether anything actually knows where the bar starts.
        ///
        /// Only Link, and only because the user aligns it themselves with the
        /// bar offset. Everything else here finds a *grid* — a spacing of
        /// beats — which is a different thing from finding bar one, and the
        /// distinction is easy to lose because a locked grid feels like
        /// knowledge. The 4/4 tracker's confidence is confidence in the tempo,
        /// not in the downbeat: it does not detect the first beat, and in
        /// practice it does not get it right. Off a microphone there is a beat
        /// and nothing more.
        var barKnown: Bool { source == .link }
        /// `CACurrentMediaTime` of the most recent beat, so a view can run its
        /// own phase forward smoothly instead of being limited to how often the
        /// model is polled.
        var lastBeatAt: Double = 0
        var beatIndex: Int = 0
    }

    private(set) var snapshot = Snapshot()

    /// Intervals are folded into one octave so that a detector firing on
    /// off-beats does not report half tempo.
    ///
    /// The octave is 90 to 180, which takes house, techno, trance and
    /// drum and bass at the number people actually say. It is a real choice
    /// rather than a neutral one: material genuinely below 90 — slower hip hop,
    /// downtempo — folds up and reads double. There is no fold that is right
    /// for every genre, and this one is right for the music this app is for.
    private static let lowBpm: Float = 90
    private static let highBpm: Float = 180

    private var intervals: [Float] = []
    private var lastCount = 0
    private var lastAt: Double = 0
    private var beatIndex = 0
    private var eased: Float = 0

    mutating func update(beatCount: Int, linkBpm: Float, gridBpm: Float) {
        let now = CACurrentMediaTime()

        if beatCount != lastCount {
            if lastAt > 0 {
                let gap = Float(now - lastAt)
                if gap > 0.24, gap < 2.4 { push(fold(60 / gap)) }
            }
            lastCount = beatCount
            lastAt = now
            beatIndex &+= 1
            snapshot.lastBeatAt = now
            snapshot.beatIndex = beatIndex
        }

        // Nothing for a while: let the estimate go rather than leaving a stale
        // number sitting confidently on screen through a silence.
        if lastAt > 0, now - lastAt > 4 {
            intervals.removeAll(keepingCapacity: true)
            eased = 0
        }

        if linkBpm > 1 {
            adopt(linkBpm, confidence: 1, source: .link)
        } else if gridBpm > 1 {
            adopt(gridBpm, confidence: 0.9, source: .grid)
        } else if let median = medianBpm() {
            adopt(median, confidence: agreement(around: median), source: .detected)
        } else {
            snapshot.bpm = 0
            snapshot.confidence = 0
            snapshot.source = .none
        }
    }

    private mutating func adopt(_ value: Float, confidence: Float, source: Snapshot.Source) {
        // Ease small corrections, jump large ones. Easing a genuine tempo change
        // makes the display crawl across two bars of nonsense; jumping a small
        // one makes it flicker between neighbours.
        if eased <= 0 || abs(value - eased) > 6 {
            eased = value
        } else {
            eased += (value - eased) * 0.18
        }
        snapshot.bpm = eased
        snapshot.confidence = confidence
        snapshot.source = source
    }

    private func fold(_ bpm: Float) -> Float {
        var value = bpm
        while value < Self.lowBpm { value *= 2 }
        while value > Self.highBpm { value /= 2 }
        return value
    }

    private mutating func push(_ bpm: Float) {
        intervals.append(bpm)
        if intervals.count > 28 { intervals.removeFirst() }
    }

    private func medianBpm() -> Float? {
        guard intervals.count >= 4 else { return nil }
        let sorted = intervals.sorted()
        return sorted[sorted.count / 2]
    }

    /// How many of the recent intervals agree with the median, which is a far
    /// better description of confidence than their spread: one wild outlier
    /// moves a standard deviation a long way and this not at all.
    private func agreement(around median: Float) -> Float {
        guard !intervals.isEmpty else { return 0 }
        let close = intervals.filter { abs($0 - median) < median * 0.035 }.count
        return Float(close) / Float(intervals.count)
    }
}
