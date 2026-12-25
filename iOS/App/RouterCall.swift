import CoreGraphics
import Foundation

/// A call without one live model. Streaming speech recognition listens, and a
/// fast vision model does the steps. Both run through the owner's OpenRouter
/// account. Each step sees only the newest screen, so an old one can't mislead it.
@MainActor final class RouterCall: PhoneCall {
    private let microphone = LiveVoice(rate: 16_000)
    var voice: any VoiceInput { microphone }
    private(set) var counters = [String: Int]()
    private(set) var errors = 0
    private(set) var mayRejoin = true
    let setup: RouterSetup
    /// Tests switch it during a call.
    var hands: RouterModel
    init(setup: RouterSetup) {
        self.setup = setup
        hands = setup.fitted
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = setup.requestTimeout
        config.httpMaximumConnectionsPerHost = 4
        http = URLSession(configuration: config)
    }

    var valid: (() -> Bool)?
    var clear: (() -> Bool)?
    var perform: ((Gesture) async throws -> Bool)?
    var onConnected: (() async throws -> Void)?
    var onAnswer: ((String) -> Void)?
    var onAsk: ((OwnerAsk) async -> Bool)?
    var onAsked: ((OwnerAsk) -> Void)?
    var onStep: ((SessionStep) -> Void)?
    var onFrame: (() -> Void)?
    var onError: ((FlightFault?) -> Void)?
    var onHangup: (() -> Void)?
    var onTrouble: ((String) -> Void)?

    private var key = ""
    private var earsKey = ""
    private var capture: PhoneCapture?
    private var ears: (any Ears)?
    private var active = false
    private var now: Double { LinkBox.clock }
    var alive: Bool { active && valid?() == true }
    private let http: URLSession

    /// The app or screen in front, as FlightLive counts them.
    private var view: UInt64 = 0
    private var shown: (image: CGImage, view: UInt64, size: (Double, Double))?
    private var excused = false
    private var changedAt = 0.0, seenAt = 0.0, seen = [UInt8]()
    /// Tests with a slow camera wait longer.
    var slack = 1.0
    private var pump: Task<Void, Never>?
    private var line = CallLine()
    private var asked: (id: UUID, yes: Bool?)?

    /// Everything said and done, in words. Pictures are never kept.
    private(set) var history = [[String: Any]]()
    private var work: Task<Void, Never>?
    private var workedAt = 0.0, ignored = false, strikes = 0
    /// Speech that wasn't meant for it doesn't count.
    var busyAt: Double { work == nil ? workedAt : now }
    /// A request that started before the owner's pause was long enough to be sure.
    private var early: (words: String, gate: Gate)?
    private(set) var timings = [String]()
    private var quietAt = 0.0
    private var firsts = [Double](), paces = [Double](), answers = 0, requests = 0
    /// An app its owner named while still talking.
    private var ahead: (app: String, done: Task<Bool, Never>)?
    /// Currently running gesture delivery task, cancelled on stop or voice interruption.
    private var gestureTask: Task<Bool, Never>?

    // MARK: Line

