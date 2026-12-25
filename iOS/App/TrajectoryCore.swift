import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - Portable voice text (shared by PhoneMove, TrajectoryStore and the M4 logic)

/// Diacritic- and case-insensitive tokenization used by 0-token voice matching (EN / FR / ES).
/// Pure Foundation so the same code compiles inside the iOS app and under `swiftc -swift-version 6` on Linux.
enum VoiceText {
    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    /// Apostrophes and punctuation become word boundaries: "écran d’accueil" -> ["ecran", "d", "accueil"].
    static func tokens(_ text: String) -> (folded: [String], original: [String]) {
        var folded = [String]()
        var original = [String]()
        var current = ""
        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "&" {
                current.append(ch)
            } else if !current.isEmpty {
                original.append(current)
                folded.append(fold(current))
                current = ""
            }
        }
        if !current.isEmpty {
            original.append(current)
            folded.append(fold(current))
        }
        return (folded, original)
    }

    static func normalize(_ text: String) -> String {
        tokens(text).folded.joined(separator: " ")
    }
}

// MARK: - Frame delta core (dHash + outline comparison), portable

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

/// Portable half of `FrameDelta`: works on the 48x96 grayscale outline only.
enum FrameDeltaCore {
    static let outlineWidth = 48
    static let outlineHeight = 96
    static let outlineCount = outlineWidth * outlineHeight
    /// Per-cell luminance difference required to ignore compression noise.
    static let pixelNoiseFloor = 10
    /// Minimum changed cells (out of 48x96) so a blinking cursor does not count as a change.
    static let minChangedCells = 3
    /// Above this dHash distance two screens are treated as different surfaces (app/page change).
    static let surfaceChangeDistance = 22

    /// Builds a fingerprint from a 48x96 grayscale outline.
    static func fingerprint(outline: [UInt8]) -> FrameFingerprint {
        guard outline.count == outlineCount else { return FrameFingerprint(hash: "", outline: []) }
        return FrameFingerprint(hash: dHash(from: outline), outline: outline)
    }

    /// Compares two precomputed fingerprints.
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
    static func fnv1a(_ data: Data) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in data {
            value ^= UInt64(byte)
            value = value &* 0x100000001b3
        }
        return String(format: "%016llx", value)
    }

    /// Computes a 64-bit perceptual difference hash (9x8 grid -> 8x8 horizontal gradients)
    /// directly from the 48x96 grayscale outline without a second draw.
    static func dHash(from outline: [UInt8]) -> String {
        guard outline.count == outlineCount else { return "" }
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

    /// Hamming distance between two 64-bit hex dHashes. Returns nil if either hash is malformed.
    static func hammingDistance(_ a: String, _ b: String) -> Int? {
        guard a.count == 16, b.count == 16, let x = UInt64(a, radix: 16), let y = UInt64(b, radix: 16) else { return nil }
        return (x ^ y).nonzeroBitCount
    }

    /// True when two fingerprints plausibly show different apps/pages (surface change).
    /// Unknown hashes are never treated as a surface change by themselves.
    static func surfaceChanged(_ a: String, _ b: String) -> Bool {
        guard let d = hammingDistance(a, b) else { return false }
        return d > surfaceChangeDistance
    }
}

// MARK: - Replay policy (2 successes / 0.8 ratio, 24 h TTL)

enum ReplayPolicy {
    /// Default freshness window for multi-step chains and named macros: 24 h.
    static let defaultTTL: TimeInterval = 86_400

    /// Configurable TTL (hours) for chains and macros. Single learned trajectories keep the M4 rule.
    static let ttlHoursKey = "flight.replayTTLHours"
    static var ttl: TimeInterval {
        let hours = UserDefaults.standard.object(forKey: ttlHoursKey) as? Double ?? 24
        guard hours.isFinite, hours > 0 else { return defaultTTL }
        return hours * 3600
    }

    /// Eligible once verified at least twice with zero failures or >= 80% success rate.
    static func verified(successes: Int, failures: Int) -> Bool {
        guard successes >= 2 else { return false }
        if failures == 0 { return true }
        let total = successes + failures
        return total > 0 && Double(successes) / Double(total) >= 0.8
    }

