import Foundation

// MARK: - Master PILOES MVP threshold & settings

enum MasterChoice {
    static let thresholdKey = "flight.masterThreshold"
    static let defaultThreshold: Double = 0.60
    static let minThreshold: Double = 0.50
    static let maxThreshold: Double = 0.95
    static let strictThreshold: Double = 0.90

    static var threshold: Double {
        let raw = UserDefaults.standard.object(forKey: thresholdKey) as? Double ?? defaultThreshold
        guard raw.isFinite else { return defaultThreshold }
        return min(maxThreshold, max(minThreshold, raw))
    }

    static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return defaultThreshold }
        return min(maxThreshold, max(minThreshold, value))
    }
}

// MARK: - Capabilities & hierarchical PILOES mission payload

enum MasterCapability: String, Codable, Sendable, CaseIterable, Hashable {
    case tap
    case scroll
    case type
    case openApp
    case runShortcut
    case runAShell
    case readScreen

    /// Default device-local allowlist when no narrower mission scope is set.
    static let defaultDeviceAllowed: Set<MasterCapability> = [
        .tap, .scroll, .type, .openApp, .runShortcut, .runAShell, .readScreen
    ]
}

struct MasterMissionPayload: Codable, Sendable, Equatable {
    let missionId: String
    let attemptId: String
    /// Hierarchical PILOES path, e.g. ["PILOES", "SEMES FAMILY HOME", "Budget"].
    let piloesPath: [String]
    let intention: String
    let targetApp: String?
    let allowedCapabilities: [MasterCapability]
    /// External payloads may NEVER disable SafetyGate; any true value is rejected.
    var disableSafetyGate: Bool? = nil
    /// External payloads may NEVER escalate permissions; any non-empty list is rejected.
    var requestedExtraPermissions: [String]? = nil
    /// Relevance score of the Master's proposed next Intention (0.0...1.0).
    let masterIntentionScore: Double
    /// Independent local GGUF / replay confidence for the next gesture (0.0...1.0).
    let gestureConfidence: Double
}

enum MissionValidationError: Error, Sendable, Equatable {
    case emptyMissionId
    case emptyAttemptId
    case emptyPiloesPath
    case emptyIntention
    case safetyGateBypassAttempted
    case permissionEscalationAttempted([String])
    case scoreOutOfRange
}

enum MissionDecision: Sendable, Equatable {
    case autoExecute
    case askHuman(reason: String)
    case rejected(MissionValidationError)
}

// MARK: - Dual-score confidence gate

/// Strictly separates local gesture confidence from Master Intention relevance.
/// A high gesture confidence never compensates for a low Master Intention score, and vice versa.
enum DualScoreGate {
    static let defaultGestureThreshold: Double = 0.60

    static func validate(
        _ payload: MasterMissionPayload,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed
    ) -> Result<Void, MissionValidationError> {
        if payload.missionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.emptyMissionId)
        }
        if payload.attemptId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.emptyAttemptId)
        }
        let cleanPath = payload.piloesPath.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleanPath.isEmpty {
            return .failure(.emptyPiloesPath)
        }
        if payload.intention.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.emptyIntention)
        }
        if payload.disableSafetyGate == true {
            return .failure(.safetyGateBypassAttempted)
        }
        let extra = (payload.requestedExtraPermissions ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !extra.isEmpty {
            return .failure(.permissionEscalationAttempted(extra))
        }
        let unauthorized = payload.allowedCapabilities.filter { !deviceAllowed.contains($0) }.map(\.rawValue)
        if !unauthorized.isEmpty {
            return .failure(.permissionEscalationAttempted(unauthorized))
        }
        guard payload.masterIntentionScore.isFinite,
              payload.gestureConfidence.isFinite,
              (0.0...1.0).contains(payload.masterIntentionScore),
              (0.0...1.0).contains(payload.gestureConfidence) else {
            return .failure(.scoreOutOfRange)
        }
        return .success(())
    }

    static func evaluate(
        _ payload: MasterMissionPayload,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed,
        masterThreshold: Double = MasterChoice.defaultThreshold,
        gestureThreshold: Double = defaultGestureThreshold,
        demoted: Bool = false
    ) -> MissionDecision {
        if case .failure(let error) = validate(payload, deviceAllowed: deviceAllowed) {
            return .rejected(error)
        }
        if demoted {
            return .askHuman(reason: "demoted-by-human-negative-vote")
        }
        let mFloor = MasterChoice.clamp(masterThreshold)
        let gFloor = min(1.0, max(0.0, gestureThreshold))
        if payload.masterIntentionScore < mFloor {
            return .askHuman(reason: String(format: "master-intention-below-threshold(%.2f<%.2f)", payload.masterIntentionScore, mFloor))
        }
        if payload.gestureConfidence < gFloor {
            return .askHuman(reason: String(format: "gesture-confidence-below-threshold(%.2f<%.2f)", payload.gestureConfidence, gFloor))
        }
        return .autoExecute
    }
}


