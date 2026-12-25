#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Lightweight frame-to-frame visual delta detector (< 2 ms, zero dependencies).
enum FrameDelta {
    /// Per-cell luminance difference required to ignore compression noise.
    static let pixelNoiseFloor = FrameDeltaCore.pixelNoiseFloor
    /// Minimum changed cells (out of 48x96) so a blinking cursor does not count as a change.
    static let minChangedCells = FrameDeltaCore.minChangedCells

    private static let outlineWidth = FrameDeltaCore.outlineWidth
    private static let outlineHeight = FrameDeltaCore.outlineHeight

    #if canImport(CoreGraphics)
    /// Computes a perceptual dHash and grayscale outline from a `CGImage`.
    static func fingerprint(_ image: CGImage) -> FrameFingerprint {
        let outline = ScreenPatch.outline(image)
        guard outline.count == outlineWidth * outlineHeight else {
            return FrameFingerprint(hash: "", outline: [])
        }
        return FrameFingerprint(hash: FrameDeltaCore.dHash(from: outline), outline: outline)
    }

    /// Compares two `CGImage` frames directly.
    static func compare(_ before: CGImage, _ after: CGImage) -> DeltaResult {
        compare(fingerprint(before), fingerprint(after))
    }

    #endif

    /// Fingerprint from a 48x96 grayscale outline (portable).
    static func fingerprint(outline: [UInt8]) -> FrameFingerprint {
        FrameDeltaCore.fingerprint(outline: outline)
    }

    /// Compares two precomputed `FrameFingerprint` values.
    static func compare(_ before: FrameFingerprint, _ after: FrameFingerprint) -> DeltaResult {
        FrameDeltaCore.compare(before, after)
    }

    /// Fast 64-bit FNV-1a hex hash for raw encoded bytes (e.g. JPEG fallback).
    static func hash(_ data: Data) -> String {
        FrameDeltaCore.fnv1a(data)
    }

    /// Hamming distance between two dHash hex strings.
    static func hammingDistance(_ a: String, _ b: String) -> Int? {
        FrameDeltaCore.hammingDistance(a, b)
    }
}