    /// Fresh when recorded within `ttl` and not dated in the future (clock skew > 5 min refused).
    static func fresh(_ recordedAt: Date, now: Date = Date(), ttl: TimeInterval = defaultTTL) -> Bool {
        let age = now.timeIntervalSince(recordedAt)
        return age >= -300 && age <= ttl
    }

    static func parseISO(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }
}

// MARK: - Portable gesture description

/// One gesture of a chain or macro, in screen fractions (0..<1), independent of any model or picture size.
struct ChainGesture: Codable, Sendable, Equatable, Hashable {
    enum Kind: String, Codable, Sendable, Hashable { case tap, hold, drag, text, enter, erase, home, spotlight, switcher, open }

    var kind: Kind
    var x: Double?
    var y: Double?
    var toX: Double?
    var toY: Double?
    var seconds: Double?
    var text: String?

    init(kind: Kind, x: Double? = nil, y: Double? = nil, toX: Double? = nil, toY: Double? = nil, seconds: Double? = nil, text: String? = nil) {
        self.kind = kind
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.seconds = seconds
        self.text = text
    }

    var navigation: Bool {
        switch kind { case .home, .spotlight, .switcher, .open: return true; default: return false }
    }

    var needsPoint: Bool {
        switch kind { case .tap, .hold, .drag: return true; default: return false }
    }

    static func validFraction(_ v: Double?) -> Bool {
        guard let v else { return false }
        return v.isFinite && v >= 0 && v < 1
    }

    var valid: Bool {
        switch kind {
        case .tap, .hold: return Self.validFraction(x) && Self.validFraction(y)
        case .drag:
            guard Self.validFraction(x), Self.validFraction(y), Self.validFraction(toX), Self.validFraction(toY) else { return false }
            return x != toX || y != toY
        case .text: return !(text ?? "").isEmpty
        case .open: return !(text ?? "").isEmpty
        case .enter, .erase, .home, .spotlight, .switcher: return true
        }
    }

    /// Last-instant recalculation: fractions mapped onto the surface size observed right now.
    /// Returns nil when the surface size is unusable, so the caller aborts instead of guessing.
    func point(on surface: SurfaceSize) -> (x: Double, y: Double)? {
        guard surface.valid, let x, let y, Self.validFraction(x), Self.validFraction(y) else { return nil }
        return (x * surface.width, y * surface.height)
    }

    func endPoint(on surface: SurfaceSize) -> (x: Double, y: Double)? {
        guard surface.valid, let toX, let toY, Self.validFraction(toX), Self.validFraction(toY) else { return nil }
        return (toX * surface.width, toY * surface.height)
    }
}

struct SurfaceSize: Sendable, Equatable {
    var width: Double
    var height: Double
    var valid: Bool { width.isFinite && height.isFinite && width > 0 && height > 0 }
    /// Width / height, used to detect rotation or a different device surface.
    var aspect: Double { valid ? width / height : 0 }
}

// MARK: - Bounded ReplayChain (1 to 5 steps)

enum ChainAbort: String, Sendable, Equatable, Error {
    case bounds
    case ambiguity
    case surfaceChanged
    case interrupted
    case permissionWithdrawn
    case storageError
    case verificationFailed
    case stale
    case expired
    case duplicateDispatch
    case invalidStep
}

/// What the caller observed right now, before proposing or after performing a step.
struct ChainObservation: Sendable, Equatable {
    /// Identity of the surface in front (e.g. the session's view revision). Empty = unknown.
    var surface: String
    /// Perceptual hash of the current screen. Empty = unknown.
    var screenHash: String
    var size: SurfaceSize
    /// Monotonic seconds of the observation.
    var tick: Double
    var permitted: Bool
    /// True when the target is ambiguous (e.g. two identical candidate targets).
    var ambiguous: Bool
    var storageOK: Bool
    var interrupted: Bool

    init(surface: String = "", screenHash: String = "", size: SurfaceSize = SurfaceSize(width: 1, height: 1),
         tick: Double = 0, permitted: Bool = true, ambiguous: Bool = false, storageOK: Bool = true, interrupted: Bool = false) {
        self.surface = surface
        self.screenHash = screenHash
        self.size = size
        self.tick = tick
        self.permitted = permitted
        self.ambiguous = ambiguous
        self.storageOK = storageOK
        self.interrupted = interrupted
    }
}

