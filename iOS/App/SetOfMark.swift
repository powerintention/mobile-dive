import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

// MARK: - Set-of-Mark numbered overlay settings

enum SetOfMarkChoice {
    static let enabledKey = "flight.setOfMarkEnabled"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

struct SetOfMarkTarget: Codable, Sendable, Equatable, Identifiable {
    let index: Int
    var id: Int { index }
    /// Normalized top-left origin and size in 0...1 screen coordinates.
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let label: String?
    let role: String?

    var centerX: Double {
        let raw = width > 0 ? x + width * 0.5 : x
        return min(1.0, max(0.0, raw))
    }

    var centerY: Double {
        let raw = height > 0 ? y + height * 0.5 : y
        return min(1.0, max(0.0, raw))
    }
}

enum SetOfMarkCommand: Sendable, Equatable {
    case show
    case hide
    case tap(Int)
}

enum SetOfMarkResolution: Sendable, Equatable {
    case resolved(target: SetOfMarkTarget, tapX: Double, tapY: Double, sensitive: SensitiveKind?)
    case notFound(Int)
    case staleFrame
    case rotatedSurface
}

/// Thread-safe registry of numbered clickable regions (1...N) with staleness TTL,
/// surface-rotation detection, and SafetyGate checking on sensitive labels.
final class SetOfMarkRegistry: @unchecked Sendable {
    static let shared = SetOfMarkRegistry()
    static let defaultStalenessTTL: TimeInterval = 8.0

    private let lock = NSLock()
    private var targets: [SetOfMarkTarget] = []
    private var frameHash: String = ""
    private var surfaceSize: SurfaceSize = SurfaceSize(width: 0, height: 0)
    private var capturedAt: Date = .distantPast
    private var visible = false
    private let stalenessTTL: TimeInterval

    init(stalenessTTL: TimeInterval = defaultStalenessTTL) {
        self.stalenessTTL = stalenessTTL
    }

    var isVisible: Bool {
        lock.lock()
        defer { lock.unlock() }
        return visible
    }

    var currentTargets: [SetOfMarkTarget] {
        lock.lock()
        defer { lock.unlock() }
        return targets
    }

    func setVisible(_ show: Bool) {
        lock.lock()
        visible = show
        lock.unlock()
    }

    func update(
        targets: [SetOfMarkTarget],
        frameHash: String,
        surfaceSize: SurfaceSize,
        at: Date = Date()
    ) {
        let valid = targets
            .filter { $0.index >= 1 && $0.x.isFinite && $0.y.isFinite }
            .sorted { $0.index < $1.index }
        lock.lock()
        self.targets = valid
        self.frameHash = frameHash
        self.surfaceSize = surfaceSize
        self.capturedAt = at
        lock.unlock()
    }

    func clear() {
        lock.lock()
        targets.removeAll()
        frameHash = ""
        capturedAt = .distantPast
        lock.unlock()
    }

    /// Resolves target #index in 0 tokens, rejecting stale frames or rotated screens,
    /// recalculating coordinates at the last instant, and checking SafetyGate on sensitive labels.
    func resolve(
        index: Int,
        currentFrameHash: String,
        currentSurface: SurfaceSize,
        now: Date = Date(),
        safetyEnabled: Bool = true
    ) -> SetOfMarkResolution {
        lock.lock()
        let snapshotTargets = targets
        let savedHash = frameHash
        let savedSurface = surfaceSize
        let savedAt = capturedAt
        lock.unlock()

        guard !snapshotTargets.isEmpty else { return .notFound(index) }

        // 1. Staleness TTL check (reject future skew > 5s or expired frame).
        let age = now.timeIntervalSince(savedAt)
        if age < -5.0 || age > stalenessTTL {
            return .staleFrame
        }

        // 2. Orientation / surface rotation check.
        if savedSurface.width > 0, savedSurface.height > 0,
           currentSurface.width > 0, currentSurface.height > 0 {
            let savedPortrait = savedSurface.height >= savedSurface.width
            let currentPortrait = currentSurface.height >= currentSurface.width
            if savedPortrait != currentPortrait {
                return .rotatedSurface
            }
            let savedRatio = savedSurface.width / savedSurface.height
            let currentRatio = currentSurface.width / currentSurface.height
            if abs(savedRatio - currentRatio) / max(savedRatio, 0.001) > 0.15 {
                return .rotatedSurface
            }
        }

        // 3. Visual frame change check.
        if !savedHash.isEmpty, !currentFrameHash.isEmpty, savedHash != currentFrameHash {
            if FrameDeltaCore.surfaceChanged(savedHash, currentFrameHash) ||
               (FrameDeltaCore.hammingDistance(savedHash, currentFrameHash) ?? 64) > 8 {
                return .staleFrame
            }
        }

        // 4. Target lookup & last-instant coordinate recalculation.
        guard let target = snapshotTargets.first(where: { $0.index == index }) else {
            return .notFound(index)
        }
        let tapX = target.centerX
        let tapY = target.centerY
        let sensitive = target.label.flatMap {
            SafetyGate.confirmationNeeded(enabled: safetyEnabled, utterance: $0)
        }
        return .resolved(target: target, tapX: tapX, tapY: tapY, sensitive: sensitive)
    }

