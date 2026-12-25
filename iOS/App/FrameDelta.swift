import CoreGraphics
import Foundation

/// Compact visual fingerprint of a captured frame, computed on CPU (< 2 ms)
/// with zero external dependencies. Excludes the top 7% status bar so clock
/// ticks and the pulsing screen-share dot never trigger false deltas.
struct FrameFingerprint: Sendable, Equatable {
    /// 64-bit perceptual difference hash (dHash) formatted as 16 lowercase hex chars.
    let hash: String
    /// 48x96 grayscale outline without status bar, matching `ScreenPatch.outline`.
    let outline: [UInt8]

    var isEmpty: Bool { outline.isEmpty || hash.isEmpty }
}

/// Visual difference between the screen before an action and the screen after it.
struct DeltaResult: Sendable, Equatable {
    let changed: Bool
    /// Normalized change magnitude in `0.0...1.0`.
    let score: Double
    let beforeHash: String
    let afterHash: String

    static let unchanged = DeltaResult(changed: false, score: 0, beforeHash: "", afterHash: "")

    /// Compact hint injected into the model context when the previous gesture produced no visible change.
    var modelHint: String? {
        changed ? nil : "[Delta: no visual change after previous action]"
    }
}

/// Lightweight frame-to-frame visual delta detector (< 2 ms, zero dependencies).
enum FrameDelta {
    /// Per-cell luminance difference required to ignore compression noise.
    static let pixelNoiseFloor = 10
    /// Minimum changed cells (out of 48x96) so a blinking cursor does not count as a change.
    static let minChangedCells = 3

    private static let outlineWidth = 48
    private static let outlineHeight = 96

    /// Computes a perceptual dHash and grayscale outline from a `CGImage`.
    static func fingerprint(_ image: CGImage) -> FrameFingerprint {
        let outline = ScreenPatch.outline(image)
        guard outline.count == outlineWidth * outlineHeight else {
            return FrameFingerprint(hash: "", outline: [])
        }
        return FrameFingerprint(hash: dHash(from: outline), outline: outline)
    }

    /// Compares two `CGImage` frames directly.
    static func compare(_ before: CGImage, _ after: CGImage) -> DeltaResult {
        compare(fingerprint(before), fingerprint(after))
    }

    /// Compares two precomputed `FrameFingerprint` values.
    static func compare(_ before: FrameFingerprint, _ after: FrameFingerprint) -> DeltaResult {
        guard !before.outline.isEmpty, before.outline.count == after.outline.count else {
            let differs = !before.hash.isEmpty && !after.hash.isEmpty && before.hash != after.hash
            return DeltaResult(changed: differs, score: differs ? 1.0 : 0.0, beforeHash: before.hash, afterHash: after.hash)
        }
        let count = before.outline.count
        var changedCells = 0
        var totalDiff = 0
        for index in 0..<count {
            let diff = abs(Int(before.outline[index]) - Int(after.outline[index]))
            totalDiff += diff
            if diff > pixelNoiseFloor {
                changedCells += 1
            }
        }
        let changed = changedCells >= minChangedCells
        let changedRatio = Double(changedCells) / Double(count)
        let meanDiff = Double(totalDiff) / Double(count * 255)
        let score = min(1.0, max(changedRatio, meanDiff))
        return DeltaResult(changed: changed, score: score, beforeHash: before.hash, afterHash: after.hash)
    }

    /// Fast 64-bit FNV-1a hex hash for raw encoded bytes (e.g. JPEG fallback).
    static func hash(_ data: Data) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in data {
            value ^= UInt64(byte)
            value = value &* 0x100000001b3
        }
        return String(format: "%016llx", value)
    }

    /// Computes a 64-bit perceptual difference hash (9x8 grid -> 8x8 horizontal gradients)
    /// directly from the 48x96 grayscale outline without a second `CGContext` draw.
    private static func dHash(from outline: [UInt8]) -> String {
        var grid = [Int](repeating: 0, count: 9 * 8)
        let rowsPerBand = outlineHeight / 8 // 12
        for row in 0..<8 {
            let yStart = row * rowsPerBand
            let yEnd = yStart + rowsPerBand
            for col in 0..<9 {
                let xStart = (col * outlineWidth) / 9
                let xEnd = max(xStart + 1, ((col + 1) * outlineWidth) / 9)
                var sum = 0
                var samples = 0
                for y in yStart..<yEnd {
                    let rowOffset = y * outlineWidth
                    for x in xStart..<xEnd {
                        sum += Int(outline[rowOffset + x])
                        samples += 1
                    }
                }
                grid[row * 9 + col] = samples > 0 ? sum / samples : 0
            }
        }
        var bits: UInt64 = 0
        var shift: UInt64 = 0
        for row in 0..<8 {
            let base = row * 9
            for col in 0..<8 {
                if grid[base + col] > grid[base + col + 1] {
                    bits |= (1 << shift)
                }
                shift += 1
            }
        }
        return String(format: "%016llx", bits)
    }
}