/// One proposed step, with coordinates recalculated at the last instant on the current surface.
struct ChainProposal: Sendable, Equatable {
    let index: Int
    let gesture: ChainGesture
    /// Point in the current surface's units (pixels), or nil for gestures without a point.
    let point: (x: Double, y: Double)?
    let endPoint: (x: Double, y: Double)?

    static func == (lhs: ChainProposal, rhs: ChainProposal) -> Bool {
        lhs.index == rhs.index && lhs.gesture == rhs.gesture
            && lhs.point?.x == rhs.point?.x && lhs.point?.y == rhs.point?.y
            && lhs.endPoint?.x == rhs.endPoint?.x && lhs.endPoint?.y == rhs.endPoint?.y
    }
}

/// In-memory sequencing of 1 to 5 known gestures. Only one proposed gesture may be outstanding.
/// A new observation must independently confirm the result before the chain advances.
/// Any doubt (ambiguity, surface change, interruption, permission withdrawal, storage error,
/// stale observation, expiry, failed verification) stops the chain: it never fails open.
struct ReplayChain: Sendable {
    static let stepRange = 1...5
    /// Maximum age of the observation used to propose the next step.
    static let observationFreshness = 0.35
    /// Maximum time between a confirmed step and the next observation.
    static let transitionLimit = 3.0

    private var remaining: [ChainGesture]
    private var pending: (gesture: ChainGesture, before: ChainObservation)?
    private var confirmed: ChainObservation?
    private let total: Int
    let savedAt: Date
    let ttl: TimeInterval
    private(set) var stopped = false
    private(set) var abortReason: ChainAbort?
    private(set) var finishedSteps = 0

    init?(_ steps: [ChainGesture], savedAt: Date = Date(), ttl: TimeInterval = ReplayPolicy.defaultTTL) {
        guard Self.stepRange.contains(steps.count), steps.allSatisfy(\.valid) else { return nil }
        remaining = steps
        total = steps.count
        self.savedAt = savedAt
        self.ttl = ttl
    }

    var stepCount: Int { total }
    var completed: Bool { !stopped && pending == nil && remaining.isEmpty }
    /// True when at least one gesture was already sent (a fallback must then not blindly restart).
    var started: Bool { finishedSteps > 0 || pending != nil }

    /// Interruption before sending: stop without proposing anything else.
    mutating func stop(_ reason: ChainAbort = .interrupted) {
        guard !stopped else { return }
        stopped = true
        pending = nil
        abortReason = reason
    }

    private mutating func refuse(_ reason: ChainAbort) -> ChainAbort {
        stop(reason)
        return reason
    }

    private func guardObservation(_ o: ChainObservation) -> ChainAbort? {
        if !o.storageOK { return .storageError }
        if o.interrupted { return .interrupted }
        if !o.permitted { return .permissionWithdrawn }
        if o.ambiguous { return .ambiguity }
        if !o.size.valid { return .surfaceChanged }
        return nil
    }

    /// Proposes the next gesture. Coordinates are recalculated now, on `o.size`.
    mutating func next(_ o: ChainObservation, now: Date = Date()) -> Result<ChainProposal, ChainAbort> {
        if stopped { return .failure(abortReason ?? .interrupted) }
        guard pending == nil else { return .failure(refuse(.duplicateDispatch)) }
        guard let gesture = remaining.first else { return .failure(refuse(.bounds)) }
        if let why = guardObservation(o) { return .failure(refuse(why)) }
        guard ReplayPolicy.fresh(savedAt, now: now, ttl: ttl) else { return .failure(refuse(.expired)) }
        guard o.tick.isFinite, now.timeIntervalSince1970.isFinite else { return .failure(refuse(.stale)) }
        if let prior = confirmed {
            // The screen must still be the one confirmed after the previous step.
            if !prior.surface.isEmpty, !o.surface.isEmpty, prior.surface != o.surface { return .failure(refuse(.surfaceChanged)) }
            if abs(prior.size.aspect - o.size.aspect) > 0.02 { return .failure(refuse(.surfaceChanged)) }
            if FrameDeltaCore.surfaceChanged(prior.screenHash, o.screenHash) { return .failure(refuse(.surfaceChanged)) }
            guard o.tick >= prior.tick, o.tick - prior.tick <= Self.transitionLimit + Self.observationFreshness + 3 else {
                return .failure(refuse(.stale))
            }
        }
        var point: (x: Double, y: Double)? = nil
        var end: (x: Double, y: Double)? = nil
        if gesture.needsPoint {
            guard let p = gesture.point(on: o.size) else { return .failure(refuse(.invalidStep)) }
            point = p
            if gesture.kind == .drag {
                guard let e = gesture.endPoint(on: o.size) else { return .failure(refuse(.invalidStep)) }
                end = e
            }
        }
        pending = (gesture, o)
        return .success(ChainProposal(index: finishedSteps, gesture: gesture, point: point, endPoint: end))
    }

