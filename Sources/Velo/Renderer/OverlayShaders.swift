import Foundation

/// What the overlay visuals share.
///
/// These are screened over a video, usually of somebody playing records, and
/// that sets rules an ordinary visual does not have. The person has to stay
/// visible. Nothing may clip, because a clipped overlay is a white hole in the
/// shot. And black has to be exactly black, because anything else is a grey
/// film over the whole picture.
enum OverlayShaders {

    static let common = """
        /// 0 over the middle of the frame, where the person is, 1 toward the
        /// edges. An ellipse, a little taller than it is wide.
        static inline float clearOfMiddle(float2 p, float inner, float outer) {
            return smoothstep(inner, outer, length(p * float2(0.86, 0.80)));
        }

        /// Limit, grade and dither.
        ///
        /// The limit works on the strongest channel and scales all three
        /// together, so light that piles up gets no brighter but keeps its
        /// colour. Limiting each channel alone is what turns overlaps white.
        ///
        /// The dither matters more here than on a bright scene: slow dark
        /// gradients band at 8 bits, and a video encoder then makes the bands
        /// worse. It is left off where the picture is black.
        static inline float4 finishOverlay(float3 col, float2 px, float ceiling,
                                           constant Uniforms &u)
        {
            float m = max(col.r, max(col.g, col.b));
            if (m < 1e-4) { return float4(0.0, 0.0, 0.0, 1.0); }
            col *= ceiling * (1.0 - exp(-m / ceiling)) / m;
            col = themeGrade(col, u) * u.dim;
            float n = fract(52.9829189 * fract(dot(floor(px), float2(0.06711056, 0.00583715))));
            float lit = smoothstep(0.0, 2.0 / 255.0, max(col.r, max(col.g, col.b)));
            return float4(max(col + (n - 0.5) / 255.0 * lit, 0.0), 1.0);
        }
        """
}