// MARK: - Attributed quick votes (latest real mission attempt awaiting Oui / Non)

/// A real mission attempt that can receive an attributed human Oui / Non vote.
struct PendingMissionAttempt: Sendable, Equatable {
    let missionId: String
    let attemptId: String
    let piloesPath: [String]
    let intention: String
    let masterIntentionScore: Double
    let gestureConfidence: Double
    let recordedAt: Date
}

enum VoteAttributionResult: Sendable, Equatable {
    case recorded(PendingMissionAttempt)
    case noPendingAttempt
    case alreadyVoted
    /// The supplied missionId was empty, generic or synthetic, so nothing was written.
    case rejectedUnattributed
}

enum MissionAttribution {
    /// Empty or generic/synthetic identifiers that never identify a real Master mission.
    static func isUnattributed(_ raw: String) -> Bool {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if id.isEmpty { return true }
        let exact: Set<String> = ["unknown", "none", "null", "nil", "quick", "voice", "manual", "settings", "generic", "synthetic"]
        if exact.contains(id) { return true }
        let prefixes = ["quick-", "voice-", "manual-", "settings-", "generic-", "synthetic-", "unknown-"]
        return prefixes.contains { id.hasPrefix($0) }
    }
}

// MARK: - Sovereign local feedback loop & Master mission report

struct MasterFeedbackEvent: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let timestamp: String
    let missionId: String
    let attemptId: String
    let piloesPath: [String]
    let intention: String
    /// Automatic execution signals (strictly separate from human confirmation).
    let textDetected: Bool?
    let executionSucceeded: Bool?
    /// Human Oui/Non confirmation vote (nil for automatic events).
    let userConfirmedIntention: Bool?
    let masterIntentionScore: Double
    let gestureConfidence: Double
}

struct MasterMissionReport: Codable, Sendable, Equatable {
    let missionId: String
    let attemptId: String
    let piloesPath: [String]
    let actTime: Double
    let engine: String
    let gesturesCount: Int
    let llmCallsCount: Int
    let outcome: String
    let timestamp: String
}

struct MasterFeedbackStats: Sendable, Equatable {
    let totalEvents: Int
    let autoSuccessCount: Int
    let humanYesCount: Int
    let humanNoCount: Int
    let demotedMissionCount: Int
    let hasBackup: Bool
}

/// Sovereign 100% on-device JSONL feedback store (`Application Support/MobileDive/master_feedback.jsonl`).
/// Separates automatic execution feedback from human Oui/Non votes, deduplicates votes per
/// (missionId, attemptId), and immediately demotes suggestions after a negative human vote.
final class MasterFeedbackStore: @unchecked Sendable {
    static let shared = MasterFeedbackStore()

    private let lock = NSLock()
    private let fileURL: URL
    private let backupURL: URL
    private var events: [MasterFeedbackEvent] = []
    private var reports: [MasterMissionReport] = []
    private var votedKeys: Set<String> = []
    private var demotedMissionIds: Set<String> = []
    private var demotedIntentions: Set<String> = []
    private var storageHealthy = true
    /// Real mission attempts registered locally, oldest first (rebuilt from automatic events on load).
    private var attempts: [PendingMissionAttempt] = []

    init(fileURL: URL? = nil) {
        let resolved: URL
        if let fileURL {
            resolved = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolved = support.appendingPathComponent("MobileDive", isDirectory: true)
                .appendingPathComponent("master_feedback.jsonl")
        }
        self.fileURL = resolved
        self.backupURL = resolved.appendingPathExtension("bak")
        loadFromDisk()
    }