    /// Verifies the effect of the outstanding gesture. `visualChanged` is the intermediate delta check.
    mutating func check(_ after: ChainObservation, visualChanged: Bool, interrupted: Bool = false) -> Result<Void, ChainAbort> {
        if stopped { return .failure(abortReason ?? .interrupted) }
        guard let (gesture, before) = pending else { return .failure(refuse(.duplicateDispatch)) }
        pending = nil
        if !after.storageOK { return .failure(refuse(.storageError)) }
        if interrupted || after.interrupted { return .failure(refuse(.interrupted)) }
        if !after.permitted { return .failure(refuse(.permissionWithdrawn)) }
        if after.ambiguous { return .failure(refuse(.ambiguity)) }
        if !after.size.valid { return .failure(refuse(.surfaceChanged)) }
        guard after.tick >= before.tick else { return .failure(refuse(.stale)) }
        if abs(before.size.aspect - after.size.aspect) > 0.02 { return .failure(refuse(.surfaceChanged)) }
        // A step that does not navigate must not land on another app/page.
        if !gesture.navigation {
            if !before.surface.isEmpty, !after.surface.isEmpty, before.surface != after.surface {
                return .failure(refuse(.surfaceChanged))
            }
            if FrameDeltaCore.surfaceChanged(before.screenHash, after.screenHash) {
                return .failure(refuse(.surfaceChanged))
            }
        }
        guard visualChanged else { return .failure(refuse(.verificationFailed)) }
        confirmed = after
        remaining.removeFirst()
        finishedSteps += 1
        return .success(())
    }
}

// MARK: - Sensitive-action confirmation gate ("le bot prépare, l'humain décide")

enum SensitiveKind: String, Sendable, Equatable, CaseIterable {
    case send, post, buy, install, delete
}

enum SafetyChoice {
    static let enabledKey = "flight.sensitiveConfirm"
    /// ON by default: sensitive actions need an explicit yes from the owner.
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}

enum SafetyGate {
    /// Folded tokens (lowercase, no diacritics) that signal a high-risk intent, FR / ES / EN.
    static let lexicon: [SensitiveKind: Set<String>] = [
        .send: ["send", "sends", "sending",
                "envoie", "envoies", "envoyer", "envoyez", "envoi", "expedie", "expedier",
                "envia", "envias", "enviar", "envie", "enviad", "manda", "mandar"],
        .post: ["post", "posts", "posting", "publish", "publishes", "publishing", "tweet", "share publicly",
                "publie", "publies", "publier", "publiez", "publication",
                "publica", "publicas", "publicar", "publique"],
        .buy: ["buy", "buys", "buying", "purchase", "purchases", "pay", "pays", "paying", "payment", "checkout", "order now", "subscribe",
               "achete", "achetes", "acheter", "achetez", "achat", "paie", "paye", "payer", "payez", "paiement", "commander et payer", "abonne",
               "compra", "compras", "comprar", "compre", "paga", "pagas", "pagar", "pago", "pagad"],
        .install: ["install", "installs", "installing",
                   "installe", "installes", "installer", "installez", "installation",
                   "instala", "instalas", "instalar", "instalad"],
        .delete: ["delete", "deletes", "deleting", "erase all", "remove permanently",
                  "supprime", "supprimes", "supprimer", "supprimez", "suppression", "efface tout",
                  "elimina", "eliminas", "eliminar", "elimine", "borra", "borras", "borrar", "borre"],
    ]

    /// Multi-word phrases checked on the normalized sentence.
    static let phrases: [SensitiveKind: [String]] = [
        .delete: ["erase all", "efface tout", "effacer tout", "vider la corbeille", "empty trash", "borrar todo"],
        .buy: ["place order", "passer la commande", "valider la commande", "realizar pedido", "confirm purchase"],
        .post: ["share publicly", "publier publiquement"],
    ]

