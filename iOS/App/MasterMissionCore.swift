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
    /// M5.1: auditable detail of the real post-action check that set executionSucceeded.
    /// Absent when no verification happened.
    var verificationDetail: String? = nil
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
        now: Date = Date(),
        verificationDetail: String? = nil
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
            gestureConfidence: gestureConfidence,
            verificationDetail: executionSucceeded == nil ? nil : verificationDetail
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
        // M5.1: reported speech, quoted orders, narration, examples and playback never auto-execute.
        let origin = ReportedSpeechGuard.assess(mission.intention)
        if origin.blocksAutoExecution, case .autoExecute = decision {
            decision = .askHuman(reason: origin.reason ?? "reported-speech")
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

        // M5.1: a dispatched mission that was not verified yet waits for a real post-action check.
        if status == .dispatched, verifiedResult == nil {
            MasterVerificationLedger.shared.arm(MasterVerificationLedger.Target(
                missionId: mission.missionId,
                attemptId: attemptId,
                piloesPath: mission.piloesPath,
                intention: mission.intention,
                masterIntentionScore: mission.masterIntentionScore,
                gestureConfidence: mission.gestureConfidence
            ))
        }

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

// MARK: - M5.1 reported-speech / voice-origin guard (deterministic, French + English)

/// Why an utterance is not a direct order from the owner.
enum ReportedSpeechKind: String, Sendable, Equatable {
    case reportedSpeech = "reported-speech"
    case quotedOrder = "quoted-order"
    case narration = "narration"
    case metaExample = "meta-example"
    case playback = "playback"
}

struct ReportedSpeechVerdict: Sendable, Equatable {
    /// True when the utterance must not be auto-executed.
    let blocksAutoExecution: Bool
    let kind: ReportedSpeechKind?
    /// The cue that triggered the block (normalized), for the audit trail.
    let cue: String?

    static let direct = ReportedSpeechVerdict(blocksAutoExecution: false, kind: nil, cue: nil)

    /// Stable reason stored in decisions and outcomes, e.g. "reported-speech:il m'a dit".
    var reason: String? {
        guard blocksAutoExecution, let kind else { return nil }
        return kind.rawValue + ":" + (cue ?? "")
    }
}

/// Detects reported speech, quoted orders, narration, meta-examples and third-party / playback
/// cues before anything is executed. Pure string rules: same input, same verdict.
/// Direct commands ("ouvre les réglages", "dis bonjour", "open settings") pass unchanged.
enum ReportedSpeechGuard {
    private struct Rule: Sendable {
        let cue: String
        let kind: ReportedSpeechKind
    }

    /// Cues are written already normalized (lowercase, no accents, straight apostrophes).
    private static let rules: [Rule] = [
        // French reported speech
        Rule(cue: "il m'a dit", kind: .reportedSpeech),
        Rule(cue: "elle m'a dit", kind: .reportedSpeech),
        Rule(cue: "on m'a dit", kind: .reportedSpeech),
        Rule(cue: "ils m'ont dit", kind: .reportedSpeech),
        Rule(cue: "elles m'ont dit", kind: .reportedSpeech),
        Rule(cue: "il m'avait dit", kind: .reportedSpeech),
        Rule(cue: "elle m'avait dit", kind: .reportedSpeech),
        Rule(cue: "tu m'as dit", kind: .reportedSpeech),
        Rule(cue: "vous m'avez dit", kind: .reportedSpeech),
        Rule(cue: "il m'a demande de", kind: .reportedSpeech),
        Rule(cue: "elle m'a demande de", kind: .reportedSpeech),
        Rule(cue: "on m'a demande de", kind: .reportedSpeech),
        Rule(cue: "ils m'ont demande de", kind: .reportedSpeech),
        Rule(cue: "il dit", kind: .reportedSpeech),
        Rule(cue: "elle dit", kind: .reportedSpeech),
        Rule(cue: "ils disent", kind: .reportedSpeech),
        Rule(cue: "elles disent", kind: .reportedSpeech),
        Rule(cue: "il a dit", kind: .reportedSpeech),
        Rule(cue: "elle a dit", kind: .reportedSpeech),
        Rule(cue: "ils ont dit", kind: .reportedSpeech),
        Rule(cue: "elles ont dit", kind: .reportedSpeech),
        Rule(cue: "il disait", kind: .reportedSpeech),
        Rule(cue: "elle disait", kind: .reportedSpeech),
        Rule(cue: "quelqu'un a dit", kind: .reportedSpeech),
        Rule(cue: "quelqu'un m'a dit", kind: .reportedSpeech),
        Rule(cue: "quelqu'un dit", kind: .reportedSpeech),
        Rule(cue: "selon lui", kind: .reportedSpeech),
        Rule(cue: "selon elle", kind: .reportedSpeech),
        Rule(cue: "selon eux", kind: .reportedSpeech),
        Rule(cue: "d'apres lui", kind: .reportedSpeech),
        Rule(cue: "d'apres elle", kind: .reportedSpeech),
        Rule(cue: "il m'a ordonne", kind: .reportedSpeech),
        Rule(cue: "elle m'a ordonne", kind: .reportedSpeech),
        // French narration
        Rule(cue: "je raconte", kind: .narration),
        Rule(cue: "je racontais", kind: .narration),
        Rule(cue: "je te raconte", kind: .narration),
        Rule(cue: "je vous raconte", kind: .narration),
        Rule(cue: "il raconte", kind: .narration),
        Rule(cue: "elle raconte", kind: .narration),
        Rule(cue: "je lis a voix haute", kind: .narration),
        Rule(cue: "je cite", kind: .narration),
        Rule(cue: "citation", kind: .narration),
        // French meta-example
        Rule(cue: "par exemple", kind: .metaExample),
        Rule(cue: "exemple :", kind: .metaExample),
        Rule(cue: "a titre d'exemple", kind: .metaExample),
        Rule(cue: "imaginons que", kind: .metaExample),
        Rule(cue: "supposons que", kind: .metaExample),
        // French playback / third-party audio
        Rule(cue: "dans la video", kind: .playback),
        Rule(cue: "sur la video", kind: .playback),
        Rule(cue: "la video dit", kind: .playback),
        Rule(cue: "dans l'enregistrement", kind: .playback),
        Rule(cue: "l'enregistrement dit", kind: .playback),
        Rule(cue: "dans le message vocal", kind: .playback),
        Rule(cue: "le haut-parleur", kind: .playback),
        Rule(cue: "a la radio", kind: .playback),
        Rule(cue: "a la tele", kind: .playback),
        Rule(cue: "dans le podcast", kind: .playback),
        Rule(cue: "la voix dit", kind: .playback),
        Rule(cue: "entre guillemets", kind: .quotedOrder),
        // English reported speech
        Rule(cue: "he told me", kind: .reportedSpeech),
        Rule(cue: "she told me", kind: .reportedSpeech),
        Rule(cue: "they told me", kind: .reportedSpeech),
        Rule(cue: "you told me", kind: .reportedSpeech),
        Rule(cue: "someone told me", kind: .reportedSpeech),
        Rule(cue: "he said", kind: .reportedSpeech),
        Rule(cue: "she said", kind: .reportedSpeech),
        Rule(cue: "they said", kind: .reportedSpeech),
        Rule(cue: "someone said", kind: .reportedSpeech),
        Rule(cue: "he says", kind: .reportedSpeech),
        Rule(cue: "she says", kind: .reportedSpeech),
        Rule(cue: "they say", kind: .reportedSpeech),
        Rule(cue: "he asked me to", kind: .reportedSpeech),
        Rule(cue: "she asked me to", kind: .reportedSpeech),
        Rule(cue: "they asked me to", kind: .reportedSpeech),
        Rule(cue: "according to him", kind: .reportedSpeech),
        Rule(cue: "according to her", kind: .reportedSpeech),
        Rule(cue: "according to them", kind: .reportedSpeech),
        // English narration
        Rule(cue: "i'm narrating", kind: .narration),
        Rule(cue: "i am narrating", kind: .narration),
        Rule(cue: "i recount", kind: .narration),
        Rule(cue: "i'm recounting", kind: .narration),
        Rule(cue: "i am recounting", kind: .narration),
        Rule(cue: "i'm reading aloud", kind: .narration),
        Rule(cue: "i am reading aloud", kind: .narration),
        Rule(cue: "quote", kind: .narration),
        // English meta-example
        Rule(cue: "for example", kind: .metaExample),
        Rule(cue: "for instance", kind: .metaExample),
        Rule(cue: "as an example", kind: .metaExample),
        Rule(cue: "example:", kind: .metaExample),
        Rule(cue: "suppose that", kind: .metaExample),
        Rule(cue: "imagine that", kind: .metaExample),
        // English playback
        Rule(cue: "in the video", kind: .playback),
        Rule(cue: "on the video", kind: .playback),
        Rule(cue: "the video says", kind: .playback),
        Rule(cue: "in the recording", kind: .playback),
        Rule(cue: "the recording says", kind: .playback),
        Rule(cue: "on the radio", kind: .playback),
        Rule(cue: "on tv", kind: .playback),
        Rule(cue: "in the podcast", kind: .playback),
        Rule(cue: "the voice says", kind: .playback),
        Rule(cue: "playback", kind: .playback),
        Rule(cue: "in quotes", kind: .quotedOrder),
    ]

    private static let quotePairs: [(Character, Character)] = [
        ("\"", "\""), ("\u{201C}", "\u{201D}"), ("\u{00AB}", "\u{00BB}"), ("\u{201E}", "\u{201C}"),
    ]

    /// Lowercase, strip accents, unify apostrophes and dashes, collapse spaces.
    static func normalize(_ text: String) -> String {
        var out = ""
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        for scalar in folded.unicodeScalars {
            switch scalar {
            case "\u{2019}", "\u{2018}", "\u{02BC}", "`", "\u{00B4}":
                out.append("'")
            case "\u{2010}", "\u{2011}", "\u{2013}", "\u{2014}":
                out.append("-")
            case "\u{00A0}", "\u{202F}", "\n", "\t", "\r":
                out.append(" ")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber
    }

    /// Phrase match on word boundaries, so "il dit" does not match inside another word.
    static func containsCue(_ haystack: String, _ cue: String) -> Bool {
        guard !cue.isEmpty, let range = haystack.range(of: cue) else {
            // search further occurrences below when the first one is not bounded
            return false
        }
        var searchStart = haystack.startIndex
        var found: Range<String.Index>? = range
        while let current = found {
            let beforeOK: Bool
            if current.lowerBound == haystack.startIndex {
                beforeOK = true
            } else {
                let before = haystack[haystack.index(before: current.lowerBound)]
                beforeOK = !isWordCharacter(before) && before != "'"
            }
            let cueEndsWithWord = cue.last.map(isWordCharacter) ?? false
            let afterOK: Bool
            if !cueEndsWithWord || current.upperBound == haystack.endIndex {
                afterOK = true
            } else {
                afterOK = !isWordCharacter(haystack[current.upperBound])
            }
            if beforeOK && afterOK { return true }
            searchStart = haystack.index(after: current.lowerBound)
            guard searchStart < haystack.endIndex else { return false }
            found = haystack.range(of: cue, range: searchStart..<haystack.endIndex)
        }
        return false
    }

    /// The whole utterance is wrapped in quotation marks: a quoted order, not a spoken one.
    static func isFullyQuoted(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, let last = trimmed.last, trimmed.count >= 3 else { return false }
        for (open, close) in quotePairs where first == open && last == close {
            let inner = trimmed.dropFirst().dropLast()
            if open == close {
                return inner.contains(where: { $0.isLetter })
            }
            return inner.contains(where: { $0.isLetter }) && !inner.contains(close)
        }
        return false
    }

    static func containsQuotedSpan(_ text: String) -> Bool {
        for (open, close) in quotePairs {
            if open == close {
                if text.filter({ $0 == open }).count >= 2 { return true }
            } else if let start = text.firstIndex(of: open), text[text.index(after: start)...].contains(close) {
                return true
            }
        }
        return false
    }

    static func assess(_ text: String) -> ReportedSpeechVerdict {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return .direct }
        if isFullyQuoted(text) {
            return ReportedSpeechVerdict(blocksAutoExecution: true, kind: .quotedOrder, cue: "quoted-utterance")
        }
        // Playback, examples, narration and quotes are more specific than a bare reporting verb.
        let priority: [ReportedSpeechKind] = [.playback, .metaExample, .narration, .quotedOrder, .reportedSpeech]
        for kind in priority {
            for rule in rules where rule.kind == kind && containsCue(normalized, rule.cue) {
                return ReportedSpeechVerdict(blocksAutoExecution: true, kind: rule.kind, cue: rule.cue)
            }
        }
        // A quotation introduced by a speech verb ("dit : « … »", "says: \"...\"").
        if containsQuotedSpan(text) {
            for verb in ["dit", "dit :", "disent", "said", "says", "told", "cite"] where containsCue(normalized, verb) {
                return ReportedSpeechVerdict(blocksAutoExecution: true, kind: .quotedOrder, cue: verb)
            }
            if normalized.contains(": \"") || normalized.contains(":\u{00AB}") || normalized.contains(": \u{00AB}") {
                return ReportedSpeechVerdict(blocksAutoExecution: true, kind: .quotedOrder, cue: "colon-quote")
            }
        }
        return .direct
    }
}

// MARK: - M5.1 real post-action verification (separate from launchState)

/// Result of a real post-action check. Only created when something was actually observed:
/// a screen comparison between two captured frames, or an explicit execution callback.
struct PostActionVerification: Sendable, Equatable {
    let succeeded: Bool
    /// Auditable detail, e.g. "frame-delta changed=true score=0.120 before=… after=…".
    let detail: String
    let source: String
}

enum PostActionVerifier {
    static let frameDeltaSource = "frame-delta"
    static let callbackSource = "execution-callback"

    /// Screen comparison after an action. Nil when either frame is missing: nothing was verified.
    static func fromDelta(before: FrameFingerprint?, after: FrameFingerprint?, delivered: Bool) -> PostActionVerification? {
        guard delivered else {
            return callback(succeeded: false, detail: "action not delivered to the device")
        }
        guard let before, let after, !before.isEmpty, !after.isEmpty else { return nil }
        let delta = FrameDelta.compare(before, after)
        let detail = String(
            format: "frame-delta changed=%@ score=%.3f before=%@ after=%@",
            delta.changed ? "true" : "false", delta.score, delta.beforeHash, delta.afterHash
        )
        return PostActionVerification(succeeded: delta.changed, detail: detail, source: frameDeltaSource)
    }

    /// Explicit execution callback (the action pipeline reported completion or failure).
    static func callback(succeeded: Bool, detail: String) -> PostActionVerification {
        PostActionVerification(
            succeeded: succeeded,
            detail: "execution-callback " + (succeeded ? "ok" : "failed") + ": " + detail,
            source: callbackSource
        )
    }
}

/// Missions that were dispatched and still wait for a real post-action verification.
/// In memory only: after a relaunch an unverified mission simply stays executionSucceeded = nil.
final class MasterVerificationLedger: @unchecked Sendable {
    static let shared = MasterVerificationLedger()

    struct Target: Sendable, Equatable {
        let missionId: String
        let attemptId: String
        let piloesPath: [String]
        let intention: String
        let masterIntentionScore: Double
        let gestureConfidence: Double
    }

    private let lock = NSLock()
    private var waiting: [Target] = []

    private static func key(_ text: String) -> String {
        ReportedSpeechGuard.normalize(text).filter { $0.isLetter || $0.isNumber }
    }

    func arm(_ target: Target) {
        lock.lock()
        defer { lock.unlock() }
        waiting.removeAll { $0.missionId == target.missionId && $0.attemptId == target.attemptId }
        waiting.append(target)
        if waiting.count > 10 { waiting.removeFirst(waiting.count - 10) }
    }

    var waitingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiting.count
    }

    /// Records a real verification for the dispatched mission whose intention matches `words`.
    /// Returns the verified value, or nil when no mission was waiting or nothing was verified.
    @discardableResult
    func record(
        _ verification: PostActionVerification?,
        words: String,
        store: MasterFeedbackStore = .shared,
        now: Date = Date()
    ) -> Bool? {
        guard let verification else { return nil }
        let wanted = Self.key(words)
        guard !wanted.isEmpty else { return nil }
        lock.lock()
        guard let index = waiting.lastIndex(where: { Self.key($0.intention) == wanted }) else {
            lock.unlock()
            return nil
        }
        let target = waiting.remove(at: index)
        lock.unlock()
        store.recordAutomaticFeedback(
            missionId: target.missionId,
            attemptId: target.attemptId,
            piloesPath: target.piloesPath,
            intention: target.intention,
            textDetected: false,
            executionSucceeded: verification.succeeded,
            masterIntentionScore: target.masterIntentionScore,
            gestureConfidence: target.gestureConfidence,
            now: now,
            verificationDetail: verification.detail
        )
        return verification.succeeded
    }
}
