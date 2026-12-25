import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// User preference for local 0-token learned trajectory replay.
enum TrajectoryChoice {
    static let enabledKey = "flight.trajectoryReplay"

    /// Enabled by default so verified local trajectories execute in 0 tokens.
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}

/// Serializable representation of a replayable gesture tool call.
struct TrajectoryAction: Codable, Sendable, Equatable {
    let name: String
    let arguments: String
    let pixels: Bool
    let width: Double
    let height: Double
    let screenIndependent: Bool

    static let replayableTools: Set<String> = [
        "tap", "press_and_hold", "scroll", "drag", "open_app", "press", "type_text",
    ]

    static func isReplayable(name: String) -> Bool {
        replayableTools.contains(name)
    }

    static func isScreenIndependent(name: String, arguments: String) -> Bool {
        switch name {
        case "open_app":
            return true
        case "press":
            guard let body = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
                  let button = body["button"] as? String else { return false }
            return ["home", "back", "search", "app_switcher"].contains(button)
        case "scroll":
            guard let body = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] else { return true }
            return body["x"] == nil && body["y"] == nil
        default:
            return false
        }
    }

    #if canImport(CoreGraphics)
    func toPhoneMove() -> PhoneMove {
        PhoneMove.read(name, arguments, size: pixels ? (width, height) : (1000, 1000))
    }

    /// Portable screen-fraction gestures for chains and named macros.
    func chainGestures() -> [ChainGesture] {
        switch toPhoneMove() {
        case .tap(let x, let y): return [ChainGesture(kind: .tap, x: x, y: y)]
        case .hold(let x, let y, let seconds): return [ChainGesture(kind: .hold, x: x, y: y, seconds: seconds)]
        case .taps(let points): return points.map { ChainGesture(kind: .tap, x: Double($0.x), y: Double($0.y)) }
        case .gestures(let list):
            return list.compactMap { gesture in
                switch gesture {
                case let .tap(x, y): return ChainGesture(kind: .tap, x: x, y: y)
                case let .hold(x, y, d): return ChainGesture(kind: .hold, x: x, y: y, seconds: d)
                case let .drag(x, y, u, v, d): return ChainGesture(kind: .drag, x: x, y: y, toX: u, toY: v, seconds: d)
                case let .text(t): return ChainGesture(kind: .text, text: t)
                case .enter: return ChainGesture(kind: .enter)
                case .erase: return ChainGesture(kind: .erase)
                case .home: return ChainGesture(kind: .home)
                case .spotlight: return ChainGesture(kind: .spotlight)
                case .switcher: return ChainGesture(kind: .switcher)
                case let .open(app): return ChainGesture(kind: .open, text: app)
                }
            }
        default: return []
        }
    }
    #endif
}

/// One local verified `state -> gesture -> result` record stored in JSONL.
struct TrajectoryEntry: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    var timestamp: String
    let utteranceNormalized: String
    let language: String
    let screenHashBefore: String
    let action: TrajectoryAction
    var deltaChanged: Bool
    var deltaScore: Double
    var verifiedSuccessCount: Int
    var failCount: Int

    var totalRuns: Int { verifiedSuccessCount + failCount }

    var successRate: Double {
        totalRuns > 0 ? Double(verifiedSuccessCount) / Double(totalRuns) : 0
    }

    /// Eligible for 0-token replay once verified at least twice with zero failures or >= 80% success rate.
    var isVerifiedForReplay: Bool {
        verifiedSuccessCount >= 2 && (failCount == 0 || successRate >= 0.8)
    }
}

/// A named multi-step chain ("Regarde-moi faire"), stored as its own JSONL line (`kind: "macro"`).
struct TrajectoryMacro: Codable, Sendable, Equatable, Identifiable {
    var kind = "macro"
    let id: UUID
    var timestamp: String
    let nameNormalized: String
    let displayName: String
    let language: String
    let screenHashBefore: String
    var steps: [ChainGesture]
    var verifiedSuccessCount: Int
    var failCount: Int

    var isVerifiedForReplay: Bool {
        ReplayPolicy.verified(successes: verifiedSuccessCount, failures: failCount)
    }

    /// Macros made only of navigation (open app, Home…) do not depend on the starting screen.
    var screenIndependent: Bool { !steps.isEmpty && steps.allSatisfy(\.navigation) }
}

/// The last successful demonstration (1 to 5 gestures) that "Regarde-moi faire <nom>" can save.
struct Demonstration: Sendable, Equatable {
    let steps: [ChainGesture]
    let screenHashBefore: String
    let language: String
    let at: Date
}