    func connect(account: GlideAccount, capture: PhoneCapture, earlier: String?) async throws {
        let localEars = EarsChoice.isLocal
        let savedRouterKey = RouterVault.read()
        if setup.isEmbeddedGGUF {
            guard setup.embeddedGGUF.isValid,
                  EmbeddedGGUFStore.shared.resolveModelURL(for: setup.embeddedGGUF) != nil else {
                throw GlideError.account("Sélectionne un fichier .gguf dans Your AI → GGUF local (embarqué).")
            }
            self.key = ""
        } else if setup.isLocal {
            guard setup.local.isValid else {
                throw GlideError.account("URL du serveur local invalide. Vérifiez Your AI. / Invalid local server URL. Check Your AI.")
            }
            self.key = setup.local.effectiveKey ?? ""
        } else {
            guard let key = savedRouterKey ?? (localEars ? "" : nil) else {
                throw GlideError.account("Connect OpenRouter first.")
            }
            self.key = key
        }
        if !localEars {
            guard let openRouterKey = savedRouterKey else {
                throw GlideError.account("Connect OpenRouter first.")
            }
            self.earsKey = openRouterKey
        } else {
            self.earsKey = ""
        }
        self.capture = capture
        history.removeAll { $0["role"] as? String == "system" }
        var greeted = false, failures = 0
        // Only listening needs a lasting line. If it drops, the work goes on.
        while true {
            let ears: any Ears = localEars ? LocalEars() : RouterEars(key: earsKey, model: setup.ears)
            self.ears = ears
            do {
                try await ears.open()
                failures = 0
                microphone.send = { [weak ears] in ears?.send($0) }
                if !greeted {
                    greeted = true
                    active = true
                    warm()
                    pump = Task { [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .milliseconds(20))
                            await self?.follow()
                        }
                    }
                    try await onConnected?()
                MasterMissionSession.shared.attach(self)
                runQueuedMasterMission()
                }
                while let words = try await ears.next() {
                    guard active else { return }
                    listen(words)
                }
            } catch {
                ears.close()
                if !active, greeted { return }
                if error is CancellationError || error is GlideError { throw error }
                failures += 1
                errors += 1
                if let fault = error as? FlightFault {
                    if !greeted || failures > 4 { mayRejoin = ears.mayRetry; throw fault }
                } else if !greeted, failures > 1 {
                    throw localEars ? FlightFault.service("La dictée locale n’a pas pu démarrer. / Local dictation couldn’t start.", by: "Mobile Dive")
                        : FlightFault.service("Couldn’t reach OpenRouter.", by: "OpenRouter")
                }
                onTrouble?("ears \(failures)")
                try await Task.sleep(for: .milliseconds(200 * failures * failures))
            }
        }
    }

    private func cancelActiveGesture() {
        gestureTask?.cancel(); gestureTask = nil
        ahead?.done.cancel(); ahead = nil
    }

    func close() {
        active = false
        MasterMissionSession.shared.detach(self)
        microphone.stop()
        cancelActiveGesture()
        pump?.cancel(); pump = nil
        work?.cancel(); work = nil
        early?.gate.shut(); early = nil
        ears?.close(); ears = nil
        capture = nil
        shown = nil
        http.invalidateAndCancel()
        if requests > 0 {
            RouterTally.last = RouterTally(model: hands.name, requests: requests, steps: answers, first: RouterTally.middle(firsts), each: RouterTally.middle(paces), dollars: spent)
            requests = 0
        }
    }
    func resume(after previous: any PhoneCall) { history = (previous as? RouterCall)?.history ?? [] }

    // MARK: From FlightLive

    func arm() {
        guard alive else { return }
        microphone.enabled = true
    }
    func changeView(_ revision: UInt64, after time: Double) { view = revision }
    func fence() {}
    func say(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !words.isEmpty, words.utf8.count <= 4000 else { return false }
        quietAt = now
        if refuseReportedSpeech(words) { return true }
        if !handleMacroCommand(words), !replayMacro(words), !instantly(words), !replayLearned(words) {
            begin(words, gate: Gate(open: true))
        }
        return true
    }
    func answer(_ id: UUID, _ yes: Bool) {
        guard asked?.id == id, asked?.yes == nil else { return }
        asked?.yes = yes
    }

    // MARK: M5 Master mission launch

    /// Validates a Master mission through DualScoreGate, registers a fresh real attempt in
    /// MasterFeedbackStore, runs its intention through the standard pipeline (Set-of-Mark,
    /// Shortcuts / a-Shell, instant moves, macros, M4 replay, then the LLM, all behind SafetyGate)
    /// and records the automatic outcome, so Oui / Non bind to this exact attempt.
    func runMasterMission(_ payload: MasterMissionPayload, sourceSchema: String? = nil) -> MasterMissionLaunchResult {
        MasterMissionRunner(store: .shared).run(
            payload,
            queuedWhenNotDispatched: true,
            sourceSchema: sourceSchema
        ) { [weak self] intention, _ in
            guard let self, self.dispatchMasterIntention(intention) else {
                return MasterMissionExecution(
                    dispatched: false, executionSucceeded: false, engine: "none", outcome: "not-dispatched"
                )
            }
            return MasterMissionExecution(
                dispatched: true, executionSucceeded: false, engine: "router-pipeline", outcome: "dispatched"
            )
        }
    }

    /// Same priority order as a final heard sentence. True when the live pipeline took the intention.
    private func dispatchMasterIntention(_ intention: String) -> Bool {
        let words = intention.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !words.isEmpty, words.utf8.count <= 4000 else { return false }
        // M5.1: a reported / quoted / narrated intention is never handed to the pipeline.
        guard !ReportedSpeechGuard.assess(words).blocksAutoExecution else { return false }
        quietAt = now
        counters["master-mission", default: 0] += 1
        if !handleSetOfMark(words), !handleShortcutsBridge(words), !instantly(words), !handleMacroCommand(words), !replayMacro(words), !replayLearned(words) {
            line.moved()
            begin(words, gate: Gate(open: true))
        }
        return true
    }

    /// Runs missions launched from Settings while no session was live, reusing their registered attempt.
    private func runQueuedMasterMission() {
        guard active else { return }
        for queued in MasterMissionSession.shared.takeQueued() {
            let ok = dispatchMasterIntention(queued.intention)
            if ok {
                MasterVerificationLedger.shared.arm(MasterVerificationLedger.Target(
                    missionId: queued.missionId,
                    attemptId: queued.attemptId,
                    piloesPath: queued.piloesPath,
                    intention: queued.intention,
                    masterIntentionScore: queued.masterIntentionScore,
                    gestureConfidence: queued.gestureConfidence
                ))
            }
            MasterFeedbackStore.shared.recordAutomaticOutcome(
                missionId: queued.missionId,
                attemptId: queued.attemptId,
                piloesPath: queued.piloesPath,
                intention: queued.intention,
                textDetected: false,
                // Dispatching a queued mission is a launch state, not a verified result.
                executionSucceeded: nil,
                masterIntentionScore: queued.masterIntentionScore,
                gestureConfidence: queued.gestureConfidence
            )
            timings.append("master mission \(queued.missionId) \(ok ? "dispatched" : "not dispatched") from queue")
        }
    }

    /// M5.1: true when the utterance is reported speech, a quoted order, narration, an example or playback.
    /// Nothing is executed; the owner is told why.
    private func refuseReportedSpeech(_ words: String) -> Bool {
        let origin = ReportedSpeechGuard.assess(words)
        guard origin.blocksAutoExecution, let reason = origin.reason else { return false }
        counters["reported-speech-blocked", default: 0] += 1
        timings.append("reported speech blocked: " + reason)
        tell(languageCode == "fr"
             ? "Je n’exécute pas : discours rapporté ou citation (" + reason + "). Redis la demande directement si tu veux que je la fasse."
             : "I won't execute that: reported speech or quotation (" + reason + "). Say the request directly if you want me to do it.")
        return true
    }

    /// M5.1: hands a real post-action observation to the mission that is waiting for it.
    private func noteMasterVerification(_ verification: PostActionVerification?, words: String) {
        guard let verification else { return }
        if let verified = MasterVerificationLedger.shared.record(verification, words: words) {
            timings.append("master verification " + (verified ? "succeeded" : "failed") + ": " + verification.detail)
        }
    }

    private func currentFingerprint() -> FrameFingerprint? {
        capture?.latestFrame.map { FrameDelta.fingerprint($0) }
    }

    // MARK: Listening

    private func listen(_ heard: RouterEars.Words) {
        let words = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        if echoes(words) {
            if heard.final { counters["echo", default: 0] += 1; early?.gate.shut(); early = nil }
            return
        }
        // M5.1: reported speech never auto-executes, including a sentence started early.
        if ReportedSpeechGuard.assess(words).blocksAutoExecution {
            if heard.final {
                early?.gate.shut(); early = nil
                _ = refuseReportedSpeech(words)
            } else if let early {
                early.gate.shut(); self.early = nil; work?.cancel(); work = nil
            }
            return
        }
        if heard.final {
            defer { ahead = nil }
            counters["heard", default: 0] += 1
            #if DEBUG
            timings.append("words \(words)")
            #endif
            quietAt = microphone.lastLoud
            timings.append(String(format: "heard %.2fs after the voice stopped%@", now - quietAt, early?.words == words ? ", already thinking" : ""))
            if !quick.isEmpty, quick == Self.plain(words) {
                quick = ""
            } else if let early, Self.plain(early.words) == Self.plain(words) {
                self.early = nil
                line.moved()
                early.gate.pass()
            } else {
                quick = ""
                early?.gate.shut(); early = nil
                if !handleSetOfMark(words), !handleShortcutsBridge(words), !instantly(words), !handleMacroCommand(words), !replayMacro(words), !replayLearned(words) { line.moved(); begin(words, gate: Gate(open: true)) }
            }
        } else if work == nil || early != nil, Self.plain(early?.words ?? "") != Self.plain(words) {
            // Still talking: what was started for half a sentence is dropped.
            if let early { early.gate.shut(); self.early = nil; work?.cancel(); work = nil }
            if ahead == nil, work == nil, setup.eager, let app = PhoneMove.opening(words) { open(ahead: app) }
            guard setup.eager, heard.finished >= 0.55, quick != Self.plain(words) else { return }
            quietAt = microphone.lastLoud
            if instantly(words) { quick = Self.plain(words); return }
            let gate = Gate(open: false)
            early = (words, gate)
            begin(words, gate: gate, keep: true)
        }
    }
    /// Replies are read out loud, and the shared microphone hears them too.
    private var spoken = [(words: Set<String>, until: Double)]()
    private func echoes(_ heard: String) -> Bool {
        spoken.removeAll { $0.until < now }
        let words = Self.words(heard)
        guard words.count >= 2 else { return false }
        return spoken.contains { reply in words.filter(reply.words.contains).count * 4 >= words.count * 3 }
    }
    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    private static func plain(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }

    private func begin(_ words: String, gate: Gate, keep: Bool = false) {
        if !keep { early = nil }
        cancelActiveGesture()
        work?.cancel()
        let before = work
        work = Task { [weak self] in
            await before?.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            ignored = false
            await serve(words, gate: gate)
            if !Task.isCancelled, !ignored { workedAt = now }
            if !Task.isCancelled { work = nil }
        }
    }

    /// "In Safari, look up…" can open Safari before the sentence ends. Opening
    /// an app changes nothing, and a name that isn't an app does nothing.
    private func open(ahead app: String) {
        counters["ahead", default: 0] += 1
        let started = now
        ahead = (app, Task { [weak self] in
            let ok = await self?.deliver([.open(app)]) == true
            if let self { timings.append(String(format: "opened %@ while listening: %@ after %.2fs", app, ok ? "yes" : "no", now - started)) }
            return ok
        })
    }
    /// "Open Maps" or "go home" needs no model. Only a whole sentence counts,
    /// and not as the answer to a question.
    private func instantly(_ words: String) -> Bool {
        guard setup.instant, !line.waiting, let gesture = PhoneMove.instant(words) else { return false }
        counters["instant", default: 0] += 1
        let started = now
        cancelActiveGesture()
        work?.cancel()
        let before = work
        let beforeFP = currentFingerprint()
        work = Task { [weak self] in
            await before?.value
            guard let self, !Task.isCancelled else { return }
            guard await confirmIfSensitive(words) else {
                if !Task.isCancelled { workedAt = now; work = nil }
                return
            }
            let movedAt = now
            let ok = await deliver([gesture])
            if ok { await settle(since: movedAt, least: 0.15, most: 0.85, rest: 0.12) }
            noteMasterVerification(
                PostActionVerifier.fromDelta(before: beforeFP, after: currentFingerprint(), delivered: ok),
                words: words
            )
            timings.append(String(format: "instant %@ %.2fs after the voice, took %.2fs", ok ? "done" : "failed", started - quietAt, now - started))
            if ok {
                history.append(["role": "user", "content": "The owner says: " + words + "\n(Mobile Dive already did that by itself.)"])
                history.append(["role": "assistant", "content": "OK."])
                onStep?(.success)
            } else if !Task.isCancelled { await serve(words, gate: Gate(open: true)) }
            if !Task.isCancelled { workedAt = now; work = nil }
        }
        return true
    }
    private var quick = ""

    /// Replays a locally verified trajectory in 0 tokens before calling any LLM.
    /// Verifies post-gesture visual delta and falls back cleanly to the LLM on failure.
    private func replayLearned(_ words: String) -> Bool {
        guard TrajectoryChoice.enabled, !line.waiting else { return false }
        let beforeImage = capture?.latestFrame
        let beforeFP = beforeImage.map { FrameDelta.fingerprint($0) }
        guard TrajectoryStore.shared.storageOK else { counters["trajectory-suspended", default: 0] += 1; return false }
        guard let entry = TrajectoryStore.shared.match(utterance: words, screenHash: beforeFP?.hash) else { return false }
        // Two verified trajectories that would do different things: let the model decide.
        guard !TrajectoryStore.shared.learnedAmbiguity(utterance: words, screenHash: beforeFP?.hash) else {
            counters["trajectory-ambiguous", default: 0] += 1
            return false
        }
        let gestures: [Gesture]
        switch entry.action.toPhoneMove() {
        case .tap(let x, let y): gestures = [.tap(x, y)]
        case .hold(let x, let y, let seconds): gestures = [.hold(x, y, seconds)]
        case .taps(let points): gestures = points.map { .tap($0.x, $0.y) }
        case .gestures(let list) where !list.isEmpty: gestures = list
        default: return false
        }
        let started = now
        cancelActiveGesture()
        work?.cancel()
        let before = work
        work = Task { [weak self] in
            await before?.value
            guard let self, !Task.isCancelled else { return }
            guard await confirmIfSensitive(words) else {
                if !Task.isCancelled { workedAt = now; work = nil }
                return
            }
            let movedAt = now
            let ok = await deliver(gestures)
            if ok {
                let jumped = gestures.contains(where: \.navigation)
                await settle(since: movedAt, least: jumped ? 0.25 : 0.15, most: jumped ? 1.4 : 0.85, rest: 0.12)
            }
            guard !Task.isCancelled else { return }
            let delta: DeltaResult
            if ok, let beforeFP, let afterImage = capture?.latestFrame {
                let afterFP = await Task.detached(priority: .userInitiated) { FrameDelta.fingerprint(afterImage) }.value
                delta = FrameDelta.compare(beforeFP, afterFP)
            } else {
                delta = DeltaResult(changed: false, score: 0, beforeHash: beforeFP?.hash ?? "", afterHash: "")
            }
            TrajectoryStore.shared.recordReplayOutcome(id: entry.id, delta: delta)
            if ok {
                noteMasterVerification(
                    PostActionVerifier.fromDelta(before: beforeFP, after: currentFingerprint(), delivered: true),
                    words: words
                )
            } else {
                noteMasterVerification(PostActionVerifier.callback(succeeded: false, detail: "trajectory replay not delivered"), words: words)
            }
            timings.append(String(format: "trajectory %@ %.2fs after voice (delta=%.3f)",
                                  ok && delta.changed ? "replayed" : "fallback", now - started, delta.score))
            if ok && delta.changed {
                counters["trajectory-replay", default: 0] += 1
                history.append(["role": "user", "content": "The owner says: " + words + "\n(Mobile Dive replayed a verified local trajectory in 0 tokens.)"])
                history.append(["role": "assistant", "content": "OK."])
                onStep?(.success)
            } else if !Task.isCancelled {
                counters["trajectory-fallback", default: 0] += 1
                await serve(words, gate: Gate(open: true))
            }
            if !Task.isCancelled { workedAt = now; work = nil }
        }
        return true
    }

    // MARK: Sensitive actions ("le bot prépare, l'humain décide")

    private var confirmedRequests = Set<String>()

    private var languageCode: String { String(VoiceLanguage.current.rawValue.prefix(2)) }

    /// Asks the owner before a sensitive intent (send, post, buy/pay, install, delete) is carried out.
    /// Returns false when the owner refuses or does not answer: nothing is sent.
    private func confirmIfSensitive(_ words: String, step: Step? = nil) async -> Bool {
        guard let kind = SafetyGate.confirmationNeeded(enabled: SafetyChoice.enabled, utterance: words,
                                                       actionName: step?.name, arguments: step?.arguments) else { return true }
        if confirmedRequests.contains(words) { return true }
        counters["sensitive-asked", default: 0] += 1
        let allowed = await consent(SafetyGate.question(kind, utterance: words, language: languageCode))
        if allowed { confirmedRequests.insert(words); counters["sensitive-confirmed", default: 0] += 1 }
        else {
            counters["sensitive-refused", default: 0] += 1
            tell(languageCode == "fr" ? "D’accord, je ne fais rien." : languageCode == "es" ? "De acuerdo, no hago nada." : "OK, I won't do it.")
        }
        return allowed && !Task.isCancelled
    }

    private func sensitiveRefusal(words: String, step: Step) async -> String? {
        guard SafetyGate.confirmationNeeded(enabled: SafetyChoice.enabled, utterance: words, actionName: step.name, arguments: step.arguments) != nil else { return nil }
        return await confirmIfSensitive(words, step: step) ? nil : "The owner did not confirm this sensitive action. Don't do it."
    }


    // MARK: M5 Set-of-Mark numbered overlay (0 tokens)

    private func handleSetOfMark(_ words: String) -> Bool {
        guard SetOfMarkChoice.enabled, !line.waiting, let command = SetOfMarkRegistry.parse(words) else { return false }
        let registry = SetOfMarkRegistry.shared
        switch command {
        case .show:
            registry.setVisible(true)
            counters["som-show", default: 0] += 1
            cancelActiveGesture()
            work?.cancel()
            tell(languageCode == "fr" ? "Numéros affichés." : languageCode == "es" ? "Números visibles." : "Numbers shown.")
            return true
        case .hide:
            registry.setVisible(false)
            counters["som-hide", default: 0] += 1
            cancelActiveGesture()
            work?.cancel()
            tell(languageCode == "fr" ? "Numéros masqués." : languageCode == "es" ? "Números ocultos." : "Numbers hidden.")
            return true
        case .tap(let index):
            let latest = capture?.latestFrame
            let currentHash = latest.map { FrameDelta.fingerprint($0).hash } ?? ""
            let currentSize = SurfaceSize(width: Double(latest?.width ?? 0), height: Double(latest?.height ?? 0))
            let resolution = registry.resolve(
                index: index,
                currentFrameHash: currentHash,
                currentSurface: currentSize,
                safetyEnabled: SafetyChoice.enabled
            )
            switch resolution {
            case .resolved(let target, let tapX, let tapY, let sensitive):
                counters["som-tap", default: 0] += 1
                cancelActiveGesture()
                work?.cancel()
                let before = work
                work = Task { [weak self] in
                    await before?.value
                    guard !Task.isCancelled, let self else { return }
                    if let sensitive {
                        let promptText = target.label ?? "#\(target.index)"
                        let allowed = await self.consent(SafetyGate.question(sensitive, utterance: promptText, language: self.languageCode))
                        guard allowed, !Task.isCancelled else {
                            self.counters["som-sensitive-refused", default: 0] += 1
                            self.tell(self.languageCode == "fr" ? "D’accord, je ne touche pas au numéro \(index)." : self.languageCode == "es" ? "De acuerdo, no pulso el número \(index)." : "OK, I won't tap number \(index).")
                            self.work = nil
                            return
                        }
                    }
                    let beforeFP = self.currentFingerprint()
                    let movedAt = self.now
                    let ok = await self.deliver([.tap(tapX, tapY)])
                    if ok { await self.settle(since: movedAt, least: 0.15, most: 0.85, rest: 0.12) }
                    self.noteMasterVerification(
                        PostActionVerifier.fromDelta(before: beforeFP, after: self.currentFingerprint(), delivered: ok),
                        words: words
                    )
                    self.history.append(["role": "user", "content": "The owner says: " + words + "\n(Mobile Dive tapped Set-of-Mark #\(index) in 0 tokens.)"])
                    self.history.append(["role": "assistant", "content": ok ? "OK." : "Tap failed."])
                    self.onStep?(ok ? .success : .failed)
                    if !Task.isCancelled { self.workedAt = self.now; self.work = nil }
                }
                return true
            case .staleFrame, .rotatedSurface:
                counters["som-stale", default: 0] += 1
                tell(languageCode == "fr" ? "L’écran a changé, numéros expirés." : languageCode == "es" ? "La pantalla cambió, números caducados." : "Screen changed, numbers expired.")
                return true
            case .notFound:
                return false
            }
        }
    }

    // MARK: M5 Zero-Vision Shortcuts & a-Shell mini Bridge (0 tokens)

    private func handleShortcutsBridge(_ words: String) -> Bool {
        guard ShortcutsChoice.enabled, !line.waiting, let command = ShortcutsBridge.parse(words) else { return false }
        guard let url = ShortcutsBridge.url(for: command) else { return false }
        counters["bridge-command", default: 0] += 1
        cancelActiveGesture()
        work?.cancel()
        let before = work
        work = Task { [weak self] in
            await before?.value
            guard !Task.isCancelled, let self else { return }
            if case .piloesFeedback(let confirmed, let missionId, let note) = command {
                let store = MasterFeedbackStore.shared
                let explicit = missionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let result: VoteAttributionResult
                if !explicit.isEmpty && !MissionAttribution.isUnattributed(explicit) {
                    result = store.recordHumanVoteForMission(missionId: explicit, confirmed: confirmed, note: note)
                } else {
                    // Never fabricate a "voice-<timestamp>" identifier: attribute to the latest real attempt.
                    result = store.recordHumanVoteForLatestAttempt(confirmed: confirmed)
                }
                let vote = confirmed ? "Oui" : "Non"
                let lang = self.languageCode
                switch result {
                case .recorded(let attempt):
                    self.tell(lang == "fr" ? "Vote \(vote) attribué à la mission \(attempt.missionId)." : lang == "es" ? "Voto \(vote) atribuido a la misión \(attempt.missionId)." : "Vote \(vote) attributed to mission \(attempt.missionId).")
                case .noPendingAttempt:
                    self.tell(lang == "fr" ? "Aucune mission récente n’attend de vote Oui / Non." : lang == "es" ? "Ninguna misión reciente espera un voto Sí / No." : "No recent mission is awaiting a Yes / No vote.")
                case .alreadyVoted:
                    self.tell(lang == "fr" ? "Cette mission a déjà reçu un vote Oui / Non." : lang == "es" ? "Esta misión ya recibió un voto Sí / No." : "This mission already received a Yes / No vote.")
                case .rejectedUnattributed:
                    self.tell(lang == "fr" ? "Vote ignoré : identifiant de mission non attribuable." : lang == "es" ? "Voto ignorado: identificador de misión no atribuible." : "Vote ignored: unattributable mission identifier.")
                }
            }
            let gate = ShortcutsBridge.requiresSafetyGate(command, enabled: SafetyChoice.enabled)
            if gate.needsConfirm, let reason = gate.reason {
                let allowed = await self.consent(ShortcutsBridge.confirmationQuestion(for: command, reason: reason, language: self.languageCode))
                guard allowed, !Task.isCancelled else {
                    self.counters["bridge-sensitive-refused", default: 0] += 1
                    self.tell(self.languageCode == "fr" ? "D’accord, commande annulée." : self.languageCode == "es" ? "De acuerdo, comando cancelado." : "OK, command canceled.")
                    self.work = nil
                    return
                }
            }
            let opened = await ShortcutsBridge.open(url)
            // Opening a shortcut is not proof it finished: only a failed open is a verified failure.
            if !opened {
                self.noteMasterVerification(
                    PostActionVerifier.callback(succeeded: false, detail: "Shortcuts / a-Shell bridge did not open"),
                    words: words
                )
            }
            self.history.append(["role": "user", "content": "The owner says: " + words + "\n(Mobile Dive launched zero-vision bridge in 0 tokens.)"])
            self.history.append(["role": "assistant", "content": opened ? "OK." : "Bridge unavailable."])
            self.onStep?(opened ? .success : .failed)
            if !Task.isCancelled { self.workedAt = self.now; self.work = nil }
        }
        return true
    }

    // MARK: Named macros ("Regarde-moi faire")

    /// Handles teaching / finishing / forgetting a named macro. True when the sentence was a macro command.
    private func handleMacroCommand(_ words: String) -> Bool {
        guard TrajectoryChoice.enabled, !line.waiting, let command = MacroVoice.parse(words) else { return false }
        let store = TrajectoryStore.shared
        let language = VoiceLanguage.current.rawValue
        let reply: String
        switch command {
        case .teach(let name):
            if let saved = store.beginTeaching(name, language: language) {
                reply = "Macro « \(saved.displayName) » enregistrée (\(saved.steps.count) geste\(saved.steps.count > 1 ? "s" : ""))."
            } else if case .teach = command, store.lastDemonstration() == nil || name.isEmpty && store.armedMacroName == nil {
                reply = "Je regarde. Fais la suite d’actions, puis dis « c’est bon »."
            } else {
                reply = "Je regarde. Fais la suite d’actions, puis dis « c’est bon »."
            }
        case .finishTeaching:
            guard store.armedMacroName != nil else { return false }
            if let saved = store.finishTeaching(language: language) {
                reply = "Macro « \(saved.displayName) » enregistrée (\(saved.steps.count) geste\(saved.steps.count > 1 ? "s" : ""))."
            } else {
                reply = "Je n’ai vu aucune action à enregistrer."
            }
        case .cancelTeaching:
            guard store.armedMacroName != nil else { return false }
            store.cancelTeaching()
            reply = "Enregistrement de la macro annulé."
        case .forget(let name):
            guard store.forgetMacro(name: name) else { return false }
            reply = "Macro « \(name) » oubliée."
        case .run:
            return false
        }
        counters["macro-command", default: 0] += 1
        cancelActiveGesture()
        work?.cancel()
        tell(reply)
        history.append(["role": "user", "content": "The owner says: " + words])
        history.append(["role": "assistant", "content": reply])
        return true
    }

    private func finishDemonstration(_ steps: [ChainGesture], hash: String, broken: Bool) {
        guard !broken, !steps.isEmpty else { return }
        let store = TrajectoryStore.shared
        store.rememberDemonstration(steps, screenHashBefore: hash, language: VoiceLanguage.current.rawValue)
        if store.armedMacroName != nil { store.appendDemonstrated(steps, screenHashBefore: hash) }
    }

    /// Replays a named macro (1 to 5 gestures) in 0 tokens through the bounded ReplayChain,
    /// verifying the visual delta after every step and aborting on any doubt.
    private func replayMacro(_ words: String) -> Bool {
        guard TrajectoryChoice.enabled, !line.waiting else { return false }
        let store = TrajectoryStore.shared
        var name = VoiceText.normalize(words)
        if case .run(let explicit)? = MacroVoice.parse(words) { name = explicit }
        let beforeImage = capture?.latestFrame
        let beforeFP = beforeImage.map { FrameDelta.fingerprint($0) }
        let macro: TrajectoryMacro
        switch store.lookupMacro(name: name, screenHash: beforeFP?.hash) {
        case .found(let found): macro = found
        case .none: return false
        case .ambiguous, .storageError, .expired:
            counters["macro-refused", default: 0] += 1
            return false
        }
        guard let savedAt = ReplayPolicy.parseISO(macro.timestamp),
              var chain = ReplayChain(macro.steps, savedAt: savedAt, ttl: ReplayPolicy.ttl) else { return false }
        let started = now
        let startView = view
        cancelActiveGesture()
        work?.cancel()
        let before = work
        work = Task { [weak self] in
            await before?.value
            guard let self, !Task.isCancelled else { return }
            guard await confirmIfSensitive(words) else {
                if !Task.isCancelled { workedAt = now; work = nil }
                return
            }
            var previousFP = beforeFP
            var abort: ChainAbort?
            while !chain.completed, !chain.stopped {
                if Task.isCancelled || !alive { chain.stop(Task.isCancelled ? .interrupted : .permissionWithdrawn); break }
                let image = capture?.latestFrame
                let fp = image.map { FrameDelta.fingerprint($0) }
                let size = SurfaceSize(width: Double(image?.width ?? 0), height: Double(image?.height ?? 0))
                let observation = ChainObservation(surface: String(view), screenHash: fp?.hash ?? "", size: size,
                                                   tick: ProcessInfo.processInfo.systemUptime,
                                                   permitted: alive && perform != nil,
                                                   storageOK: store.storageOK)
                var proposed: ChainProposal?
                switch chain.next(observation) {
                case .success(let p): proposed = p
                case .failure(let why): abort = why
                }
                guard let proposal = proposed else { break }
                guard let gesture = proposal.gesture.deviceGesture(), proposal.gesture.fitsCurrentSurface(size) else {
                    chain.stop(.invalidStep); abort = .invalidStep; break
                }
                let movedAt = now
                let ok = await deliver([gesture])
                let jumped = gesture.navigation
                if ok { await settle(since: movedAt, least: jumped ? 0.25 : 0.15, most: jumped ? 1.4 : 0.85, rest: 0.12) }
                let afterImage = capture?.latestFrame
                let afterFP = afterImage.map { FrameDelta.fingerprint($0) }
                let delta: DeltaResult
                if ok, let previousFP, let afterFP { delta = FrameDelta.compare(previousFP, afterFP) }
                else { delta = .unchanged }
                // A navigation step may legitimately change the view; any other view change is a surface change.
                let surface = jumped || view == startView ? String(startView) : String(view)
                let after = ChainObservation(surface: surface, screenHash: afterFP?.hash ?? "",
                                             size: SurfaceSize(width: Double(afterImage?.width ?? 0), height: Double(afterImage?.height ?? 0)),
                                             tick: ProcessInfo.processInfo.systemUptime,
                                             permitted: alive && perform != nil,
                                             storageOK: store.storageOK,
                                             interrupted: Task.isCancelled || !ok)
                if case .failure(let why) = chain.check(after, visualChanged: delta.changed, interrupted: Task.isCancelled || !ok) {
                    abort = why
                    break
                }
                previousFP = afterFP
            }
            guard !Task.isCancelled else { return }
            if chain.completed {
                noteMasterVerification(
                    PostActionVerifier.callback(succeeded: true, detail: "macro replay completed with a visual delta after every step"),
                    words: words
                )
                store.recordMacroOutcome(id: macro.id, success: true)
                counters["macro-replay", default: 0] += 1
                timings.append(String(format: "macro %@ replayed %d steps in 0 tokens, %.2fs", macro.displayName, chain.finishedSteps, now - started))
                history.append(["role": "user", "content": "The owner says: " + words + "\n(Mobile Dive replayed the saved macro in 0 tokens.)"])
                history.append(["role": "assistant", "content": "OK."])
                onStep?(.success)
            } else {
                let why = abort ?? chain.abortReason ?? .interrupted
                counters["macro-abort-" + why.rawValue, default: 0] += 1
                timings.append("macro \(macro.displayName) aborted: \(why.rawValue) after \(chain.finishedSteps) step(s)")
                if chain.finishedSteps == 0, why != .interrupted {
                    await serve(words, gate: Gate(open: true))
                } else {
                    noteMasterVerification(
                        PostActionVerifier.callback(succeeded: false, detail: "macro replay aborted: " + why.rawValue),
                        words: words
                    )
                    store.recordMacroOutcome(id: macro.id, success: false)
                    onStep?(.failed)
                }
            }
            if !Task.isCancelled { workedAt = now; work = nil }
        }
        _ = chain
        return true
    }

    // MARK: Working

    private struct Step { var id = ""; var name = ""; var arguments = ""; var done = false }
    private struct Outcome { let step: Step; let ok: Bool; let note: String }

    private func serve(_ words: String, gate: Gate) async {
        if quietAt == 0 { quietAt = now }
        var opened = ""
        if let ahead, await ahead.done.value { opened = "\n(You already opened \(ahead.app) while they were talking.)" }
        let request: [String: Any] = ["role": "user", "content": "The owner says: " + words + opened]
        var before = 0.0
        var kept = false, finished = false
        defer {
            // A request the owner talked over is closed, so it isn't taken up again.
            if kept, !finished { history.append(["role": "assistant", "content": "I stopped there, because the owner said something new."]) }
        }
        func keep() { if !kept { kept = true; history.append(request) } }
        var talked = false
        var actedAt: Double?, restarts = 0
        var lastDelta: DeltaResult?
        var missionBeforeFP: FrameFingerprint?
        var missionCompared = false
        var missionMoved = false
        var demoSteps = [ChainGesture]()
        var demoHash = ""
        var demoBroken = false
        defer { finishDemonstration(demoSteps, hash: demoHash, broken: demoBroken) }
        defer {
            // M5.1: only a real comparison of captured frames before and after the gestures counts.
            if missionMoved, missionCompared {
                noteMasterVerification(
                    PostActionVerifier.fromDelta(before: missionBeforeFP, after: currentFingerprint(), delivered: true),
                    words: words
                )
            }
        }
        for turn in 0..<50 {
            guard active, !Task.isCancelled else { return }
            // After one start-over the screen has to rest, or a long animation
            // would cost a request for every frame.
            if turn > 0 || now - changedAt < 0.13 { await settle(since: changedAt - 0.001, least: 0, most: restarts > 0 ? 1.5 : 0.5, rest: restarts > 0 ? 0.22 : 0.12) }
            guard let captured = await picture(after: actedAt, delta: lastDelta) else { try? await Task.sleep(for: .milliseconds(100)); continue }
            let picture = captured.message
            let beforeFP = captured.fingerprint
            if missionBeforeFP == nil { missionBeforeFP = beforeFP }
            lastDelta = nil
            let asked = now
            var steps = [Step](), outcomes = [Outcome](), text = "", first = 0.0
            var moved = 0.0, jumped = false, patience = 0.0, over = false
            func act(_ index: Int) async -> Bool {
                guard !steps[index].done else { return true }
                steps[index].done = true
                if first == 0 { first = now; answers += 1 }
                // Nothing touches the phone until the owner has really finished.
                guard await gate.wait(), active, !Task.isCancelled else { return false }
                keep()
                let step = steps[index]
                if outcomes.contains(where: { !$0.ok }) || jumped {
                    outcomes.append(Outcome(step: step, ok: false, note: "Not done yet. Look at the new screen first."))
                    return true
                }
                let result = await carryOut(step, words: words, first: index == 0, moved: &moved, jumped: &jumped, patience: &patience, over: &over)
                guard !Task.isCancelled else { return false }
                outcomes.append(result)
                return true
            }
            do {
                for try await piece in try ask(history + (kept ? [] : [request]) + [picture], watch: restarts == 0) {
                    if let words = piece.text { text += words }
                    for call in piece.calls {
                        while steps.count <= call.index { steps.append(Step()) }
                        // A new step means the one before is complete.
                        for index in 0..<call.index { guard await act(index) else { return } }
                        if let id = call.id, !id.isEmpty { steps[call.index].id = id }
                        steps[call.index].name += call.name ?? ""
                        steps[call.index].arguments += call.arguments ?? ""
                        if steps[call.index].arguments.hasSuffix("}"),
                           (try? JSONSerialization.jsonObject(with: Data(steps[call.index].arguments.utf8))) != nil {
                            guard await act(call.index) else { return }
                        }
                    }
                }
                for index in steps.indices { guard await act(index) else { return } }
            } catch is CancellationError { return } catch is Moved {
                // The screen went on changing after the picture. Nothing was done yet.
                restarts += 1
                counters["restarted", default: 0] += 1
                actedAt = nil
                continue
            } catch {
                guard active, !Task.isCancelled else { return }
                errors += 1
                strikes += 1
                counters["hands-failed", default: 0] += 1
                let refusal = error as? Refusal
                onTrouble?("hands \(refusal?.status ?? (error as NSError).code)")
                // Worth asking again. A refused key or used-up credit isn't.
                if let refusal, [401, 402, 403].contains(refusal.status) || strikes > 8 { mayRejoin = false; onError?(refusal.fault); return }
                try? await Task.sleep(for: .milliseconds(300))
                if steps.isEmpty { continue }
            }
            restarts = 0
            strikes = 0
            guard await gate.wait(), active, !Task.isCancelled else { return }
            keep()
            let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
            timings.append(String(format: "%@: asked %.2fs after the voice, first step %.2fs, all %.2fs", steps.isEmpty ? "words" : steps.map(\.name).joined(separator: "+"),
                                  asked - quietAt, (first == 0 ? now : first) - asked, now - asked))
            if timings.count > 200 { timings.removeFirst(100) }
            if turn == 0 { requests += 1; firsts.append((first == 0 ? now : first) - quietAt) } else if before > 0 { paces.append((first == 0 ? now : first) - before) }
            before = first == 0 ? now : first
            if steps.isEmpty {
                // Plain words are an answer too.
                history.append(["role": "assistant", "content": said.isEmpty ? "Done." : said])
                if !said.isEmpty, !talked { tell(said) }
                finished = true
                return
            }
            history.append(["role": "assistant", "content": said, "tool_calls": steps.map {
                ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments.isEmpty ? "{}" : $0.arguments]] as [String: Any]
            }])
            for outcome in outcomes {
                if outcome.step.name == "reply" { talked = true }
                history.append(["role": "tool", "tool_call_id": outcome.step.id, "content": (outcome.ok ? "ok. " : "failed. ") + outcome.note])
            }
            if history.count > 160 { trim() }
            // An answer ends the request. A word on the way, sent with other steps, doesn't.
            if over, moved == 0 { finished = true; return }
            if moved > 0 {
                missionMoved = true
                onStep?(outcomes.allSatisfy(\.ok) ? .success : .failed)
                // The model needs about a second, and a screen that is still moving
                // starts it over. So ask early rather than wait for certainty.
                await settle(since: moved, least: jumped ? 0.3 : 0.12, most: jumped ? 2.2 : 1.2)
                // No captured frame after the gesture means no visual change can be verified.
                var delta = DeltaResult.unchanged
                if let afterImage = capture?.latestFrame {
                    let afterFP = await Task.detached(priority: .userInitiated) { FrameDelta.fingerprint(afterImage) }.value
                    delta = FrameDelta.compare(beforeFP, afterFP)
                    lastDelta = delta
                    missionCompared = true
                    if !delta.changed { counters["delta-unchanged", default: 0] += 1 }
                    if turn == 0,
                       steps.count == 1,
                       outcomes.first?.ok == true,
                       let step = steps.first,
                       TrajectoryAction.isReplayable(name: step.name) {
                        let args = step.arguments.isEmpty ? "{}" : step.arguments
                        let size = shown?.size ?? (1000, 1000)
                        let action = TrajectoryAction(
                            name: step.name,
                            arguments: args,
                            pixels: hands.pixels,
                            width: size.0,
                            height: size.1,
                            screenIndependent: TrajectoryAction.isScreenIndependent(name: step.name, arguments: args)
                        )
                        TrajectoryStore.shared.record(
                            utterance: words,
                            language: VoiceLanguage.current.rawValue,
                            screenHashBefore: beforeFP.hash,
                            action: action,
                            delta: delta
                        )
                    }
                }
                // Demonstration for named macros: every successful, visually verified replayable step, in order.
                if delta.changed, !demoBroken {
                    for (step, outcome) in zip(steps, outcomes) where outcome.ok && TrajectoryAction.isReplayable(name: step.name) {
                        let args = step.arguments.isEmpty ? "{}" : step.arguments
                        let size = shown?.size ?? (1000, 1000)
                        let action = TrajectoryAction(name: step.name, arguments: args, pixels: hands.pixels, width: size.0, height: size.1,
                                                      screenIndependent: TrajectoryAction.isScreenIndependent(name: step.name, arguments: args))
                        let gestures = action.chainGestures()
                        if gestures.isEmpty { continue }
                        if demoSteps.isEmpty { demoHash = beforeFP.hash }
                        if demoSteps.count + gestures.count > ReplayChain.stepRange.upperBound { demoBroken = true; break }
                        demoSteps.append(contentsOf: gestures)
                    }
                } else if moved > 0, !delta.changed {
                    demoBroken = true
                }
            }
            if patience > 0 { await change(within: patience) }
            actedAt = moved > 0 ? moved : nil
        }
        finished = true
        tell("That took too many steps, so I stopped.")
    }
    /// Old requests go first, and a result never without its step.
    private func trim() {
        var rest = Array(history.suffix(90))
        while let first = rest.first, first["role"] as? String != "user" { rest.removeFirst() }
        history = rest
    }
    private func tell(_ words: String) {
        line.said(words, question: words.hasSuffix("?"))
        if SpeechChoice.aloud {
            let said = Self.words(words)
            spoken.append((Set(said), now + 5 + 0.5 * Double(said.count)))
        }
        onAnswer?(String(words.prefix(2048)))
    }

    private func carryOut(_ step: Step, words: String, first: Bool, moved: inout Double, jumped: inout Bool, patience: inout Double, over: inout Bool) async -> Outcome {
        let known = ["tap", "press_and_hold", "scroll", "type_text", "open_app", "press", "drag", "wait", "reply", "confirm", "hang_up", "ignore"].contains(step.name)
        counters[known ? step.name : "other", default: 0] += 1
        func outcome(_ ok: Bool, _ note: String = "") -> Outcome { Outcome(step: step, ok: ok, note: note) }
        let move = PhoneMove.read(step.name, step.arguments.isEmpty ? "{}" : step.arguments, size: hands.pixels ? shown?.size ?? (1000, 1000) : (1000, 1000))
        switch move {
        case .tap, .hold, .taps, .gestures:
            if let refusal = await sensitiveRefusal(words: words, step: step) { return outcome(false, refusal) }
        default: break
        }
        switch move {
        case .refused(let why): return outcome(false, why)
        case .ignore: over = true; ignored = true; return outcome(true)
        case .reply(let text):
            tell(text)
            over = true
            return outcome(true, "The owner got it.")
        case .confirm(let question):
            return outcome(true, await consent(question) ? "The owner allows it." : "The owner says no. Don't do it.")
        case .hangUp(let quoted):
            if PhoneMove.farewell(quoted, heard: words), line.mayHangUp() { over = true; onHangup?(); return outcome(true) }
            return outcome(false, "The owner didn't ask to end the call.")
        case .look(let seconds): patience = seconds; return outcome(true)
        case .tap(let x, let y):
            #if DEBUG
            timings.append("tap \(step.arguments)")
            #endif
            if let why = outdated(x, y, first: first) { counters["moved", default: 0] += 1; return outcome(false, why) }
            moved = now
            return await deliver([.tap(x, y)]) ? outcome(true) : outcome(false, "The tap didn't arrive.")
        case .hold(let x, let y, let seconds):
            if let why = outdated(x, y, first: first) { counters["moved", default: 0] += 1; return outcome(false, why) }
            moved = now
            return await deliver([.hold(x, y, seconds)]) ? outcome(true) : outcome(false, "It didn't arrive.")
        case .taps(let points):
            for (index, point) in points.enumerated() {
                if let why = outdated(point.x, point.y, first: first && index == 0) {
                    counters["moved", default: 0] += 1
                    return outcome(false, index == 0 ? why : "Only the first \(index) taps were done. " + why)
                }
                moved = now
                guard await deliver([.tap(point.x, point.y)]) else { return outcome(false, "Only the first \(index) taps arrived.") }
            }
            return outcome(true)
        case .gestures(let gestures):
            var at = now
            if gestures.contains(where: \.navigation) { jumped = true }
            let ok = await deliver(gestures) { at = $0 }
            moved = at
            return ok ? outcome(true) : outcome(false, step.name == "open_app" ? "No app opened under that name. Try search." : "It didn't arrive.")
        }
    }

    private func deliver(_ gestures: [Gesture], each: (Double) -> Void = { _ in }) async -> Bool {
        for gesture in gestures {
            let safeGesture = gesture.staying
            // Nothing was sent yet, so waiting for a repair is safe.
            if !safeGesture.navigation {
                let limit = now + 6
                while alive, clear?() == false, now < limit, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(60)) }
            }
            each(now)
            guard safeGesture.valid, alive, !Task.isCancelled, let perform else { return false }
            let task = Task<Bool, Never> { (try? await perform(safeGesture)) == true }
            gestureTask = task
            let delivered = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            if gestureTask == task { gestureTask = nil }
            guard delivered, !Task.isCancelled else { counters["undelivered", default: 0] += 1; return false }
        }
        return true
    }

    /// A tap was chosen on one picture. If that part of the screen looks
    /// different now, the tap would land on something else.
    private func outdated(_ x: Double, _ y: Double, first: Bool) -> String? {
        guard let shown, let current = capture?.latestFrame else { return "There is no picture of the screen yet." }
        if shown.view != view { return "Another app or page came to the front. Look at the new screen." }
        guard !excused, let change = ScreenPatch.change(shown.image, current, x: x, y: y) else { excused = false; return nil }
        // A pressed key lights up for a moment, so later taps allow for more.
        guard change > (first ? 34 : 70) else { return nil }
        // Something that keeps moving can't block the same tap twice.
        excused = true
        return "The screen changed there before the tap. Look at the new screen."
    }

    private func consent(_ question: String) async -> Bool {
        let request = OwnerAsk(["text": question])
        asked = (request.id, nil)
        defer { asked = nil; onAsked?(request) }
        guard await onAsk?(request) == true else { return false }
        let end = now + 90
        while asked?.yes == nil, now < end, active, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(40)) }
        return asked?.yes == true && active
    }

    // MARK: Screen

    private func follow() async {
        guard let capture, capture.lastFrameAt != seenAt, let image = capture.latestFrame else { return }
        let at = capture.lastFrameAt, before = seen
        seenAt = at
        let next = await Task.detached(priority: .userInitiated) { ScreenPatch.outline(image) }.value
        guard !next.isEmpty else { return }
        // The screen arrives, even while nobody asks for anything.
        onFrame?()
        // iOS draws a pulsing dot while the screen is shared, so a new frame alone says nothing.
        if ScreenPatch.differs(before, next) { changedAt = at; seen = next }
    }
    private func settle(since: Double, least: Double, most: Double, rest: Double = 0.12) async {
        while active, !Task.isCancelled {
            let spent = now - since
            if spent >= most * slack { return }
            // A frame from before the step says nothing about after it.
            let still = now - changedAt >= rest && seenAt > since
            // Nothing moved at all: it may only be slow to start.
            if spent >= least, still, changedAt >= since || spent >= least + 0.25 { return }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }
    /// Waits for a loading page to show something new.
    private func change(within seconds: Double) async {
        let start = now
        while active, !Task.isCancelled, now - start < seconds {
            if changedAt > start { await settle(since: changedAt, least: 0.15, most: 1); return }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }
    /// `step` is when the last step was sent, if the picture is to show its result.
    private func picture(after step: Double? = nil, delta: DeltaResult? = nil) async -> (message: [String: Any], fingerprint: FrameFingerprint)? {
        guard let capture, let image = capture.latestFrame, ScreenFrame.hasContrast(image) else { return nil }
        let view = view, side = setup.tuning.side ?? 1024
        let rendered = await Task.detached(priority: .userInitiated) {
            (ScreenPatch.photo(image, tall: side), FrameDelta.fingerprint(image))
        }.value
        guard let photo = rendered.0 else { return nil }
        shown = (image, view, (Double(photo.width), Double(photo.height)))
        counters["pictures", default: 0] += 1
        var label = (hands.pixels ? "The screen now, \(photo.width) by \(photo.height) pixels" : "The screen now")
            + (step.map { changedAt < $0 } == true ? ". Nothing on it changed since your last step, so it may still be loading:" : ":")
        if let hint = delta?.modelHint {
            label += "\n" + hint
        }
        let message: [String: Any] = ["role": "user", "content": [
            ["type": "text", "text": label],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + photo.data.base64EncodedString()]],
        ] as [[String: Any]]]
        return (message, rendered.1)
    }

    // MARK: Model

    private struct Piece { struct Call { let index: Int; let id: String?; let name: String?; let arguments: String? }; var text: String?; var calls = [Call]() }

    private(set) var spent = 0.0

    /// The screen changed after the picture, before the first step was chosen.
    private struct Moved: Error {}

    /// With `watch`, a screen that moves on ends this with `Moved`, so a new
    /// picture can go out at once instead of an answer to an old one.
    private func ask(_ messages: [[String: Any]], watch: Bool) throws -> AsyncThrowingStream<Piece, Error> {
        if setup.isEmbeddedGGUF {
            return askEmbeddedGGUF(messages, watch: watch)
        }
        let endpoint = try setup.chatCompletionsURL()
        let isLocal = setup.isLocal
        var request = URLRequest(url: endpoint, timeoutInterval: setup.requestTimeout)
        request.httpMethod = "POST"
        if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !isLocal {
            request.setValue("Mobile Dive", forHTTPHeaderField: "X-Title")
        }
        request.networkServiceType = .responsiveData
        request.httpBody = try JSONSerialization.data(withJSONObject: setup.body(messages, hands: hands, folds: capture?.pose?.folds == true))
        let looked = seen, started = now, sent = request
        return AsyncThrowingStream { feed in
            var chosen = false
            let reader = Task { @MainActor [weak self] in
                do {
                    guard let (bytes, response) = try await self?.first(sent) else { feed.finish(); return }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        #if DEBUG
                        var reply = Data()
                        for try await byte in bytes { reply.append(byte); if reply.count > 600 { break } }
                        self?.timings.append("HTTP \(status) " + String(decoding: reply, as: UTF8.self))
                        #endif
                        throw Refusal(status: status, local: isLocal)
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: "), line != "data: [DONE]",
                              let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? [String: Any] else { continue }
                        if let error = event["error"] as? [String: Any] { throw Refusal(status: error["code"] as? Int ?? 500, local: isLocal) }
                        if let cost = (event["usage"] as? [String: Any])?["cost"] as? Double { self?.spent += cost }
                        let delta = ((event["choices"] as? [[String: Any]])?.first?["delta"]) as? [String: Any]
                        var piece = Piece(text: delta?["content"] as? String)
                        piece.calls = (delta?["tool_calls"] as? [[String: Any]] ?? []).map {
                            let function = $0["function"] as? [String: Any]
                            return .init(index: $0["index"] as? Int ?? 0, id: $0["id"] as? String, name: function?["name"] as? String, arguments: function?["arguments"] as? String)
                        }
                        if !piece.calls.isEmpty || piece.text?.isEmpty == false { chosen = true }
                        feed.yield(piece)
                    }
                    feed.finish()
                } catch { feed.finish(throwing: error) }
            }
            let guardian = Task { @MainActor [weak self] in
                while watch, !chosen, !Task.isCancelled, let self {
                    if changedAt > started - 0.05, now - changedAt >= 0.09, ScreenPatch.differs(looked, seen) { feed.finish(throwing: Moved()); return }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            feed.onTermination = { _ in reader.cancel(); guardian.cancel() }
        }
    }
    /// Now and then a cloud request sits in a queue for eight seconds. A second
    /// one is sent after a while, and whichever answers first counts.
    /// Disabled on local servers to avoid running two concurrent generations on 8 GB RAM.
    private func first(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let http = http
        #if DEBUG
        let meter = Meter { [weak self] note in Task { @MainActor in self?.timings.append(note) } }
        #else
        let meter: Meter? = nil
        #endif
        if setup.isLocal {
            return try await http.bytes(for: request, delegate: meter)
        }
        return try await withThrowingTaskGroup(of: (URLSession.AsyncBytes, URLResponse).self) { group in
            group.addTask { try await http.bytes(for: request, delegate: meter) }
            group.addTask {
                try await Task.sleep(for: .seconds(2.2))
                return try await http.bytes(for: request, delegate: meter)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    struct Refusal: Error {
        let status: Int
        var local: Bool = false
        var fault: FlightFault {
            if local {
                switch status {
                case 400: return .service("The local model turned down its settings. Check Your AI, Advanced.", by: "Local server")
                case 401, 403: return .account("The local server refused the optional API key. Check Your AI.", at: "Local server")
                case 404: return .service("The local server didn’t find that model or /chat/completions endpoint.", by: "Local server")
                default: return FlightFault.service("The local server couldn’t do that step.", by: "Local server").traced("HTTP \(status)")
                }
            }
            switch status {
            case 400: return .service("The model turned down its settings. Look under Your AI, Advanced.", by: "OpenRouter")
            case 401: return .account("OpenRouter didn’t accept the saved key. Connect it again.", at: "OpenRouter")
            case 404: return .service("No service on OpenRouter runs this model with these settings.", by: "OpenRouter")
            case 402: return .service("Your OpenRouter credit has run out.", by: "OpenRouter")
            case 403: return .service("This OpenRouter key isn’t allowed to use the model.", by: "OpenRouter")
            default: return FlightFault.service("OpenRouter couldn’t do that step.", by: "OpenRouter").traced("HTTP \(status)")
            }
        }
    }
    /// Runs one on-device GGUF turn (zero network, zero API key) and yields a standard Piece
    /// so SafetyGate, MasterDecision, PostActionVerifier and SpokenReply work identically.
    private func askEmbeddedGGUF(_ messages: [[String: Any]], watch: Bool) -> AsyncThrowingStream<Piece, Error> {
        let looked = seen, started = now
        let config = setup.embeddedGGUF
        let temperature = setup.tuning.temperature ?? 0.0
        let ownerNote = setup.tuning.words
        let langInstruction = VoiceLanguage.current.instruction
        let cancellation = EmbeddedGGUFCancellationToken()

        return AsyncThrowingStream { feed in
            var chosen = false
            let worker = Task { @MainActor [weak self] in
                do {
                    let result = try await EmbeddedGGUFEngine.shared.inferAction(
                        messages: messages,
                        config: config,
                        languageInstruction: langInstruction,
                        ownerNote: ownerNote,
                        temperature: temperature,
                        cancellation: cancellation
                    )
                    guard !cancellation.isCancelled else { feed.finish(); return }
                    chosen = true
                    let callID = "gguf-" + UUID().uuidString.prefix(8)
                    var piece = Piece(text: nil)
                    piece.calls = [
                        Piece.Call(
                            index: 0,
                            id: String(callID),
                            name: result.action.toolName,
                            arguments: result.action.argumentsJSON
                        )
                    ]
                    self?.timings.append(String(format: "gguf %@ %.1f tok/s", result.visionMode.frenchBadge, result.tokensPerSecond))
                    feed.yield(piece)
                    feed.finish()
                } catch is CancellationError {
                    feed.finish()
                } catch EmbeddedGGUFError.cancelled {
                    feed.finish()
                } catch {
                    feed.finish(throwing: error)
                }
            }
            let guardian = Task { @MainActor [weak self] in
                while watch, !chosen, !Task.isCancelled, let self {
                    if changedAt > started - 0.05, now - changedAt >= 0.12, ScreenPatch.differs(looked, seen) {
                        cancellation.cancel()
                        feed.finish(throwing: Moved())
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
            feed.onTermination = { _ in
                cancellation.cancel()
                worker.cancel()
                guardian.cancel()
            }
        }
    }

    /// Opens the connection before the first request needs it.
    private func warm() {
        if setup.isEmbeddedGGUF {
            let config = setup.embeddedGGUF
            Task.detached(priority: .utility) {
                await EmbeddedGGUFEngine.shared.warm(config: config)
            }
            return
        }
        let url: URL?
        if setup.isLocal {
            url = setup.local.modelsURL
        } else {
            guard !key.isEmpty else { return }
            url = URL(string: "https://openrouter.ai/api/v1/key")
        }
        guard let url else { return }
        var request = URLRequest(url: url, timeoutInterval: 8)
        if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        let http = http
        Task.detached { _ = try? await http.data(for: request) }
    }
}
/// Where a request's time goes, in development builds: connecting, sending the
/// picture, or waiting for the model.
final class Meter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let note: (String) -> Void
    init(_ note: @escaping (String) -> Void) { self.note = note }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last, let start = last.fetchStartDate else { return }
        func at(_ date: Date?) -> String { date.map { String(format: "%.2f", $0.timeIntervalSince(start)) } ?? "–" }
        note("net \(last.networkProtocolName ?? "?") \(last.isReusedConnection ? "reused" : "new") begun \(at(last.requestStartDate)) sent \(at(last.requestEndDate)) answer \(at(last.responseStartDate)) \(last.countOfRequestBodyBytesSent / 1000) KB")
    }
}

/// Holds back the first step until its owner has really finished talking.
@MainActor final class Gate {
    private var state: Bool?
    private var waiting = [CheckedContinuation<Bool, Never>]()
    init(open: Bool) { state = open ? true : nil }
    func pass() { end(true) }
    func shut() { end(false) }
    private func end(_ value: Bool) {
        guard state == nil else { return }
        state = value
        waiting.forEach { $0.resume(returning: value) }
        waiting.removeAll()
    }
    func wait() async -> Bool {
        if let state { return state }
        return await withCheckedContinuation { waiting.append($0) }
    }
}

/// Streaming speech recognition: words while the owner talks, and a sentence
/// about half a second after they stop.
final class RouterEars: @unchecked Sendable {
    struct Words: Sendable { let text: String; let final: Bool; let finished: Double }
    private static let settings = "&audio_format=pcm_16000&commit_strategy=vad&vad_silence_threshold_secs=0.45&min_silence_duration_ms=100&filter_background_audio=true"
    private let socket: URLSessionWebSocketTask
    private let session = URLSession(configuration: .ephemeral)
    private(set) var mayRetry = true

    init(key: String, model: RouterSetup.Ears) {
        var request = URLRequest(url: URL(string: "wss://openrouter.ai/api/alpha/realtime?model=" + model.rawValue + Self.settings)!, timeoutInterval: 20)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("Mobile Dive", forHTTPHeaderField: "X-Title")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1 << 20
    }
    func open() async throws {
        socket.resume()
        while true {
            let event = try await receive()
            if event["message_type"] as? String == "session_started" { return }
            if (event["message_type"] as? String ?? "").contains("error") { throw FlightFault.service("OpenRouter turned down speech recognition.", by: "OpenRouter") }
        }
    }
    func send(_ sound: Data) {
        socket.send(.string("{\"message_type\":\"input_audio_chunk\",\"commit\":false,\"sample_rate\":16000,\"audio_base_64\":\"" + sound.base64EncodedString() + "\"}")) { _ in }
    }
    /// Nil when the line was closed on purpose.
    func next() async throws -> Words? {
        while true {
            let event = try await receive()
            let text = event["text"] as? String ?? ""
            switch event["message_type"] as? String {
            case "partial_transcript": return Words(text: text, final: false, finished: event["turn_probability"] as? Double ?? 0)
            case "committed_transcript", "committed_transcript_with_timestamps": return Words(text: text, final: true, finished: 1)
            case "session_time_limit_exceeded": throw URLError(.networkConnectionLost)
            default: continue
            }
        }
    }
    private func receive() async throws -> [String: Any] {
        do {
            while true {
                try Task.checkCancellation()
                let data: Data
                switch try await socket.receive() {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                if let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return event }
            }
        } catch {
            if error is CancellationError { throw error }
            switch (socket.response as? HTTPURLResponse)?.statusCode {
            case 401: mayRetry = false; throw GlideError.account("OpenRouter didn’t accept the saved key. Connect it again.")
            case 402: mayRetry = false; throw FlightFault.service("Your OpenRouter credit is too low. A call needs about $1 to start.", by: "OpenRouter")
            case 403: mayRetry = false; throw FlightFault.service("This OpenRouter key isn’t allowed to use live speech.", by: "OpenRouter")
            case 429: throw FlightFault.service("OpenRouter is busy. Wait a minute and try again.", by: "OpenRouter")
            default: throw error
            }
        }
    }
    func close() {
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Live RouterCall reachable from Settings, plus missions waiting for the next live session.
@MainActor final class MasterMissionSession {
    static let shared = MasterMissionSession()
    private weak var call: RouterCall?
    private var queued: [PendingMissionAttempt] = []

    func attach(_ call: RouterCall) { self.call = call }

    func detach(_ call: RouterCall) {
        if self.call === call { self.call = nil }
    }

    var hasLiveCall: Bool { call?.alive == true }

    /// Launches from Settings: through the live RouterCall when a session is running,
    /// otherwise registers the real attempt and queues the intention for the next session.
    func launch(_ payload: MasterMissionPayload, sourceSchema: String? = nil) -> MasterMissionLaunchResult {
        if let call, call.alive {
            return call.runMasterMission(payload, sourceSchema: sourceSchema)
        }
        let result = MasterMissionRunner(store: .shared).run(
            payload,
            queuedWhenNotDispatched: true,
            sourceSchema: sourceSchema
        ) { _, _ in
            MasterMissionExecution(dispatched: false, executionSucceeded: false, engine: "none", outcome: "not-dispatched")
        }
        if result.status == .queued {
            queued.append(PendingMissionAttempt(
                missionId: result.missionId,
                attemptId: result.attemptId,
                piloesPath: result.piloesPath,
                intention: result.intention,
                masterIntentionScore: payload.masterIntentionScore,
                gestureConfidence: payload.gestureConfidence,
                recordedAt: Date()
            ))
            if queued.count > 20 { queued.removeFirst(queued.count - 20) }
        }
        return result
    }

    func takeQueued() -> [PendingMissionAttempt] {
        let items = queued
        queued.removeAll()
        return items
    }
}
