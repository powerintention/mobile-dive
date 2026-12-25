import Foundation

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

    func toPhoneMove() -> PhoneMove {
        PhoneMove.read(name, arguments, size: pixels ? (width, height) : (1000, 1000))
    }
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

    let fileURL: URL
    let backupURL: URL

    private let lock = NSLock()
    private var entries: [TrajectoryEntry] = []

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
        self.entries = Self.loadEntries(from: resolved)
    }

    func stats() -> TrajectoryStats {
        lock.withLock {
            let verified = entries.filter(.isVerifiedForReplay).count
            let hasBackup = FileManager.default.fileExists(atPath: backupURL.path)
            return TrajectoryStats(totalCount: entries.count, verifiedCount: verified, hasBackup: hasBackup)
        }
    }

    /// Looks up a verified trajectory matching the normalized utterance and current screen hash
    /// (or a screen-independent gesture). Returns the highest-confidence match, if any.
    func match(utterance: String, screenHash: String?) -> TrajectoryEntry? {
        let normalized = PhoneMove.normalize(utterance)
        guard !normalized.isEmpty, normalized.count <= Self.maxUtteranceLength else { return nil }
        return lock.withLock {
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

    /// Records the observed post-gesture delta for a model-chosen action.
    func record(
        utterance: String,
        language: String,
        screenHashBefore: String,
        action: TrajectoryAction,
        delta: DeltaResult
    ) {
        let normalized = PhoneMove.normalize(utterance)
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

    /// Clears all stored trajectories after writing a reversible backup to `trajectories.jsonl.bak`.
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
            return backedUp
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
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = [String]()
        lines.reserveCapacity(entries.count)
        for entry in entries {
            if let data = try? encoder.encode(entry), let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let payload = lines.isEmpty ? "" : lines.joined(separator: "
") + "
"
        try? Data(payload.utf8).write(to: fileURL, options: .atomic)
    }

    private static func loadEntries(from url: URL) -> [TrajectoryEntry] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var loaded = [TrajectoryEntry]()
        for line in raw.split(whereSeparator: .isNewline) {
            guard !line.isEmpty, let data = line.data(using: .utf8),
                  let entry = try? decoder.decode(TrajectoryEntry.self, from: data) else { continue }
            loaded.append(entry)
        }
        return loaded
    }
}