    /// Words that turn a keyboard "delete" into harmless editing.
    private static let editingContext: Set<String> = ["letter", "letters", "character", "characters", "lettre", "lettres", "caractere", "caracteres", "letra", "letras", "line", "ligne", "word", "mot", "palabra"]

    static func classify(_ text: String) -> SensitiveKind? {
        let toks = VoiceText.tokens(text).folded
        guard !toks.isEmpty else { return nil }
        let sentence = " " + toks.joined(separator: " ") + " "
        for kind in SensitiveKind.allCases {
            for phrase in phrases[kind] ?? [] where sentence.contains(" " + phrase + " ") { return kind }
        }
        for (index, token) in toks.enumerated() {
            for kind in SensitiveKind.allCases where lexicon[kind]?.contains(token) == true {
                if kind == .delete {
                    let window = toks[max(0, index - 3)..<min(toks.count, index + 4)]
                    if window.contains(where: { editingContext.contains($0) }) { continue }
                    // "press delete" / "appuie sur supprimer" as a keyboard key is editing.
                    let before = toks[max(0, index - 2)..<index]
                    if before.contains(where: { ["press", "appuie", "appuyer", "tape", "taper", "pulsa", "pulsar", "hit"].contains($0) }),
                       toks.count <= index + 2 { continue }
                }
                return kind
            }
        }
        return nil
    }

    /// A typed text submitted with Return usually sends a message.
    static func actionIsSensitive(name: String, arguments: String) -> SensitiveKind? {
        if name == "type_text",
           let body = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
           (body["submit"] as? Bool) == true {
            return .send
        }
        return nil
    }

    /// Decision used before firing: returns the sensitive kind that must be confirmed, or nil to proceed.
    static func confirmationNeeded(enabled: Bool, utterance: String, actionName: String? = nil, arguments: String? = nil) -> SensitiveKind? {
        guard enabled else { return nil }
        if let kind = classify(utterance) { return kind }
        if let actionName, let kind = actionIsSensitive(name: actionName, arguments: arguments ?? "{}") { return kind }
        return nil
    }

    static func question(_ kind: SensitiveKind, utterance: String, language: String) -> String {
        let short = String(utterance.prefix(120))
        switch language {
        case "fr":
            let verb: String
            switch kind {
            case .send: verb = "envoyer"
            case .post: verb = "publier"
            case .buy: verb = "acheter ou payer"
            case .install: verb = "installer"
            case .delete: verb = "supprimer"
            }
            return "Action sensible (\(verb)) : « \(short) ». Confirmez-vous ?"
        case "es":
            let verb: String
            switch kind {
            case .send: verb = "enviar"
            case .post: verb = "publicar"
            case .buy: verb = "comprar o pagar"
            case .install: verb = "instalar"
            case .delete: verb = "eliminar"
            }
            return "Acción sensible (\(verb)): « \(short) ». ¿Confirmas?"
        default:
            return "Sensitive action (\(kind.rawValue)): “\(short)”. Do you confirm?"
        }
    }
}

// MARK: - Named macros ("Regarde-moi faire")

enum MacroCommand: Sendable, Equatable {
    /// Start/save a demonstration under this name.
    case teach(String)
    /// End the demonstration and save it.
    case finishTeaching
    /// Cancel the demonstration.
    case cancelTeaching
    /// Explicitly run a macro by name ("lance la macro X").
    case run(String)
    /// Forget a macro.
    case forget(String)
}

enum MacroVoice {
    private static let teachPrefixes: [[String]] = [
        // FR
        ["regarde", "moi", "faire"], ["regarde", "moi", "faire", "la", "macro"], ["enregistre", "la", "macro"], ["enregistrer", "la", "macro"],
        ["enregistre", "macro"], ["sauvegarde", "la", "macro"], ["memorise", "la", "macro"], ["cree", "la", "macro"], ["nouvelle", "macro"],
        ["quand", "je", "dis"],
        // EN
        ["watch", "me", "do"], ["watch", "me"], ["record", "the", "macro"], ["record", "macro"], ["save", "the", "macro"], ["save", "macro"],
        ["create", "macro"], ["when", "i", "say"],
        // ES
        ["mirame", "hacerlo"], ["mirame", "hacer"], ["mira", "como", "lo", "hago"], ["mira", "como", "hago"], ["graba", "la", "macro"],
        ["guarda", "la", "macro"], ["grabar", "la", "macro"], ["cuando", "yo", "diga"], ["cuando", "diga"],
    ]

