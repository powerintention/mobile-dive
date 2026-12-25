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
    /// Every (missionId, attemptId) ever registered, executed or recorded (rebuilt from disk on load).
    /// Used to refuse replaying an imported trial under an attemptId that was already used.
    private var usedAttemptKeys: Set<String> = []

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
        executionSucceeded: Bool?,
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
        executionSucceeded: Bool?,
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
        let m = report.missionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = report.attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty, !a.isEmpty { usedAttemptKeys.insert(Self.voteKey(missionId: m, attemptId: a)) }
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
        usedAttemptKeys.removeAll()
        reportLines.removeAll()
        reportLinesLoaded = true
        try? FileManager.default.removeItem(at: reportLinesURL)
        return backedUp
    }


    // MARK: Mission reports (persisted next to master_feedback.jsonl)

    private var reportLines: [String] = []
    private var reportLinesLoaded = false

    private var reportLinesURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("master_reports.jsonl")
    }

    /// Stores a mission report together with its attributed export line. Returns the JSON line.
    @discardableResult
    func recordMissionReport(
        _ report: MasterMissionReport,
        intention: String,
        decision: String,
        masterIntentionScore: Double,
        gestureConfidence: Double,
        findTarget: String? = nil,
        launchState: String? = nil,
        executionSucceeded: Bool? = nil
    ) -> String {
        let mission: MasterMissionReportLine.FindMission? = findTarget.map {
            MasterMissionReportLine.FindMission(schema: "piloes.find.v1", id: report.missionId, path: report.piloesPath, target: $0)
        }
        let line = MasterMissionReportLine(
            schema: "piloes.master.report.v1",
            kind: "mission-report",
            missionId: report.missionId,
            attemptId: report.attemptId,
            piloesPath: report.piloesPath,
            intention: intention,
            actTime: report.actTime,
            engine: report.engine,
            gesturesCount: report.gesturesCount,
            llmCallsCount: report.llmCallsCount,
            outcome: report.outcome,
            decision: decision,
            masterIntentionScore: masterIntentionScore,
            gestureConfidence: gestureConfidence,
            timestamp: report.timestamp,
            mission: mission,
            launchState: launchState,
            executionSucceeded: executionSucceeded
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = (try? encoder.encode(line)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        lock.lock()
        defer { lock.unlock() }
        loadReportLinesLocked()
        reports.append(report)
        let reportMission = report.missionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let reportAttempt = report.attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reportMission.isEmpty, !reportAttempt.isEmpty {
            usedAttemptKeys.insert(Self.voteKey(missionId: reportMission, attemptId: reportAttempt))
        }
        guard !text.isEmpty else { return text }
        reportLines.append(text)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: reportLinesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data((text + "\n").utf8)
            if fm.fileExists(atPath: reportLinesURL.path) {
                let handle = try FileHandle(forWritingTo: reportLinesURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: reportLinesURL, options: .atomic)
            }
        } catch {
            storageHealthy = false
        }
        return text
    }

    /// Caller must hold lock.
    private func loadReportLinesLocked() {
        guard !reportLinesLoaded else { return }
        reportLinesLoaded = true
        guard let data = try? Data(contentsOf: reportLinesURL), let content = String(data: data, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        for line in content.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let lineData = text.data(using: .utf8),
                  let decoded = try? decoder.decode(MasterMissionReportLine.self, from: lineData) else { continue }
            reportLines.append(text)
            let lineMission = decoded.missionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let lineAttempt = decoded.attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lineMission.isEmpty, !lineAttempt.isEmpty {
                usedAttemptKeys.insert(Self.voteKey(missionId: lineMission, attemptId: lineAttempt))
            }
        }
    }

    /// Sovereign JSONL for the Master: every automatic outcome, every human Oui / Non vote
    /// (as stored in master_feedback.jsonl) followed by the mission report lines.
    func exportReportJSONL() -> String {
        lock.lock()
        defer { lock.unlock() }
        loadReportLinesLocked()
        var lines: [String] = []
        if let data = try? Data(contentsOf: fileURL), let content = String(data: data, encoding: .utf8) {
            lines += content.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            lines += events.compactMap { event in
                (try? encoder.encode(event)).flatMap { String(data: $0, encoding: .utf8) }
            }
        }
        lines += reportLines
        // Reports recorded through the older in-memory API and not already exported as lines.
        let exportedAttempts = Set(reportLines.compactMap { line -> String? in
            guard let data = line.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(MasterMissionReportLine.self, from: data) else { return nil }
            return decoded.missionId + "|" + decoded.attemptId
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for report in reports where !exportedAttempts.contains(report.missionId + "|" + report.attemptId) {
            if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                lines.append(text)
            }
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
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
        usedAttemptKeys.insert(Self.voteKey(missionId: cleanMission, attemptId: cleanAttempt))
        return attempt
    }

    /// True when this exact (missionId, attemptId) was already registered, executed or recorded.
    func hasUsedAttempt(missionId: String, attemptId: String) -> Bool {
        let cleanMission = missionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAttempt = attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMission.isEmpty, !cleanAttempt.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        loadReportLinesLocked()
        return usedAttemptKeys.contains(Self.voteKey(missionId: cleanMission, attemptId: cleanAttempt))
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
            let loadedMission = ev.missionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let loadedAttempt = ev.attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !loadedMission.isEmpty, !loadedAttempt.isEmpty {
                usedAttemptKeys.insert(Self.voteKey(missionId: loadedMission, attemptId: loadedAttempt))
            }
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

// MARK: - M5 Master JSON mission import (native M5 JSON + PILOES-Missions-36/37 exports)

/// One imported mission plus its DualScoreGate decision (auto-execute, ask the human, or rejected).
struct ImportedMasterMission: Sendable, Equatable {
    let payload: MasterMissionPayload
    let decision: MissionDecision
    /// Source schema when the file declared one (e.g. "piloes.find.v1").
    let sourceSchema: String?
    /// True when the file carried no Master Intention score, so the MVP floor 0.60 was assumed.
    let assumedMasterScore: Bool
    /// True when the imported JSON carried an explicit attemptId (e.g. an M5-<attemptId>.json trial
    /// exported by PILOES-Missions-37). False when a provisional "import-…" id was minted at import.
    var attemptIdSupplied: Bool = false
}

enum MasterMissionImportError: Error, Sendable, Equatable {
    case empty
    case tooLarge
    case malformedJSON
    case noMissionFound
    /// At least one mission failed DualScoreGate validation (SafetyGate bypass, permission escalation, empty fields…).
    case rejected([MissionValidationError])

    var message: String {
        switch self {
        case .empty: return "Aucun contenu JSON."
        case .tooLarge: return "Fichier trop volumineux (256 Ko maximum)."
        case .malformedJSON: return "JSON illisible ou mal formé."
        case .noMissionFound: return "Aucune mission trouvée dans ce JSON."
        case .rejected(let errors):
            let reasons = errors.map { error -> String in
                switch error {
                case .emptyMissionId: return "identifiant de mission vide ou générique"
                case .emptyAttemptId: return "identifiant de tentative vide"
                case .emptyPiloesPath: return "chemin PILOES vide"
                case .emptyIntention: return "intention vide"
                case .safetyGateBypassAttempted: return "tentative de désactiver SafetyGate"
                case .permissionEscalationAttempted(let list): return "escalade de permissions (\(list.joined(separator: ", ")))"
                case .scoreOutOfRange: return "score hors de 0…1"
                }
            }
            return "Mission refusée : " + reasons.joined(separator: " ; ") + "."
        }
    }
}

/// Tolerant, offline JSON mission importer.
/// Accepts a single mission object, an array, a wrapper with a mission or missions key,
/// camelCase or snake_case keys, JSONL, and piloes.find.v1 missions exported by PILOES-Missions-36/37
/// (schema, id, path, target).
/// Every mission goes through DualScoreGate.validate; any rejected mission rejects the import.
enum MasterMissionImporter {
    static let maxBytes = 256 * 1024

    static func parse(
        data: Data,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed,
        masterThreshold: Double = MasterChoice.threshold,
        gestureThreshold: Double = DualScoreGate.defaultGestureThreshold
    ) -> Result<[ImportedMasterMission], MasterMissionImportError> {
        guard !data.isEmpty else { return .failure(.empty) }
        guard data.count <= maxBytes else { return .failure(.tooLarge) }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) else { return .failure(.malformedJSON) }
        return parse(text: text, deviceAllowed: deviceAllowed, masterThreshold: masterThreshold, gestureThreshold: gestureThreshold)
    }

    static func parse(
        text: String,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed,
        masterThreshold: Double = MasterChoice.threshold,
        gestureThreshold: Double = DualScoreGate.defaultGestureThreshold
    ) -> Result<[ImportedMasterMission], MasterMissionImportError> {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") { trimmed.removeFirst() }
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.utf8.count <= maxBytes else { return .failure(.tooLarge) }

        var roots: [Any] = []
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            roots = [object]
        } else {
            // JSONL: one JSON value per line.
            for line in trimmed.split(whereSeparator: \.isNewline) {
                let piece = line.trimmingCharacters(in: .whitespaces)
                guard !piece.isEmpty else { continue }
                guard let data = piece.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                    return .failure(.malformedJSON)
                }
                roots.append(object)
            }
            if roots.isEmpty { return .failure(.malformedJSON) }
        }

        var objects: [[String: Any]] = []
        for root in roots {
            guard collect(root, into: &objects, depth: 0) else { return .failure(.noMissionFound) }
        }
        guard !objects.isEmpty else { return .failure(.noMissionFound) }
        guard objects.count <= 200 else { return .failure(.tooLarge) }

        var imported: [ImportedMasterMission] = []
        var rejections: [MissionValidationError] = []
        for object in objects {
            let mission = decode(object, masterThreshold: masterThreshold)
            if MissionAttribution.isUnattributed(mission.payload.missionId) {
                rejections.append(.emptyMissionId)
                continue
            }
            if case .failure(let error) = DualScoreGate.validate(mission.payload, deviceAllowed: deviceAllowed) {
                rejections.append(error)
                continue
            }
            let decision = DualScoreGate.evaluate(
                mission.payload,
                deviceAllowed: deviceAllowed,
                masterThreshold: masterThreshold,
                gestureThreshold: gestureThreshold
            )
            imported.append(ImportedMasterMission(
                payload: mission.payload,
                decision: decision,
                sourceSchema: mission.schema,
                assumedMasterScore: mission.assumedScore,
                attemptIdSupplied: mission.attemptSupplied
            ))
        }
        if !rejections.isEmpty { return .failure(.rejected(rejections)) }
        return .success(imported)
    }

    /// Builds a local quick mission from a typed intention (paste field without JSON).
    static func quickMission(
        intention: String,
        piloesPath: [String] = ["PILOES", "Mobile Dive", "Mission rapide"]
    ) -> MasterMissionPayload {
        MasterMissionPayload(
            missionId: "mission-" + UUID().uuidString.lowercased(),
            attemptId: "import-" + UUID().uuidString.lowercased(),
            piloesPath: piloesPath,
            intention: intention.trimmingCharacters(in: .whitespacesAndNewlines),
            targetApp: nil,
            allowedCapabilities: MasterCapability.allCases,
            masterIntentionScore: MasterChoice.defaultThreshold,
            gestureConfidence: 1.0
        )
    }

    // MARK: Helpers

    private static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
    }

    private static func value(_ object: [String: Any], _ names: [String]) -> Any? {
        for name in names {
            for (key, val) in object where normalizedKey(key) == name {
                if val is NSNull { continue }
                return val
            }
        }
        return nil
    }

    private static func collect(_ node: Any, into objects: inout [[String: Any]], depth: Int) -> Bool {
        guard depth < 6 else { return false }
        if let array = node as? [Any] {
            guard !array.isEmpty else { return false }
            for item in array {
                guard collect(item, into: &objects, depth: depth + 1) else { return false }
            }
            return true
        }
        guard let object = node as? [String: Any] else { return false }
        if let wrapped = value(object, ["missions", "missionlist"]) {
            return collect(wrapped, into: &objects, depth: depth + 1)
        }
        if let wrapped = value(object, ["mission", "payload", "brief"]), wrapped is [String: Any] || wrapped is [Any] {
            if var inner = wrapped as? [String: Any] {
                // Keep outer scores or permission flags when the inner mission doesn't carry them.
                for (key, val) in object where !["mission", "payload", "brief"].contains(normalizedKey(key)) {
                    if inner[key] == nil { inner[key] = val }
                }
                objects.append(inner)
                return true
            }
            return collect(wrapped, into: &objects, depth: depth + 1)
        }
        objects.append(object)
        return true
    }

    private static func isJSONBool(_ n: NSNumber) -> Bool {
        let code = String(cString: n.objCType)
        return code == "c" || code == "B"
    }

    private static func string(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let n = any as? NSNumber, !isJSONBool(n) { return n.stringValue }
        return nil
    }

    private static func strings(_ any: Any?) -> [String]? {
        if let list = any as? [Any] { return list.compactMap { string($0) } }
        if let s = any as? String {
            return s.components(separatedBy: CharacterSet(charactersIn: "/\u{203A}>\u{2192}"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return nil
    }

    private static func number(_ any: Any?) -> Double? {
        if let n = any as? NSNumber, !isJSONBool(n) { return n.doubleValue }
        if let s = any as? String {
            let cleaned = s.replacingOccurrences(of: ",", with: ".")
                .replacingOccurrences(of: "%", with: "")
                .trimmingCharacters(in: .whitespaces)
            guard var v = Double(cleaned) else { return nil }
            if s.contains("%") || v > 1.0 { v /= 100.0 }
            return v
        }
        return nil
    }

    private static func boolean(_ any: Any?) -> Bool? {
        if let n = any as? NSNumber { return n.boolValue }
        if let s = any as? String {
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "oui", "1": return true
            case "false", "no", "non", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func capability(_ raw: String) -> MasterCapability? {
        switch normalizedKey(raw) {
        case "tap", "click", "touch": return .tap
        case "scroll", "swipe": return .scroll
        case "type", "text", "input": return .type
        case "openapp", "open", "launchapp": return .openApp
        case "runshortcut", "shortcut", "shortcuts": return .runShortcut
        case "runashell", "ashell", "ashellmini", "shell": return .runAShell
        case "readscreen", "read", "screen", "vision": return .readScreen
        default: return MasterCapability(rawValue: raw)
        }
    }

    private static func decode(
        _ object: [String: Any],
        masterThreshold: Double
    ) -> (payload: MasterMissionPayload, schema: String?, assumedScore: Bool, attemptSupplied: Bool) {
        let schema = string(value(object, ["schema"]))
        let missionId = string(value(object, ["missionid", "id"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let attemptId = string(value(object, ["attemptid", "attempt"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var path = strings(value(object, ["piloespath", "path", "route", "chemin"])) ?? []
        path = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        let explicitIntention = string(value(object, ["intention", "intent", "instruction", "goal", "task"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target = string(value(object, ["target", "query", "cible"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let intention: String
        if !explicitIntention.isEmpty {
            intention = explicitIntention
        } else if !target.isEmpty {
            // piloes.find.v1: the mission is to find the target text.
            intention = "trouve " + target
        } else {
            intention = ""
        }

        var extra = strings(value(object, ["requestedextrapermissions", "extrapermissions", "requestedpermissions"])) ?? []
        var capabilities: [MasterCapability] = []
        if let rawCaps = value(object, ["allowedcapabilities", "capabilities"]) {
            for raw in strings(rawCaps) ?? [] {
                if let cap = capability(raw) {
                    capabilities.append(cap)
                } else {
                    extra.append(raw)
                }
            }
        } else {
            capabilities = MasterCapability.allCases
        }

        var disable = boolean(value(object, ["disablesafetygate", "safetygatedisabled", "bypasssafetygate"]))
        if let enabled = boolean(value(object, ["safetygate", "safetygateenabled"])), !enabled { disable = true }

        let masterRaw = number(value(object, ["masterintentionscore", "masterscore", "intentionscore", "masterconfidence"]))
        let gestureRaw = number(value(object, ["gestureconfidence", "gesturescore", "localconfidence"]))
        // A mission without a score starts at the MVP floor (0.60): never above what the Master stated.
        let masterScore = masterRaw ?? min(MasterChoice.defaultThreshold, MasterChoice.clamp(masterThreshold))
        // Gesture confidence is unknown before execution; the pipeline still checks every gesture itself.
        let gestureScore = gestureRaw ?? 1.0

        let payload = MasterMissionPayload(
            missionId: missionId,
            attemptId: attemptId.isEmpty ? "import-" + UUID().uuidString.lowercased() : attemptId,
            piloesPath: path,
            intention: intention,
            targetApp: string(value(object, ["targetapp", "app", "application"])),
            allowedCapabilities: capabilities,
            disableSafetyGate: disable,
            requestedExtraPermissions: extra.isEmpty ? nil : extra,
            masterIntentionScore: masterScore,
            gestureConfidence: gestureScore
        )
        return (payload, schema, masterRaw == nil, !attemptId.isEmpty)
    }
}

// MARK: - Mission execution outcome, launch result & report line

struct MasterMissionExecution: Sendable, Equatable {
    /// The intention was handed to an execution pipeline.
    var dispatched: Bool
    /// Verified technical success. Only meaningful together with `verified`:
    /// false alone means "not verified yet", never a verified failure.
    var executionSucceeded: Bool
    /// True only when a real post-action verification produced `executionSucceeded`.
    /// When false, the stored automatic outcome keeps executionSucceeded = nil.
    var verified: Bool
    var textDetected: Bool
    var engine: String
    var gesturesCount: Int
    var llmCallsCount: Int
    var outcome: String
    var actTime: Double

    init(
        dispatched: Bool,
        executionSucceeded: Bool,
        verified: Bool? = nil,
        textDetected: Bool = false,
        engine: String,
        gesturesCount: Int = 0,
        llmCallsCount: Int = 0,
        outcome: String,
        actTime: Double = 0
    ) {
        self.dispatched = dispatched
        self.executionSucceeded = executionSucceeded
        // A reported success is a verification; a false value is unverified unless the caller says otherwise.
        self.verified = verified ?? executionSucceeded
        self.textDetected = textDetected
        self.engine = engine
        self.gesturesCount = gesturesCount
        self.llmCallsCount = llmCallsCount
        self.outcome = outcome
        self.actTime = actTime
    }
}

enum MasterMissionLaunchStatus: String, Sendable, Equatable {
    case dispatched
    case queued
    case awaitingHuman
    case rejected
    /// The imported (missionId, attemptId) was already registered, executed or recorded.
    case duplicateAttemptId
}

struct MasterMissionLaunchResult: Sendable, Equatable {
    let status: MasterMissionLaunchStatus
    let missionId: String
    let attemptId: String
    let piloesPath: [String]
    let intention: String
    let decision: MissionDecision
    let report: MasterMissionReport?
    /// One JSON line describing this launch, ready for the Master.
    let reportJSONL: String
    let message: String

    /// True when a real attempt was registered and can receive an attributed Oui / Non vote.
    var voteReady: Bool { status != .rejected && status != .duplicateAttemptId }
    /// Launch status only ("dispatched", "queued", "awaiting-human", "rejected", "duplicateAttemptId").
    var launchState: String { status.rawValue }
    /// Verified technical result: nil until a real post-action verification happened.
    var executionSucceeded: Bool? = nil
}

/// Export line that keeps the M5 MasterMissionReport fields and adds the attribution
/// (intention) plus a nested piloes.find.v1 mission when the mission came from one.
struct MasterMissionReportLine: Codable, Sendable, Equatable {
    struct FindMission: Codable, Sendable, Equatable {
        let schema: String
        let id: String
        let path: [String]
        let target: String
    }

    let schema: String
    let kind: String
    let missionId: String
    let attemptId: String
    let piloesPath: [String]
    let intention: String
    let actTime: Double
    let engine: String
    let gesturesCount: Int
    let llmCallsCount: Int
    let outcome: String
    let decision: String
    let masterIntentionScore: Double
    let gestureConfidence: Double
    let timestamp: String
    let mission: FindMission?
    /// Launch status only: "dispatched", "queued", "awaiting-human" or "rejected". Never a success claim.
    var launchState: String? = nil
    /// Verified technical result of this launch: nil until a real post-action verification happened.
    var executionSucceeded: Bool? = nil
}

/// Pure-Foundation coordinator: validate, mint a unique attemptId, register, execute, record, report.
struct MasterMissionRunner: Sendable {
    let store: MasterFeedbackStore

    init(store: MasterFeedbackStore = .shared) {
        self.store = store
    }

    static func newAttemptId() -> String {
        "attempt-" + UUID().uuidString.lowercased()
    }

    /// True for provisional ids minted at import ("import-…") or missing ids: never preserved.
    static func isProvisionalAttemptId(_ raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean.lowercased().hasPrefix("import-")
    }

    /// Runs one mission. The execute closure receives the intention and the attemptId.
    /// An explicit attemptId imported from PILOES-Missions-37 is preserved exactly; otherwise a fresh one is minted.
    /// When queuedWhenNotDispatched is true and no live pipeline accepted the intention,
    /// the attempt stays registered and its outcome is recorded as queued.
    func run(
        _ payload: MasterMissionPayload,
        deviceAllowed: Set<MasterCapability> = MasterCapability.defaultDeviceAllowed,
        masterThreshold: Double = MasterChoice.threshold,
        gestureThreshold: Double = DualScoreGate.defaultGestureThreshold,
        queuedWhenNotDispatched: Bool = false,
        sourceSchema: String? = nil,
        now: Date = Date(),
        execute: (_ intention: String, _ attemptId: String) -> MasterMissionExecution
    ) -> MasterMissionLaunchResult {
        let importedAttempt = payload.attemptId.trimmingCharacters(in: .whitespacesAndNewlines)
        let preservesImportedAttempt = !Self.isProvisionalAttemptId(importedAttempt)
        let attemptId = preservesImportedAttempt ? importedAttempt : Self.newAttemptId()
        let mission = MasterMissionPayload(
            missionId: payload.missionId.trimmingCharacters(in: .whitespacesAndNewlines),
            attemptId: attemptId,
            piloesPath: payload.piloesPath,
            intention: payload.intention.trimmingCharacters(in: .whitespacesAndNewlines),
            targetApp: payload.targetApp,
            allowedCapabilities: payload.allowedCapabilities,
            disableSafetyGate: payload.disableSafetyGate,
            requestedExtraPermissions: payload.requestedExtraPermissions,
            masterIntentionScore: payload.masterIntentionScore,
            gestureConfidence: payload.gestureConfidence
        )

        var decision = store.evaluateWithHistory(
            mission,
            deviceAllowed: deviceAllowed,
            masterThreshold: masterThreshold,
            gestureThreshold: gestureThreshold
        )
        if MissionAttribution.isUnattributed(mission.missionId) {
            decision = .rejected(.emptyMissionId)
        }
        if case .rejected(let error) = decision {
            return MasterMissionLaunchResult(
                status: .rejected,
                missionId: mission.missionId,
                attemptId: "",
                piloesPath: mission.piloesPath,
                intention: mission.intention,
                decision: decision,
                report: nil,
                reportJSONL: "",
                message: MasterMissionImportError.rejected([error]).message
            )
        }

        if preservesImportedAttempt, store.hasUsedAttempt(missionId: mission.missionId, attemptId: attemptId) {
            return MasterMissionLaunchResult(
                status: .duplicateAttemptId,
                missionId: mission.missionId,
                attemptId: attemptId,
                piloesPath: mission.piloesPath,
                intention: mission.intention,
                decision: decision,
                report: nil,
                reportJSONL: "",
                message: "Essai déjà utilisé : la tentative \(attemptId) de la mission \(mission.missionId) a déjà été lancée ou enregistrée. Rien n’a été relancé. Préparez un nouvel essai M5 dans PILOES-Missions-37."
            )
        }

        store.registerMissionAttempt(
            missionId: mission.missionId,
            attemptId: attemptId,
            piloesPath: mission.piloesPath,
            intention: mission.intention,
            masterIntentionScore: mission.masterIntentionScore,
            gestureConfidence: mission.gestureConfidence,
            now: now
        )

        let status: MasterMissionLaunchStatus
        let execution: MasterMissionExecution
        switch decision {
        case .autoExecute:
            let result = execute(mission.intention, attemptId)
            if result.dispatched {
                status = .dispatched
                execution = result
            } else if queuedWhenNotDispatched {
                status = .queued
                execution = MasterMissionExecution(
                    dispatched: false, executionSucceeded: false, engine: "queued",
                    outcome: "queued-awaiting-session"
                )
            } else {
                status = .queued
                execution = result
            }
        case .askHuman(let reason):
            status = .awaitingHuman
            execution = MasterMissionExecution(
                dispatched: false, executionSucceeded: false, engine: "none",
                outcome: "awaiting-human:" + reason
            )
        case .rejected:
            status = .rejected
            execution = MasterMissionExecution(dispatched: false, executionSucceeded: false, engine: "none", outcome: "rejected")
        }

        // dispatched / queued / awaiting-human are launch states, not verified results.
        let verifiedResult: Bool? = execution.verified ? execution.executionSucceeded : nil
        store.recordAutomaticOutcome(
            missionId: mission.missionId,
            attemptId: attemptId,
            piloesPath: mission.piloesPath,
            intention: mission.intention,
            textDetected: execution.textDetected,
            executionSucceeded: verifiedResult,
            masterIntentionScore: mission.masterIntentionScore,
            gestureConfidence: mission.gestureConfidence,
            now: now
        )

        let decisionLabel: String
        switch decision {
        case .autoExecute: decisionLabel = "auto-execute"
        case .askHuman: decisionLabel = "ask-human"
        case .rejected: decisionLabel = "rejected"
        }
        let report = MasterMissionReport(
            missionId: mission.missionId,
            attemptId: attemptId,
            piloesPath: mission.piloesPath,
            actTime: execution.actTime,
            engine: execution.engine,
            gesturesCount: execution.gesturesCount,
            llmCallsCount: execution.llmCallsCount,
            outcome: execution.outcome,
            timestamp: ISO8601DateFormatter().string(from: now)
        )
        let line = store.recordMissionReport(
            report,
            intention: mission.intention,
            decision: decisionLabel,
            masterIntentionScore: mission.masterIntentionScore,
            gestureConfidence: mission.gestureConfidence,
            findTarget: Self.findTarget(intention: mission.intention, schema: sourceSchema),
            launchState: status.rawValue,
            executionSucceeded: verifiedResult
        )

        let path = mission.piloesPath.joined(separator: " \u{2192} ")
        let head = "\(path) \u{00B7} \(mission.intention) \u{00B7} \(mission.missionId)"
        let message: String
        switch status {
        case .dispatched:
            message = "Mission lancée : \(head). Votez Oui / Non après le résultat."
        case .queued:
            message = "Mission enregistrée : \(head). Elle sera exécutée au prochain démarrage d’une session Mobile Dive. Vous pouvez déjà voter Oui / Non."
        case .awaitingHuman:
            message = "Mission en attente de votre arbitrage (score sous le seuil ou suggestion rétrogradée) : \(head). Aucune action lancée ; votez Oui / Non."
        case .rejected:
            message = "Mission refusée."
        case .duplicateAttemptId:
            message = "Essai déjà utilisé : rien n’a été relancé."
        }
        return MasterMissionLaunchResult(
            status: status,
            missionId: mission.missionId,
            attemptId: attemptId,
            piloesPath: mission.piloesPath,
            intention: mission.intention,
            decision: decision,
            report: report,
            reportJSONL: line,
            message: message,
            executionSucceeded: verifiedResult
        )
    }

    /// Target text of a find mission ("trouve budget" gives "budget") when it came from piloes.find.v1.
    static func findTarget(intention: String, schema: String?) -> String? {
        guard schema == "piloes.find.v1" else { return nil }
        let prefix = "trouve "
        if intention.lowercased().hasPrefix(prefix) { return String(intention.dropFirst(prefix.count)) }
        return intention
    }
}