enum MacroLookup: Sendable, Equatable {
    case none
    case found(TrajectoryMacro)
    /// Several different macros answer to this name: refuse rather than guess.
    case ambiguous
    /// The journal could not be read or written: replay is suspended.
    case storageError
    /// The macro exists but is older than the freshness TTL.
    case expired
}

struct TrajectoryStats: Sendable, Equatable {
    let totalCount: Int
    let verifiedCount: Int
    let hasBackup: Bool
}

/// Sovereign 100% on-device JSONL store for verified trajectories (`Application Support/MobileDive/trajectories.jsonl`).
/// Independent of the chosen LLM provider; no data ever leaves the device.
final class TrajectoryStore: @unchecked Sendable {
    static let shared = TrajectoryStore()

    private static let maxEntries = 500
    private static let maxUtteranceLength = 160
    private static let maxMacros = 100
    /// A demonstration can be saved by name up to 10 minutes after it succeeded.
    static let demonstrationWindow: TimeInterval = 600

    let fileURL: URL
    let backupURL: URL

    private let lock = NSLock()
    private var entries: [TrajectoryEntry] = []
    private var macros: [TrajectoryMacro] = []
    /// Set when the journal could not be read or written. Replay is suspended (never fails open) until a write succeeds.
    private var storageFailed = false
    private var demonstration: Demonstration?
    /// Name armed by "Regarde-moi faire <nom>" while the owner demonstrates.
    private var armedMacro: String?
    private var armedSteps: [ChainGesture] = []
    private var armedHash = ""

    init(fileURL: URL? = nil) {
        let resolved: URL
        if let fileURL {
            resolved = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolved = base
                .appendingPathComponent("MobileDive", isDirectory: true)
                .appendingPathComponent("trajectories.jsonl")
        }
        self.fileURL = resolved
        self.backupURL = resolved.deletingPathExtension().appendingPathExtension("jsonl.bak")
        let loaded = Self.loadJournal(from: resolved)
        self.entries = loaded.entries
        self.macros = loaded.macros
        self.storageFailed = loaded.failed
    }

    /// False after a read or write error on the local journal.
    var storageOK: Bool { lock.withLock { !storageFailed } }

    func stats() -> TrajectoryStats {
        lock.withLock {
            let verified = entries.filter(\.isVerifiedForReplay).count
            let hasBackup = FileManager.default.fileExists(atPath: backupURL.path)
            return TrajectoryStats(totalCount: entries.count, verifiedCount: verified, hasBackup: hasBackup)
        }
    }

    /// Looks up a verified trajectory matching the normalized utterance and current screen hash
    /// (or a screen-independent gesture). Returns the highest-confidence match, if any.
    /// Suspended (nil) while the journal is in a storage error state.
    func match(utterance: String, screenHash: String?) -> TrajectoryEntry? {
        let normalized = VoiceText.normalize(utterance)
        guard !normalized.isEmpty, normalized.count <= Self.maxUtteranceLength else { return nil }
        return lock.withLock {
            guard !storageFailed else { return nil }
            let candidates = entries.filter { entry in
                guard entry.utteranceNormalized == normalized, entry.isVerifiedForReplay else { return false }
                if entry.action.screenIndependent { return true }
                guard let screenHash, !screenHash.isEmpty else { return false }
                return entry.screenHashBefore == screenHash
            }
            return candidates.max { lhs, rhs in
                let lhsExact = screenHash != nil && lhs.screenHashBefore == screenHash
                let rhsExact = screenHash != nil && rhs.screenHashBefore == screenHash
                if lhsExact != rhsExact { return !lhsExact && rhsExact }
                if lhs.verifiedSuccessCount != rhs.verifiedSuccessCount {
                    return lhs.verifiedSuccessCount < rhs.verifiedSuccessCount
                }
                if lhs.successRate != rhs.successRate {
                    return lhs.successRate < rhs.successRate
                }
                return lhs.timestamp < rhs.timestamp
            }
        }
    }

    /// Ambiguity check for single learned trajectories: several verified matches for the same
    /// utterance and screen that would do different things (identical-target collision).
    func learnedAmbiguity(utterance: String, screenHash: String?) -> Bool {
        let normalized = VoiceText.normalize(utterance)
        guard !normalized.isEmpty else { return false }
        return lock.withLock {
            let candidates = entries.filter { entry in
                guard entry.utteranceNormalized == normalized, entry.isVerifiedForReplay else { return false }
                if entry.action.screenIndependent { return true }
                guard let screenHash, !screenHash.isEmpty else { return false }
                return entry.screenHashBefore == screenHash
            }
            let distinct = Set(candidates.map { $0.action.name + "|" + $0.action.arguments })
            return distinct.count > 1
        }
    }