    private static let runPrefixes: [[String]] = [
        ["lance", "la", "macro"], ["lance", "macro"], ["joue", "la", "macro"], ["execute", "la", "macro"], ["fais", "la", "macro"], ["mode"],
        ["run", "the", "macro"], ["run", "macro"], ["play", "the", "macro"], ["play", "macro"], ["do", "macro"],
        ["ejecuta", "la", "macro"], ["lanza", "la", "macro"], ["reproduce", "la", "macro"], ["modo"],
    ]

    private static let forgetPrefixes: [[String]] = [
        ["supprime", "la", "macro"], ["efface", "la", "macro"], ["oublie", "la", "macro"],
        ["delete", "the", "macro"], ["delete", "macro"], ["forget", "macro"],
        ["borra", "la", "macro"], ["elimina", "la", "macro"],
    ]

    private static let finishPhrases: Set<String> = [
        "c est bon", "cest bon", "c est fini", "fin de la macro", "termine la macro", "fin macro", "arrete d enregistrer",
        "that s it", "thats it", "done recording", "finish macro", "end macro", "stop recording",
        "ya esta", "eso es todo", "termina la macro", "fin de la macro",
    ]

    private static let cancelPhrases: Set<String> = [
        "annule la macro", "annule l enregistrement", "cancel macro", "cancel recording", "cancela la macro",
    ]

    /// Leading articles/fillers removed from a macro name.
    private static let nameLead: Set<String> = ["la", "le", "l", "the", "el", "un", "une", "a", "macro", "appelee", "nommee", "called", "named", "llamada"]

    static func parse(_ words: String) -> MacroCommand? {
        let toks = VoiceText.tokens(words).folded
        guard !toks.isEmpty else { return nil }
        let plain = toks.joined(separator: " ")
        if finishPhrases.contains(plain) { return .finishTeaching }
        if cancelPhrases.contains(plain) { return .cancelTeaching }
        // Longest prefixes first.
        for prefix in forgetPrefixes.sorted(by: { $0.count > $1.count }) where starts(toks, with: prefix) {
            if let name = name(Array(toks.dropFirst(prefix.count))) { return .forget(name) }
        }
        for prefix in teachPrefixes.sorted(by: { $0.count > $1.count }) where starts(toks, with: prefix) {
            var rest = Array(toks.dropFirst(prefix.count))
            // "regarde-moi faire" alone starts an unnamed demonstration.
            if let name = name(rest) { return .teach(name) }
            rest.removeAll()
            return .teach("")
        }
        for prefix in runPrefixes.sorted(by: { $0.count > $1.count }) where starts(toks, with: prefix) {
            // "mode" / "modo" only count when a name follows and the phrase is short.
            if let name = name(Array(toks.dropFirst(prefix.count))) { return .run(name) }
        }
        return nil
    }

    private static func starts(_ toks: [String], with prefix: [String]) -> Bool {
        toks.count >= prefix.count && Array(toks.prefix(prefix.count)) == prefix
    }

    private static func name(_ rest: [String]) -> String? {
        var rest = rest
        while let first = rest.first, nameLead.contains(first) { rest.removeFirst() }
        // "quand je dis mode nuit, fais …" -> keep the name before a comma-separated clause.
        if let cut = rest.firstIndex(where: { ["fais", "fait", "do", "haz", "alors", "then"].contains($0) }), cut > 0 {
            rest = Array(rest[..<cut])
        }
        guard !rest.isEmpty, rest.count <= 5 else { return nil }
        return rest.joined(separator: " ")
    }
}

// MARK: - FR / ES / EN 0-token shortcut classifier (mirror of PhoneMove.instant fixed commands)

enum ShortcutCommand: String, Sendable, Equatable {
    case home, back, scrollDown, scrollUp, scrollLeft, scrollRight, switcher, spotlight
}

