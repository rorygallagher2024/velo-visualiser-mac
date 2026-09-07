import QuartzCore
import SwiftUI

/// The BPM readout, on the C key.
///
/// The one number in the app meant to be looked at rather than read, so it is
/// set in the spectacle face at a size where that face has something to say,
/// and everything around it is deliberately quiet: tracked small caps and a
/// hairline. Nothing is boxed and nothing has a background — over a visual, a
/// panel would read as a different application sitting on top.
///
/// **It does not move with the music.** An earlier version pulsed the numerals
/// on every beat and showed a dot flashing as beats were detected. Both were
/// wrong for the same reason: a tempo readout is an instrument, and an
/// instrument that jumps is harder to read, not easier. The visuals behind it
/// are already showing the beat — that is their entire job — and a number
/// twitching in front of them is noise competing with signal. It changes when
/// the tempo changes and is otherwise still.
///
/// **The bar pips appear only under Ableton Link.** Nothing else in the app
/// knows where bar one is. Beats detected from a microphone are counted from
/// whenever the app was switched on, and the 4/4 tracker locks a grid rather
/// than finding a downbeat — so four pips with one lit would be asserting
/// something no part of the system has established.
struct BpmOverlay: View {

    var tempo: TempoEstimator.Snapshot

    var body: some View {
        Group {
            if tempo.barKnown {
                // The only part that needs a per-frame clock: advancing the
                // pip on the beat rather than whenever the model next polls,
                // which at four times a second would lag a beat by up to a
                // quarter of a second.
                TimelineView(.animation) { _ in
                    content(beat: predictedBeat())
                }
            } else {
                content(beat: 0)
            }
        }
        .allowsHitTesting(false)
    }

    /// Beat index run forward from the last one, using the known tempo.
    private func predictedBeat() -> Int {
        guard tempo.bpm > 1, tempo.lastBeatAt > 0 else { return tempo.beatIndex }
        let period = Double(60 / tempo.bpm)
        let elapsed = CACurrentMediaTime() - tempo.lastBeatAt
        guard elapsed >= 0, elapsed / period < 8 else { return tempo.beatIndex }
        return tempo.beatIndex + Int(elapsed / period)
    }

    private func content(beat: Int) -> some View {
        VStack(spacing: 0) {
            sourceLine
                .padding(.bottom, 18)

            numerals

            rule
                .padding(.top, 22)

            if tempo.barKnown {
                pips(beat: beat)
                    .padding(.top, 18)
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.55), radius: 24, y: 6)
    }

    // MARK: - Parts

    private var sourceLine: some View {
        HStack(spacing: 10) {
            Text(tempo.source.label.uppercased())
                .font(Velo.label(11))
                .tracking(3.4)
            if tempo.source == .detected {
                Text(String(format: "%.0f%%", tempo.confidence * 100))
                    .font(Velo.readout(11))
                    .monospacedDigit()
                    .opacity(0.7)
            }
        }
        .foregroundStyle(.white.opacity(0.42))
    }

    private var numerals: some View {
        let live = tempo.bpm > 1
        // Rounded when no decimal follows it, truncated when one does — or a
        // reading of 124.9 would show as 124 with nothing to explain it.
        let whole = live ? (tempo.precise ? Int(tempo.bpm) : Int(tempo.bpm.rounded())) : 0
        let tenth = live ? Int((tempo.bpm - Float(Int(tempo.bpm))) * 10) % 10 : 0

        return ZStack {
            if live {
                Text("\(whole)")
                    .font(Velo.spectacle(138))
                    .monospacedDigit()
                    // The odometer roll, and the only movement left. Only the
                    // digits that actually change move, which is the difference
                    // between a tempo display and a slot machine.
                    .contentTransition(.numericText(value: Double(whole)))
                    .animation(.snappy(duration: 0.45), value: whole)
                    // The suffix hangs off the number rather than sharing a row
                    // with it. Centring the whole line instead puts the number —
                    // the thing the eye anchors on — about seventy pixels left
                    // of centre, which reads as a mistake even to someone who
                    // could not say why.
                    .overlay(alignment: .bottomTrailing) { suffix(tenth: tenth) }
            } else {
                placeholder
            }
        }
        .frame(height: 150)
        .opacity(live ? 1 : 0.9)
        // Crossfade rather than cut when the tempo first arrives, which is a
        // moment that happens in front of an audience.
        .animation(.easeInOut(duration: 0.4), value: live)
    }

    private func suffix(tenth: Int) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 20) {
            if tempo.precise {
                Text(".\(tenth)")
                    .font(Velo.spectacle(52))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.45))
                    .contentTransition(.numericText(value: Double(tenth)))
                    .animation(.snappy(duration: 0.3), value: tenth)
            }

            Text("BPM")
                .font(Velo.label(15))
                .tracking(4.5)
                .foregroundStyle(.white.opacity(0.5))
        }
        .fixedSize()
        // The gap between the number and its suffix. Ten was not enough: the
        // 4's diagonal reaches well past its advance width, so the decimal
        // point sat underneath it.
        .padding(.leading, 30)
        // Redefine the trailing guide as the leading edge, so the suffix is
        // placed starting where the number ends instead of overlapping it. No
        // measurement needed, and it survives any digit count.
        .alignmentGuide(.trailing) { $0[.leading] }
        .offset(y: -20)
    }

    /// A hairline under the number. Static: it used to widen on the beat, which
    /// was the same mistake as pulsing the numerals.
    private var rule: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.85), .white.opacity(0)],
                    startPoint: .leading, endPoint: .trailing))
            .frame(width: 210, height: 1)
            .opacity(0.4)
    }

    /// Three rules where the digits will be.
    ///
    /// Drawn rather than typed. Em dashes set at 138 point sit near the middle
    /// of the em square, so they float well above the baseline everything else
    /// is aligned to and the row falls apart. Rules go exactly where they are
    /// put.
    private var placeholder: some View {
        HStack(spacing: 20) {
            ForEach(0..<3, id: \.self) { _ in
                Rectangle()
                    .fill(.white.opacity(0.20))
                    .frame(width: 54, height: 3)
            }
        }
        // Down onto the baseline the digits will occupy, so the switch from
        // placeholder to number does not also move vertically.
        .offset(y: 40)
    }

    /// Position in the bar. Only ever drawn under Link — see the type comment.
    private func pips(beat: Int) -> some View {
        HStack(spacing: 16) {
            ForEach(0..<4, id: \.self) { i in
                let active = (beat % 4 + 4) % 4 == i
                Circle()
                    .fill(.white.opacity(active ? 1.0 : 0.24))
                    .frame(width: active ? 8 : 5, height: active ? 8 : 5)
                    .animation(.snappy(duration: 0.12), value: active)
            }
        }
        .frame(height: 8)
    }
}