    /// Records the observed post-gesture delta for a model-chosen action.
    func record(
        utterance: String,
        language: String,
        screenHashBefore: String,
        action: TrajectoryAction,
        delta: DeltaResult
    ) {
        let normalized = VoiceText.normalize(utterance)
        guard !normalized.isEmpty,
              normalized.count <= Self.maxUtteranceLength,
              TrajectoryAction.isReplayable(name: action.name) else { return }
        guard action.screenIndependent || !screenHashBefore.isEmpty else { return }

        let nowISO = ISO8601DateFormatter().string(from: Date())
        lock.withLock {
            if let idx = entries.firstIndex(where: { existing in
                existing.utteranceNormalized == normalized
                    && existing.action.name == action.name
                    && existing.action.arguments == action.arguments
                    && (action.screenIndependent || existing.screenHashBefore == screenHashBefore)
            }) {
                entries[idx].timestamp = nowISO
                entries[idx].deltaChanged = delta.changed
                entries[idx].deltaScore = delta.changed ? max(entries[idx].deltaScore, delta.score) : delta.score
                if delta.changed {
                    entries[idx].verifiedSuccessCount += 1
                } else {
                    entries[idx].failCount += 1
                }
            } else {
                let entry = TrajectoryEntry(
                    id: UUID(),
                    timestamp: nowISO,
                    utteranceNormalized: normalized,
                    language: language,
                    screenHashBefore: screenHashBefore,
                    action: action,
                    deltaChanged: delta.changed,
                    deltaScore: delta.score,
                    verifiedSuccessCount: delta.changed ? 1 : 0,
                    failCount: delta.changed ? 0 : 1
                )
                entries.append(entry)
                if entries.count > Self.maxEntries {
                    pruneLocked()
                }
            }
            saveLocked()
        }
    }

    /// Updates a trajectory's score after a 0-token replay attempt.
    func recordReplayOutcome(id: UUID, delta: DeltaResult) {
        let nowISO = ISO8601DateFormatter().string(from: Date())
        lock.withLock {
            guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[idx].timestamp = nowISO
            entries[idx].deltaChanged = delta.changed
            entries[idx].deltaScore = delta.changed ? max(entries[idx].deltaScore, delta.score) : delta.score
            if delta.changed {
                entries[idx].verifiedSuccessCount += 1
            } else {
                entries[idx].failCount += 1
            }
            saveLocked()
        }
    }