enum ShortcutCore {
    static let leadingFillers: [[String]] = [
        ["can", "you"], ["could", "you"], ["please"], ["okay"], ["ok"], ["hey"], ["now"],
        ["est", "ce", "que", "tu", "peux"], ["s", "il", "te", "plait"], ["s", "il", "vous", "plait"],
        ["peux", "tu"], ["tu", "peux"], ["stp"], ["svp"], ["dis"], ["maintenant"], ["alors"],
        ["por", "favor"], ["puedes"], ["oye"], ["ahora"], ["bueno"], ["vale"],
    ]

    static let trailingFillers: [[String]] = [
        ["for", "me"], ["please"], ["now"], ["app"],
        ["s", "il", "te", "plait"], ["s", "il", "vous", "plait"], ["stp"], ["svp"], ["maintenant"], ["merci"],
        ["por", "favor"], ["para", "mi"], ["ahora"], ["gracias"],
    ]

    static let table: [(ShortcutCommand, Set<String>)] = [
        (.home, ["go home", "go to the home screen", "go to home screen", "home screen",
                 "accueil", "retour accueil", "retour a l accueil", "va a l accueil", "aller a l accueil",
                 "ecran d accueil", "ecran accueil", "retour ecran d accueil", "page d accueil",
                 "inicio", "ir al inicio", "volver al inicio", "ir a inicio", "volver a inicio",
                 "pantalla de inicio", "ir a la pantalla de inicio", "menu principal"]),
        (.back, ["go back", "back",
                 "retour", "revenir", "revenir en arriere", "en arriere", "retour en arriere", "page precedente", "precedent",
                 "atras", "volver", "volver atras", "regresar", "ir atras", "pagina anterior", "anterior"]),
        (.scrollDown, ["scroll down",
                       "descends", "descendre", "defile vers le bas", "defiler vers le bas", "vers le bas", "glisse vers le bas", "fais defiler vers le bas",
                       "baja", "bajar", "desplaza hacia abajo", "desplazar hacia abajo", "hacia abajo", "desliza hacia abajo"]),
        (.scrollUp, ["scroll up",
                     "monte", "monter", "remonte", "remonter", "defile vers le haut", "defiler vers le haut", "vers le haut", "glisse vers le haut", "fais defiler vers le haut",
                     "sube", "subir", "desplaza hacia arriba", "desplazar hacia arriba", "hacia arriba", "desliza hacia arriba"]),
        (.scrollLeft, ["scroll left", "swipe left",
                       "a gauche", "vers la gauche", "defile a gauche", "defile vers la gauche", "glisse a gauche", "glisse vers la gauche",
                       "izquierda", "a la izquierda", "hacia la izquierda", "desliza a la izquierda", "desplaza a la izquierda"]),
        (.scrollRight, ["scroll right", "swipe right",
                        "a droite", "vers la droite", "defile a droite", "defile vers la droite", "glisse a droite", "glisse vers la droite",
                        "derecha", "a la derecha", "hacia la derecha", "desliza a la derecha", "desplaza a la derecha"]),
        (.switcher, ["app switcher", "open app switcher", "recent apps", "show recent apps",
                     "selecteur d apps", "selecteur d applications", "applications recentes", "apps recentes", "changer d app", "changer d application", "multitache",
                     "selector de apps", "selector de aplicaciones", "aplicaciones recientes", "apps recientes", "multitarea"]),
        (.spotlight, ["open search", "spotlight", "open spotlight",
                      "ouvre spotlight", "recherche spotlight",
                      "abrir spotlight"]),
    ]

    /// Classifies a whole sentence as one fixed 0-token shortcut, after stripping politeness fillers.
    static func classify(_ words: String) -> ShortcutCommand? {
        var folded = VoiceText.tokens(words).folded
        guard !folded.isEmpty else { return nil }
        var trimmed = true
        while trimmed {
            trimmed = false
            for prefix in leadingFillers where folded.count > prefix.count && Array(folded.prefix(prefix.count)) == prefix {
                folded.removeFirst(prefix.count)
                trimmed = true
                break
            }
        }
        trimmed = true
        while trimmed {
            trimmed = false
            for suffix in trailingFillers where folded.count > suffix.count && Array(folded.suffix(suffix.count)) == suffix {
                folded.removeLast(suffix.count)
                trimmed = true
                break
            }
        }
        let plain = folded.joined(separator: " ")
        for (command, phrases) in table where phrases.contains(plain) { return command }
        return nil
    }
}