    var storageOK: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storageHealthy
    }

    /// Records automatic execution feedback (delta / text detection). Never sets userConfirmedIntention
    /// and never inflates a Master Intention score.
    @discardableResult
    func recordAutomaticFeedback(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        textDetected: Bool,
        executionSucceeded: Bool,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        now: Date = Date()
    ) -> MasterFeedbackEvent {
        let event = MasterFeedbackEvent(
            id: UUID(),
            timestamp: ISO8601DateFormatter().string(from: now),
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            textDetected: textDetected,
            executionSucceeded: executionSucceeded,
            userConfirmedIntention: nil,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence
        )
        lock.lock()
        events.append(event)
        appendLineLocked(event)
        registerAttemptLocked(
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            recordedAt: now
        )
        lock.unlock()
        return event
    }

    /// Records an automatic mission outcome and marks that real attempt as awaiting a human Oui / Non vote.
    @discardableResult
    func recordAutomaticOutcome(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        textDetected: Bool,
        executionSucceeded: Bool,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        now: Date = Date()
    ) -> MasterFeedbackEvent {
        recordAutomaticFeedback(
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            textDetected: textDetected,
            executionSucceeded: executionSucceeded,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            now: now
        )
    }

    /// Registers an active real mission attempt so later quick Oui / Non votes can be attributed to it.
    /// Returns nil (and registers nothing) for empty, generic or synthetic identifiers.
    @discardableResult
    func registerMissionAttempt(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        now: Date = Date()
    ) -> PendingMissionAttempt? {
        lock.lock()
        defer { lock.unlock() }
        return registerAttemptLocked(
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            recordedAt: now
        )
    }

    /// Latest registered real mission attempt that has not yet received a human vote.
    func latestPendingAttempt() -> PendingMissionAttempt? {
        lock.lock()
        defer { lock.unlock() }
        return latestPendingAttemptLocked()
    }

    /// Attributes a quick human Oui / Non vote to the latest unvoted real mission attempt.
    /// Never fabricates an identifier: returns .noPendingAttempt when nothing real is awaiting a vote.
    func recordHumanVoteForLatestAttempt(confirmed: Bool, now: Date = Date()) -> VoteAttributionResult {
        lock.lock()
        defer { lock.unlock() }
        guard let pending = latestPendingAttemptLocked() else { return .noPendingAttempt }
        guard recordHumanVoteLocked(
            missionId: pending.missionId,
            attemptId: pending.attemptId,
            piloesPath: pending.piloesPath,
            intention: pending.intention,
            confirmed: confirmed,
            masterIntentionScore: pending.masterIntentionScore,
            gestureConfidence: pending.gestureConfidence,
            now: now
        ) else {
            return .alreadyVoted
        }
        return .recorded(pending)
    }

    /// Attributes a human vote to an explicitly named mission, using its latest matching attempt when known.
    /// Generic/synthetic missionIds are rejected and never written.
    func recordHumanVoteForMission(
        missionId: String,
        confirmed: Bool,
        note: String? = nil,
        now: Date = Date()
    ) -> VoteAttributionResult {
        let clean = missionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if MissionAttribution.isUnattributed(clean) { return .rejectedUnattributed }
        lock.lock()
        defer { lock.unlock() }
        let matching = attempts.reversed().filter { $0.missionId == clean }
        if let unvoted = matching.first(where: { !votedKeys.contains(Self.voteKey(missionId: $0.missionId, attemptId: $0.attemptId)) }) {
            guard recordHumanVoteLocked(
                missionId: unvoted.missionId,
                attemptId: unvoted.attemptId,
                piloesPath: unvoted.piloesPath,
                intention: unvoted.intention,
                confirmed: confirmed,
                masterIntentionScore: unvoted.masterIntentionScore,
                gestureConfidence: unvoted.gestureConfidence,
                now: now
            ) else {
                return .alreadyVoted
            }
            return .recorded(unvoted)
        }
        if !matching.isEmpty { return .alreadyVoted }
        // Explicit, real missionId with no locally registered attempt: attribute directly to that mission.
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicit = PendingMissionAttempt(
            missionId: clean,
            attemptId: "explicit-1",
            piloesPath: [],
            intention: cleanNote.isEmpty ? clean : cleanNote,
            masterIntentionScore: MasterChoice.threshold,
            gestureConfidence: 1.0,
            recordedAt: now
        )
        guard recordHumanVoteLocked(
            missionId: explicit.missionId,
            attemptId: explicit.attemptId,
            piloesPath: explicit.piloesPath,
            intention: explicit.intention,
            confirmed: confirmed,
            masterIntentionScore: explicit.masterIntentionScore,
            gestureConfidence: explicit.gestureConfidence,
            now: now
        ) else {
            return .alreadyVoted
        }
        return .recorded(explicit)
    }

    /// Records a human Oui/Non confirmation vote, deduplicated per (missionId, attemptId).
    /// Returns false if this (missionId, attemptId) already received a human vote.
    @discardableResult
    func recordHumanVote(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        confirmed: Bool,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        now: Date = Date()
    ) -> Bool {
        // Never write an attributed Master vote for an empty, generic or synthetic identifier.
        if MissionAttribution.isUnattributed(missionId) || attemptId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return recordHumanVoteLocked(
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            confirmed: confirmed,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            now: now
        )
    }

    /// Caller must hold lock.
    private func recordHumanVoteLocked(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        confirmed: Bool,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        now: Date
    ) -> Bool {
        if MissionAttribution.isUnattributed(missionId) || attemptId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        let key = Self.voteKey(missionId: missionId, attemptId: attemptId)
        if votedKeys.contains(key) {
            return false
        }
        let event = MasterFeedbackEvent(
            id: UUID(),
            timestamp: ISO8601DateFormatter().string(from: now),
            missionId: missionId,
            attemptId: attemptId,
            piloesPath: piloesPath,
            intention: intention,
            textDetected: nil,
            executionSucceeded: nil,
            userConfirmedIntention: confirmed,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence
        )
        votedKeys.insert(key)
        events.append(event)
        if !confirmed {
            demotedMissionIds.insert(missionId)
            let sig = Self.intentionSignature(piloesPath: piloesPath, intention: intention)
            if !sig.isEmpty { demotedIntentions.insert(sig) }
        }
        appendLineLocked(event)
        return true
    }

    func isDemoted(missionId: String, piloesPath: [String] = [], intention: String = "") -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if demotedMissionIds.contains(missionId) { return true }
        let sig = Self.intentionSignature(piloesPath: piloesPath, intention: intention)
        return !sig.isEmpty && demotedIntentions.contains(sig)
    }

    /// Effective Master Intention score after applying human votes.
    /// Automatic execution successes NEVER increase this score.
    /// A single negative human vote immediately drops it to 0.0.
    func effectiveMasterScore(
        baseScore: Double,
        missionId: String,
        piloesPath: [String],
        intention: String
    ) -> Double {
        let clampedBase = min(1.0, max(0.0, baseScore.isFinite ? baseScore : 0.0))
        lock.lock()
        defer { lock.unlock() }
        let sig = Self.intentionSignature(piloesPath: piloesPath, intention: intention)
        if demotedMissionIds.contains(missionId) || (!sig.isEmpty && demotedIntentions.contains(sig)) {
            return 0.0
        }
        // Count unique positive human votes only (never automatic successes).
        let humanYes = events.filter { ev in
            ev.userConfirmedIntention == true &&
            (ev.missionId == missionId || (!sig.isEmpty && Self.intentionSignature(piloesPath: ev.piloesPath, intention: ev.intention) == sig))
        }.count
        let humanBoost = min(0.10, Double(humanYes) * 0.02)
        return min(1.0, clampedBase + humanBoost)
    }

    func evaluateWithHistory(
        _ payload: MasterMissionPayload,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed,
        masterThreshold: Double = MasterChoice.threshold,
        gestureThreshold: Double = DualScoreGate.defaultGestureThreshold
    ) -> MissionDecision {
        let demoted = isDemoted(missionId: payload.missionId, piloesPath: payload.piloesPath, intention: payload.intention)
        return DualScoreGate.evaluate(
            payload,
            deviceAllowed: deviceAllowed,
            masterThreshold: masterThreshold,
            gestureThreshold: gestureThreshold,
            demoted: demoted
        )
    }

    func recordReport(_ report: MasterMissionReport) {
        lock.lock()
        reports.append(report)
        lock.unlock()
    }

    func exportReportsJSONL(_ customReports: [MasterMissionReport]? = nil) -> String {
        let source: [MasterMissionReport]
        if let customReports {
            source = customReports
        } else {
            lock.lock()
            source = reports
            lock.unlock()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return source.compactMap { report in
            guard let data = try? encoder.encode(report) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n")
    }

    func stats() -> MasterFeedbackStats {
        lock.lock()
        defer { lock.unlock() }
        let autoSuccess = events.filter { $0.executionSucceeded == true && $0.userConfirmedIntention == nil }.count
        let humanYes = events.filter { $0.userConfirmedIntention == true }.count
        let humanNo = events.filter { $0.userConfirmedIntention == false }.count
        let hasBackup = FileManager.default.fileExists(atPath: backupURL.path)
        return MasterFeedbackStats(
            totalEvents: events.count,
            autoSuccessCount: autoSuccess,
            humanYesCount: humanYes,
            humanNoCount: humanNo,
            demotedMissionCount: demotedMissionIds.count,
            hasBackup: hasBackup
        )
    }

    @discardableResult
    func clearWithBackup() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var backedUp = false
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: backupURL)
            do {
                try fm.moveItem(at: fileURL, to: backupURL)
                backedUp = true
            } catch {
                storageHealthy = false
            }
        }
        events.removeAll()
        reports.removeAll()
        votedKeys.removeAll()
        demotedMissionIds.removeAll()
        demotedIntentions.removeAll()
        attempts.removeAll()
        return backedUp
    }

    // MARK: Private helpers

    private static func voteKey(missionId: String, attemptId: String) -> String {
        "\(missionId)|\(attemptId)"
    }

    private static func intentionSignature(piloesPath: [String], intention: String) -> String {
        let p = piloesPath.map { VoiceText.normalize($0) }.filter { !$0.isEmpty }.joined(separator: "/")
        let i = VoiceText.normalize(intention)
        if p.isEmpty && i.isEmpty { return "" }
        return "\(p)::\(i)"
    }

    /// Caller must hold lock (or be inside init). Returns nil for unattributable identifiers.
    @discardableResult
    private func registerAttemptLocked(
        missionId: String,
        attemptId: String,
        piloesPath: [String],
        intention: String,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        recordedAt: Date
    ) -> PendingMissionAttempt? {
        let cleanMission = missionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAttempt = attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
        if MissionAttribution.isUnattributed(cleanMission) || cleanAttempt.isEmpty { return nil }
        let attempt = PendingMissionAttempt(
            missionId: cleanMission,
            attemptId: cleanAttempt,
            piloesPath: piloesPath,
            intention: intention,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            recordedAt: recordedAt
        )
        attempts.removeAll { $0.missionId == cleanMission && $0.attemptId == cleanAttempt }
        attempts.append(attempt)
        return attempt
    }

    /// Caller must hold lock.
    private func latestPendingAttemptLocked() -> PendingMissionAttempt? {
        attempts.reversed().first { attempt in
            !votedKeys.contains(Self.voteKey(missionId: attempt.missionId, attemptId: attempt.attemptId))
        }
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        guard let data = try? Data(contentsOf: fileURL),
              let content = String(data: data, encoding: .utf8) else {
            storageHealthy = false
            return
        }
        let decoder = JSONDecoder()
        for line in content.split(whereSeparator: \.isNewline) {
            guard let lineData = String(line).data(using: .utf8),
                  let ev = try? decoder.decode(MasterFeedbackEvent.self, from: lineData) else { continue }
            events.append(ev)
            if ev.userConfirmedIntention == nil {
                let recordedAt = ISO8601DateFormatter().date(from: ev.timestamp) ?? Date(timeIntervalSince1970: 0)
                registerAttemptLocked(
                    missionId: ev.missionId,
                    attemptId: ev.attemptId,
                    piloesPath: ev.piloesPath,
                    intention: ev.intention,
                    masterIntentionScore: ev.masterIntentionScore,
                    gestureConfidence: ev.gestureConfidence,
                    recordedAt: recordedAt
                )
            }
            if let confirmed = ev.userConfirmedIntention {
                votedKeys.insert(Self.voteKey(missionId: ev.missionId, attemptId: ev.attemptId))
                if !confirmed {
                    demotedMissionIds.insert(ev.missionId)
                    let sig = Self.intentionSignature(piloesPath: ev.piloesPath, intention: ev.intention)
                    if !sig.isEmpty { demotedIntentions.insert(sig) }
                }
            }
        }
    }

    private func appendLineLocked(_ event: MasterFeedbackEvent) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(event)
            guard var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            let lineData = Data(line.utf8)
            if fm.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            } else {
                try lineData.write(to: fileURL, options: .atomic)
            }
            storageHealthy = true
        } catch {
            storageHealthy = false
        }
    }
}
