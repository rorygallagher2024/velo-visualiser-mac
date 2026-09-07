import AppKit
import SwiftUI

/// Renders the on-canvas overlays to PNG, headlessly.
///
/// `SelfTest` does this for the visuals, and its reasoning applies just as well
/// here: a layout can compile, run and be completely wrong, and the only way to
/// catch that without a person at the screen is to look at the pixels. The
/// alternative — launching the app and capturing the screen — needs screen
/// recording permission, catches whatever else happens to be in front, and is
/// no use in a headless run.
///
/// `VELO_UI_PREVIEW=<directory>` writes one frame per state and exits. The BPM
/// readout is drawn at several tempos and beat phases, because the interesting
/// failures are in the states that are hard to reach by hand: no tempo yet, a
/// three-digit tempo against a two-digit one, and the pulse at its peak.
enum OverlayPreview {

    @MainActor
    static func run(into directory: String) -> Never {
        Velo.registerFonts()
        let url = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)

        var cases: [(String, TempoEstimator.Snapshot)] = []

        var listening = TempoEstimator.Snapshot()
        listening.source = .none
        cases.append(("bpm-listening", listening))

        for (name, bpm, source, confidence) in [
            ("bpm-124-detected", Float(124.4), TempoEstimator.Snapshot.Source.detected, Float(0.94)),
            ("bpm-98-low-confidence", Float(98.2), .detected, Float(0.41)),
            ("bpm-174-link", Float(174.0), .link, Float(1.0)),
            ("bpm-128-grid", Float(128.0), .grid, Float(0.9)),
        ] {
            var s = TempoEstimator.Snapshot()
            s.bpm = bpm
            s.source = source
            s.confidence = confidence
            // Placed just before now, so the pulse is caught near its peak —
            // the frame worth checking, since that is when the type is at its
            // largest and any clipping shows.
            s.lastBeatAt = CACurrentMediaTime() - 0.02
            s.beatIndex = 2
            cases.append((name, s))
        }

        for (name, snapshot) in cases {
            render(BpmOverlay(tempo: snapshot), to: url, named: name)
        }
        print("[preview] wrote \(cases.count) frames to \(directory)")
        exit(0)
    }

    /// One overlay, composited over black at canvas size.
    @MainActor
    private static func render(_ view: some View, to directory: URL, named: String) {
        let framed = ZStack {
            Color.black
            view
        }
        .frame(width: 1600, height: 900)

        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else {
            print("[preview] FAILED to render \(named)")
            return
        }
        try? png.write(to: directory.appendingPathComponent("\(named).png"))
    }
}