    // MARK: FR / ES / EN Voice Parser (0 tokens)

    private static let numberWords: [String: Int] = [
        // French
        "un": 1, "une": 1, "deux": 2, "trois": 3, "quatre": 4, "cinq": 5,
        "six": 6, "sept": 7, "huit": 8, "neuf": 9, "dix": 10,
        "onze": 11, "douze": 12, "treize": 13, "quatorze": 14, "quinze": 15,
        "seize": 16, "dixsept": 17, "dixhuit": 18, "dixneuf": 19, "vingt": 20,
        // English
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
        // Spanish
        "uno": 1, "dos": 2, "tres": 3, "cuatro": 4, "cinco": 5,
        "seis": 6, "siete": 7, "ocho": 8, "nueve": 9, "diez": 10,
        "once": 11, "doce": 12, "trece": 13, "catorce": 14, "quince": 15,
        "veinte": 20
    ]

    static func parse(_ words: String) -> SetOfMarkCommand? {
        let normalized = VoiceText.normalize(words)
        guard !normalized.isEmpty else { return nil }

        // Show overlay
        let showPhrases: Set<String> = [
            "affiche les numeros", "afficher les numeros", "montre les numeros", "montrer les numeros",
            "show numbers", "show the numbers", "display numbers",
            "muestra los numeros", "mostrar los numeros", "ensena los numeros"
        ]
        if showPhrases.contains(normalized) { return .show }

        // Hide overlay
        let hidePhrases: Set<String> = [
            "cache les numeros", "cacher les numeros", "masque les numeros", "masquer les numeros",
            "hide numbers", "hide the numbers",
            "oculta los numeros", "ocultar los numeros", "esconde los numeros"
        ]
        if hidePhrases.contains(normalized) { return .hide }

        // Numeric tap: FR / EN / ES
        let tapPrefixes = [
            "appuie sur le numero ", "appuie sur numero ", "appuie sur ",
            "clique sur le numero ", "clique sur numero ", "clique sur ", "clique ",
            "touche le numero ", "touche ", "numero ",
            "tap number ", "tap on ", "tap ",
            "click number ", "click on ", "click ", "number ",
            "pulsa el numero ", "pulsa numero ", "pulsa ",
            "toca el numero ", "toca numero ", "toca "
        ]
        for prefix in tapPrefixes {
            if normalized.hasPrefix(prefix) {
                let tail = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let num = parsePositiveInt(tail) {
                    return .tap(num)
                }
            }
        }
        return nil
    }

    private static func parsePositiveInt(_ tail: String) -> Int? {
        let parts = tail.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return nil }
        if parts.count == 1 {
            if let n = Int(parts[0]), n >= 1 { return n }
            if let n = numberWords[parts[0]] { return n }
        } else if parts.count == 2 {
            // Handle "dix sept" -> 17, "dix huit" -> 18, "dix neuf" -> 19
            let joined = parts.joined()
            if let n = numberWords[joined] { return n }
        }
        return nil
    }
}

#if canImport(SwiftUI)
/// Lightweight non-interactive SwiftUI overlay displaying numbered Set-of-Mark badges (1...N).
struct SetOfMarkOverlayView: View {
    let targets: [SetOfMarkTarget]

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(targets) { target in
                    Text("\(target.index)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .overlay(Capsule().stroke(Color.yellow, lineWidth: 1.5))
                        .position(
                            x: target.centerX * geo.size.width,
                            y: target.centerY * geo.size.height
                        )
                        .accessibilityLabel("Target \(target.index)\(target.label.map { ", \($0)" } ?? "")")
                }
            }
        }
        .allowsHitTesting(false)
    }
}
#endif