    /// Clears all stored trajectories and macros after writing a reversible backup to `trajectories.jsonl.bak`.
    @discardableResult
    func clearWithBackup() -> Bool {
        lock.withLock {
            var backedUp = false
            let fm = FileManager.default
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: backupURL.path) {
                    try? fm.removeItem(at: backupURL)
                }
                if (try? fm.copyItem(at: fileURL, to: backupURL)) != nil {
                    backedUp = true
                }
                try? fm.removeItem(at: fileURL)
            }
            entries.removeAll()
            macros.removeAll()
            return backedUp
        }
    }

    /// Puts back the reversible `.bak` copy written by `clearWithBackup()`.
    @discardableResult
    func restoreBackup() -> Bool {
        lock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: backupURL.path),
                  let raw = try? String(contentsOf: backupURL, encoding: .utf8) else { return false }
            let restored = Self.loadJournal(from: backupURL)
            guard !restored.failed else { storageFailed = true; return false }
            do {
                try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(raw.utf8).write(to: fileURL, options: .atomic)
            } catch {
                storageFailed = true
                return false
            }
            entries = restored.entries
            macros = restored.macros
            storageFailed = false
            return true
        }
    }

    // MARK: Named macros & demonstrations

    var macroCount: Int { lock.withLock { macros.count } }

    func macroNames() -> [String] { lock.withLock { macros.map(\.displayName) } }

    var armedMacroName: String? { lock.withLock { armedMacro } }

    var armedStepCount: Int { lock.withLock { armedSteps.count } }

    /// Keeps the last successful demonstration (bounded to 1...5 gestures).
    func rememberDemonstration(_ steps: [ChainGesture], screenHashBefore: String, language: String, at: Date = Date()) {
        guard ReplayChain.stepRange.contains(steps.count), steps.allSatisfy(\.valid) else { return }
        lock.withLock {
            demonstration = Demonstration(steps: steps, screenHashBefore: screenHashBefore, language: language, at: at)
        }
    }

    func lastDemonstration() -> Demonstration? { lock.withLock { demonstration } }

    /// "Regarde-moi faire <nom>": saves the recent demonstration right away when there is one
    /// (younger than 10 minutes), otherwise arms recording of the next demonstrated gestures.
    /// Returns the saved macro, or nil when recording is armed.
    @discardableResult
    func beginTeaching(_ name: String, language: String, now: Date = Date()) -> TrajectoryMacro? {
        let normalized = VoiceText.normalize(name)
        let key = normalized.isEmpty ? "macro" : normalized
        return lock.withLock {
            if let demo = demonstration, (0...Self.demonstrationWindow).contains(now.timeIntervalSince(demo.at)) {
                armedMacro = nil; armedSteps = []; armedHash = ""
                return saveMacroLocked(key, display: key, language: language, steps: demo.steps, hash: demo.screenHashBefore, now: now)
            }
            armedMacro = key
            armedSteps = []
            armedHash = ""
            return nil
        }
    }

    /// Adds gestures demonstrated while recording is armed (bounded to 5).
    func appendDemonstrated(_ steps: [ChainGesture], screenHashBefore: String) {
        lock.withLock {
            guard armedMacro != nil else { return }
            if armedSteps.isEmpty { armedHash = screenHashBefore }
            for step in steps where armedSteps.count < ReplayChain.stepRange.upperBound { armedSteps.append(step) }
        }
    }

    /// "C'est bon": saves the armed demonstration. Nil if nothing was demonstrated or nothing was armed.
    @discardableResult
    func finishTeaching(language: String, now: Date = Date()) -> TrajectoryMacro? {
        lock.withLock {
            guard let name = armedMacro else { return nil }
            defer { armedMacro = nil; armedSteps = []; armedHash = "" }
            guard !armedSteps.isEmpty else { return nil }
            return saveMacroLocked(name, display: name, language: language, steps: armedSteps, hash: armedHash, now: now)
        }
    }

    func cancelTeaching() {
        lock.withLock { armedMacro = nil; armedSteps = []; armedHash = "" }
    }

    /// Saves a macro directly. Replaces a macro with the same name.
    @discardableResult
    func saveMacro(name: String, language: String, steps: [ChainGesture], screenHashBefore: String, now: Date = Date()) -> TrajectoryMacro? {
        let normalized = VoiceText.normalize(name)
        guard !normalized.isEmpty else { return nil }
        return lock.withLock {
            saveMacroLocked(normalized, display: name, language: language, steps: steps, hash: screenHashBefore, now: now)
        }
    }

    private func saveMacroLocked(_ normalized: String, display: String, language: String, steps: [ChainGesture], hash: String, now: Date) -> TrajectoryMacro? {
        guard ReplayChain.stepRange.contains(steps.count), steps.allSatisfy(\.valid) else { return nil }
        let stamp = ISO8601DateFormatter().string(from: now)
        let macro: TrajectoryMacro
        if let idx = macros.firstIndex(where: { $0.nameNormalized == normalized && $0.screenHashBefore == hash }) {
            macros[idx].steps = steps
            macros[idx].timestamp = stamp
            macros[idx].verifiedSuccessCount = 2
            macros[idx].failCount = 0
            macro = macros[idx]
        } else {
            // A macro demonstrated and named by the owner is trusted: it starts verified.
            macro = TrajectoryMacro(id: UUID(), timestamp: stamp, nameNormalized: normalized, displayName: display,
                                    language: language, screenHashBefore: hash, steps: steps, verifiedSuccessCount: 2, failCount: 0)
            macros.append(macro)
            if macros.count > Self.maxMacros { macros.removeFirst(macros.count - Self.maxMacros) }
        }
        saveLocked()
        return storageFailed ? nil : macro
    }

    @discardableResult
    func forgetMacro(name: String) -> Bool {
        let normalized = VoiceText.normalize(name)
        return lock.withLock {
            let before = macros.count
            macros.removeAll { $0.nameNormalized == normalized }
            guard macros.count != before else { return false }
            saveLocked()
            return true
        }
    }

    /// Finds a macro by spoken name. Screen-dependent macros need the same starting screen;
    /// ambiguity, expiry and storage errors refuse (never fail open).
    func lookupMacro(name: String, screenHash: String?, now: Date = Date(), ttl: TimeInterval = ReplayPolicy.ttl) -> MacroLookup {
        let normalized = VoiceText.normalize(name)
        guard !normalized.isEmpty else { return .none }
        return lock.withLock {
            guard !storageFailed else { return .storageError }
            let named = macros.filter { $0.nameNormalized == normalized }
            guard !named.isEmpty else { return .none }
            let candidates = named.filter { macro in
                if macro.screenIndependent || macro.screenHashBefore.isEmpty { return true }
                guard let screenHash, !screenHash.isEmpty else { return false }
                return macro.screenHashBefore == screenHash
            }
            guard !candidates.isEmpty else { return .none }
            let distinct = Set(candidates.map(\.steps))
            if distinct.count > 1 { return .ambiguous }
            guard let macro = candidates.max(by: { $0.timestamp < $1.timestamp }) else { return .none }
            guard macro.isVerifiedForReplay else { return .none }
            guard let at = ReplayPolicy.parseISO(macro.timestamp), ReplayPolicy.fresh(at, now: now, ttl: ttl) else { return .expired }
            return .found(macro)
        }
    }

    /// Updates a macro after a replay attempt (same 2-success / 0.8 rule as single trajectories).
    func recordMacroOutcome(id: UUID, success: Bool, now: Date = Date()) {
        lock.withLock {
            guard let idx = macros.firstIndex(where: { $0.id == id }) else { return }
            if success { macros[idx].verifiedSuccessCount += 1 } else { macros[idx].failCount += 1 }
            if success { macros[idx].timestamp = ISO8601DateFormatter().string(from: now) }
            saveLocked()
        }
    }

    // MARK: Persistence

    private func pruneLocked() {
        entries.sort { lhs, rhs in
            if lhs.isVerifiedForReplay != rhs.isVerifiedForReplay {
                return lhs.isVerifiedForReplay && !rhs.isVerifiedForReplay
            }
            if lhs.verifiedSuccessCount != rhs.verifiedSuccessCount {
                return lhs.verifiedSuccessCount > rhs.verifiedSuccessCount
            }
            return lhs.timestamp > rhs.timestamp
        }
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
    }

    private func saveLocked() {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = [String]()
        lines.reserveCapacity(entries.count + macros.count)
        for entry in entries {
            if let data = try? encoder.encode(entry), let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        for macro in macros {
            if let data = try? encoder.encode(macro), let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let payload = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(payload.utf8).write(to: fileURL, options: .atomic)
            storageFailed = false
        } catch {
            storageFailed = true
        }
    }

    private struct JournalLine: Decodable { let kind: String? }

    private static func loadJournal(from url: URL) -> (entries: [TrajectoryEntry], macros: [TrajectoryMacro], failed: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], [], false) }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return ([], [], true) }
        let decoder = JSONDecoder()
        var entries = [TrajectoryEntry]()
        var macros = [TrajectoryMacro]()
        for line in raw.split(whereSeparator: \.isNewline) {
            guard !line.isEmpty, let data = String(line).data(using: .utf8) else { continue }
            if let probe = try? decoder.decode(JournalLine.self, from: data), probe.kind == "macro" {
                if let macro = try? decoder.decode(TrajectoryMacro.self, from: data) { macros.append(macro) }
                continue
            }
            if let entry = try? decoder.decode(TrajectoryEntry.self, from: data) { entries.append(entry) }
        }
        return (entries, macros, false)
    }
}

#if canImport(CoreGraphics)
extension ChainGesture {
    /// Back to a device gesture. Fractions are already screen-independent, so the same
    /// fraction lands on the same relative spot whatever the current surface size.
    func deviceGesture() -> Gesture? {
        guard valid else { return nil }
        switch kind {
        case .tap: return .tap(x ?? 0, y ?? 0)
        case .hold: return .hold(x ?? 0, y ?? 0, min(max(seconds ?? Gesture.press, Gesture.minHold), Gesture.maxHold))
        case .drag: return .drag(x ?? 0, y ?? 0, toX ?? 0, toY ?? 0, min(max(seconds ?? 0.3, Gesture.minDrag), Gesture.maxDrag))
        case .text: return .text(text ?? "")
        case .enter: return .enter
        case .erase: return .erase
        case .home: return .home
        case .spotlight: return .spotlight
        case .switcher: return .switcher
        case .open: return .open(text ?? "")
        }
    }

    /// Last-instant check: the fraction maps onto the surface observed right now.
    func fitsCurrentSurface(_ size: SurfaceSize) -> Bool {
        guard needsPoint else { return true }
        guard point(on: size) != nil else { return false }
        return kind != .drag || endPoint(on: size) != nil
    }
}
#endif
