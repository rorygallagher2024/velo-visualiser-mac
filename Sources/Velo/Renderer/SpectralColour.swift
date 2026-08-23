import Foundation

/// Audio frequency to the colour a physicist would call it.
///
/// The usual way to colour a spectrum is to run hue from 0 to 1 across the
/// bins. It is easy and it is arbitrary: nothing connects the hue wheel to
/// sound, so a "different colour per frequency" means only that they differ.
///
/// This does it properly. Audible sound spans about ten octaves and visible
/// light spans slightly less than one, so the audio range is mapped onto
/// 380-700 nm by octave — low frequency to long wavelength, which puts a kick
/// drum at deep red and a hi-hat at violet, the same direction the words
/// "low" and "high" already point. That wavelength is then pushed through
/// analytic fits to the CIE 1931 colour matching functions to get XYZ, and XYZ
/// through the sRGB primaries to get something a display can show.
///
/// The pay-off is that the colours are not evenly spaced, and should not be:
/// the eye has a broad, bright response through yellow-green and a narrow, dim
/// one at both ends, so a spectrum rendered this way is brilliant through the
/// middle and falls away into dim red and dim violet. That is what a real
/// spectrum looks like through a prism, and it is information — two bins an
/// octave apart in the mids are far easier to tell apart than two an octave
/// apart at the very top, exactly as they are to hear.
enum SpectralColour {

    /// Piecewise Gaussian, the building block of the Wyman-Sledge-Sloan fits to
    /// the colour matching functions: one standard deviation below the peak,
    /// another above it, because the real curves are not symmetric.
    private static func lobe(_ x: Float, _ mu: Float,
                             _ sigmaLow: Float, _ sigmaHigh: Float) -> Float {
        let sigma = x < mu ? sigmaLow : sigmaHigh
        let t = (x - mu) / sigma
        return expf(-0.5 * t * t)
    }

    /// CIE 1931 XYZ for a single wavelength in nanometres.
    private static func matching(_ nm: Float) -> (Float, Float, Float) {
        let x = 1.056 * lobe(nm, 599.8, 37.9, 31.0)
              + 0.362 * lobe(nm, 442.0, 16.0, 26.7)
              - 0.065 * lobe(nm, 501.1, 20.4, 26.2)
        let y = 0.821 * lobe(nm, 568.8, 46.9, 40.5)
              + 0.286 * lobe(nm, 530.9, 16.3, 31.1)
        let z = 1.217 * lobe(nm, 437.0, 11.8, 36.0)
              + 0.681 * lobe(nm, 459.0, 26.0, 13.8)
        return (x, y, z)
    }

    /// Where a frequency lands in the audible range, by octave. 20 Hz is 0 and
    /// 20 kHz is 1.
    static func position(ofHz hz: Float) -> Float {
        let t = log2f(max(hz, 20) / 20) / log2f(1000)
        return min(max(t, 0), 1)
    }

    /// Display colour for an audible frequency, normalised to unit brightness.
    ///
    /// Returned at full intensity rather than at the eye's luminous efficiency,
    /// because a scene wants to control its own brightness from the audio; the
    /// *hue* is what carries the physics, and dividing it out here would make
    /// the deep reds and violets so dark as to be invisible. Their relative
    /// dimness is kept, just compressed.
    static func rgb(forHz hz: Float) -> (Float, Float, Float) {
        let t = position(ofHz: hz)
        let nm = 700 - t * (700 - 380)
        let (x, y, z) = matching(nm)

        // XYZ to linear sRGB.
        var r = 3.2406 * x - 1.5372 * y - 0.4986 * z
        var g = -0.9689 * x + 1.8758 * y + 0.0415 * z
        var b = 0.0557 * x - 0.2040 * y + 1.0570 * z

        // A single wavelength is a fully saturated colour and sits outside any
        // display's triangle, so at least one channel comes out negative. Adding
        // back the shortfall desaturates it to the nearest colour the display
        // can actually make, which is what a spectrum photographed on a real
        // camera does too.
        let deficit = min(min(r, g), min(b, 0))
        r -= deficit; g -= deficit; b -= deficit

        // Compress rather than normalise. Straight normalisation would make the
        // 700 nm end as bright as the 555 nm end, which is where the eye is most
        // sensitive by a factor of thousands — the falloff is real and worth
        // keeping, just not at full strength.
        let peak = max(max(r, g), max(b, 1e-4))
        let scale = powf(1 / peak, 0.78)
        return (r * scale, g * scale, b * scale)
    }
}
