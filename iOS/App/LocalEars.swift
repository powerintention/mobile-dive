import AVFAudio
import CoreMedia
import Foundation
import Speech

/// What RouterCall needs from whoever listens: start, feed 50 ms pieces of
/// 16 kHz mono PCM, read words, stop. RouterEars does it through OpenRouter
/// and ElevenLabs, LocalEars on the device for free.
protocol Ears: AnyObject, Sendable {
    var mayRetry: Bool { get }
    func open() async throws
    func send(_ sound: Data)
    /// Nil when the line was closed on purpose.
    func next() async throws -> RouterEars.Words?
    func close()
}

extension RouterEars: Ears {}

/// Streaming speech recognition on the device, at no cost.
/// First choice: SpeechAnalyzer with SpeechTranscriber (the newest on-device model).
/// Fallback: SFSpeechRecognizer, on the device when its language pack is there.
/// Words come while the owner talks (partial), and the sentence once they stop
/// (final). Apple gives no turn probability, so a partial says the owner seems
/// finished once the microphone has been quiet for a moment.
final class LocalEars: Ears, @unchecked Sendable {
    typealias Words = RouterEars.Words
    private let locale: Locale
    private let language: VoiceLanguage
    private let lock = NSRecursiveLock()
    private var engine: (any LocalEngine)?
    private var closed = false
    private var queued = [Words]()
    private var waiting: CheckedContinuation<Words?, Error>?
    private var failure: Error?
    private var ended = false
    /// Final pieces of the sentence being spoken.
    private var settled = ""
    /// The latest partial piece.
    private var pending = ""
    private var loud = false
    private var quietSince = 0.0
    private var hinted = false
    /// The engine was asked to settle the partial words of this sentence.
    private var asked = false
    /// The sentence was closed by silence. What the engine still says about it is late.
    private var dropping = false
    private var watch: Task<Void, Never>?
    private(set) var mayRetry = true

    /// Quiet for this long after speech: the partial says the owner seems finished.
    private static let hintAfter = 0.35
    /// Quiet for this long: ask the engine to settle, then take the sentence as final.
    private static let endAfter = 0.8
    private static let loudLevel: Int32 = 900

    init(language: VoiceLanguage = .current) {
        self.language = language
        locale = language.locale
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Ears

    func open() async throws {
        guard await Self.allowed() else {
            mayRetry = false
            throw FlightFault.service("Autorisez la reconnaissance vocale pour Mobile Dive dans Réglages. / Allow speech recognition for Mobile Dive in Settings.", by: "Mobile Dive")
        }
        var problems = [String]()
        var chosen: (any LocalEngine)?
        do {
            let analyzer = AnalyzerEngine(locale: locale)
            try await analyzer.start { [weak self] text, final in self?.heard(text, final: final) }
            chosen = analyzer
            EarsState.set("SpeechAnalyzer · \(language.name)")
        } catch {
            problems.append("SpeechAnalyzer: \(error.localizedDescription)")
        }
        if chosen == nil {
            do {
                let dictation = try DictationEngine(locale: locale)
                try dictation.start { [weak self] text, final in self?.heard(text, final: final) }
                chosen = dictation
                EarsState.set(dictation.onDevice
                    ? "SFSpeechRecognizer (sur l’appareil / on-device) · \(language.name)"
                    : "SFSpeechRecognizer (en ligne, pack hors-ligne absent / online, offline pack missing) · \(language.name)")
            } catch {
                problems.append("SFSpeechRecognizer: \(error.localizedDescription)")
            }
        }
        guard let chosen else {
            mayRetry = false
            throw FlightFault.service("La dictée locale n’a pas pu démarrer. " + problems.joined(separator: " · "), by: "Mobile Dive")
        }
        let stopped: Bool = lock.withLock {
            if closed { return true }
            engine = chosen
            return false
        }
        if stopped { chosen.stop(); return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                self?.tick()
            }
        }
    }

    func send(_ sound: Data) {
        var peak: Int32 = 0
        sound.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) { peak = max(peak, abs(Int32(Int16(littleEndian: sample)))) }
        }
        let engine: (any LocalEngine)? = lock.withLock {
            guard !closed else { return nil }
            if peak > Self.loudLevel {
                loud = true
                dropping = false
                quietSince = 0
                hinted = false
            } else if loud, quietSince == 0 {
                quietSince = Self.now
            }
            return self.engine
        }
        engine?.feed(sound)
    }

    func next() async throws -> Words? {
        try await withCheckedThrowingContinuation { continuation in
            enum Ready { case words(Words), end, fail(Error), wait }
            let ready: Ready = lock.withLock {
                if !queued.isEmpty { return .words(queued.removeFirst()) }
                if let failure { return .fail(failure) }
                if ended || closed { return .end }
                waiting = continuation
                return .wait
            }
            switch ready {
            case .words(let words): continuation.resume(returning: words)
            case .end: continuation.resume(returning: nil)
            case .fail(let error): continuation.resume(throwing: error)
            case .wait: break
            }
        }
    }

    func close() {
        let (engine, waiter): ((any LocalEngine)?, CheckedContinuation<Words?, Error>?) = lock.withLock {
            closed = true
            ended = true
            let pair = (self.engine, waiting)
            self.engine = nil
            waiting = nil
            return pair
        }
        watch?.cancel(); watch = nil
        engine?.stop()
        waiter?.resume(returning: nil)
    }

    // MARK: Words

    private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    private static func allowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    /// From an engine, on any thread.
    private func heard(_ text: String, final: Bool) {
        let out: Words? = lock.withLock {
            guard !closed, !dropping else { return nil }
            if final {
                settled = Self.join(settled, text)
                pending = ""
                // The engine settled the sentence after a pause: that's the end of it.
                let quiet = quietSince > 0 && Self.now - quietSince >= Self.hintAfter
                return quiet ? finish() : partial(finished: 0)
            }
            pending = text
            return partial(finished: 0)
        }
        if let out { deliver(out) }
    }

    /// Silence decides when a sentence is over, and hints earlier that it seems over.
    private func tick() {
        var settle: (any LocalEngine)?
        let out: Words? = lock.withLock {
            guard !closed, quietSince > 0 else { return nil }
            let quiet = Self.now - quietSince
            let text = Self.join(settled, pending)
            guard !text.isEmpty else {
                if quiet >= Self.endAfter { loud = false; quietSince = 0 }
                return nil
            }
            if quiet >= Self.endAfter {
                if pending.isEmpty || asked { return finish() }
                // Ask the engine to settle what is still partial, once.
                asked = true
                settle = engine
                return nil
            }
            if asked { return nil }
            if quiet >= Self.hintAfter, !hinted {
                hinted = true
                return partial(finished: 0.6)
            }
            return nil
        }
        settle?.settle()
        if let out { deliver(out) }
    }

    /// Under the lock. The sentence so far, as final, and a new one starts.
    private func finish() -> Words? {
        let text = Self.join(settled, pending)
        settled = ""
        pending = ""
        loud = false
        quietSince = 0
        hinted = false
        asked = false
        dropping = true
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        // M5.1 voice-origin check, upstream of any execution. The transcript is kept intact:
        // RouterCall.listen / say and MasterMissionRunner refuse to auto-execute a blocked
        // utterance (reported speech, quoted order, narration, example, playback) with its reason.
        let origin = ReportedSpeechGuard.assess(text)
        if origin.blocksAutoExecution {
            EarsState.set("Origine de la voix : " + (origin.reason ?? "reported-speech") + " · pas d’exécution automatique")
        }
        return Words(text: text, final: true, finished: 1)
    }

    /// Under the lock.
    private func partial(finished: Double) -> Words? {
        let text = Self.join(settled, pending)
        guard !text.isEmpty else { return nil }
        return Words(text: text, final: false, finished: finished)
    }

    private func deliver(_ words: Words) {
        let waiter: CheckedContinuation<Words?, Error>? = lock.withLock {
            guard !closed else { return nil }
            if let waiting {
                self.waiting = nil
                return waiting
            }
            queued.append(words)
            return nil
        }
        waiter?.resume(returning: words)
    }
}

/// One way of turning sound into words on the device.
private protocol LocalEngine: AnyObject, Sendable {
    func feed(_ sound: Data)
    /// The owner stopped talking: make partial words final.
    func settle()
    func stop()
}

/// 50 ms pieces of 16-bit little-endian PCM at 16 kHz, as LiveVoice makes them.
private func pcmBuffer(_ sound: Data) -> AVAudioPCMBuffer? {
    let frames = sound.count / 2
    guard frames > 0,
          let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let channel = buffer.int16ChannelData else { return nil }
    buffer.frameLength = AVAudioFrameCount(frames)
    sound.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for index in 0..<frames { channel[0][index] = Int16(littleEndian: samples[index]) }
    }
    return buffer
}

// MARK: SpeechAnalyzer

@available(iOS 26.0, *)
private final class AnalyzerEngine: LocalEngine, @unchecked Sendable {
    private let locale: Locale
    private let lock = NSRecursiveLock()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AnalyzerInputConverter?
    private var results: Task<Void, Never>?
    private var stopped = false

    init(locale: Locale) { self.locale = locale }

    private static func same(_ a: Locale, _ b: Locale) -> Bool {
        a.identifier(.bcp47).lowercased() == b.identifier(.bcp47).lowercased()
    }

    func start(_ heard: @escaping @Sendable (String, Bool) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw LocalTrouble("SpeechTranscriber isn’t available on this device.") }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw LocalTrouble("This language isn’t supported by SpeechTranscriber.")
        }
        let supported = await SpeechTranscriber.supportedLocales
        guard supported.contains(where: { Self.same($0, locale) }) else { throw LocalTrouble("This language isn’t supported by SpeechTranscriber.") }
        _ = try? await AssetInventory.reserve(locale: locale)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // The first time, Apple's language model is downloaded once. Don't hold the call for it.
            let installed = await SpeechTranscriber.installedLocales
            if !installed.contains(where: { Self.same($0, locale) }) {
                Task.detached { try? await request.downloadAndInstall() }
                throw LocalTrouble("The language model isn’t downloaded yet.")
            }
            try await request.downloadAndInstall()
        }
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        try? await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        results = Task {
            do {
                for try await result in transcriber.results {
                    heard(String(result.text.characters), result.isFinal)
                }
            } catch {
                // The session ended. Whatever was heard stays with LocalEars.
            }
        }
        try await analyzer.start(inputSequence: stream)
        lock.withLock {
            self.analyzer = analyzer
            self.converter = converter
            input = continuation
        }
    }

    func feed(_ sound: Data) {
        guard let buffer = pcmBuffer(sound) else { return }
        lock.withLock {
            guard !stopped, let converter, let input else { return }
            guard let pieces = try? converter.convert(buffer, at: nil) else { return }
            for piece in pieces { input.yield(piece) }
        }
    }

    func settle() {
        let analyzer = lock.withLock { stopped ? nil : self.analyzer }
        guard let analyzer else { return }
        Task { try? await analyzer.finalize(through: nil) }
    }

    func stop() {
        let (analyzer, input): (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?) = lock.withLock {
            stopped = true
            let pair = (self.analyzer, self.input)
            self.analyzer = nil
            self.input = nil
            converter = nil
            return pair
        }
        input?.finish()
        results?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }
}

// MARK: SFSpeechRecognizer

private final class DictationEngine: LocalEngine, @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer
    let onDevice: Bool
    private let lock = NSRecursiveLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var heard: (@Sendable (String, Bool) -> Void)?
    private var stopped = false
    /// Counts requests, so a late answer from an old one is ignored.
    private var generation = 0
    private var failures = 0

    init(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { throw LocalTrouble("No speech recognizer for this language.") }
        self.recognizer = recognizer
        onDevice = recognizer.supportsOnDeviceRecognition
    }

    func start(_ heard: @escaping @Sendable (String, Bool) -> Void) throws {
        guard recognizer.isAvailable || onDevice else { throw LocalTrouble("Speech recognition isn’t available right now.") }
        lock.withLock {
            self.heard = heard
            begin()
        }
    }

    /// Under the lock. A new request for the next sentence.
    private func begin() {
        guard !stopped else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        request.taskHint = .dictation
        generation += 1
        let mine = generation
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.receive(result, error, from: mine)
        }
    }

    private func receive(_ result: SFSpeechRecognitionResult?, _ error: Error?, from mine: Int) {
        var tell: (String, Bool)?
        var callback: (@Sendable (String, Bool) -> Void)?
        lock.withLock {
            guard !stopped, mine == generation else { return }
            callback = heard
            if let result {
                failures = 0
                tell = (result.bestTranscription.formattedString, result.isFinal)
                if result.isFinal {
                    request = nil
                    task = nil
                    begin()
                }
            } else if error != nil {
                // Often just "no speech". Start listening again, unless it keeps failing.
                failures += 1
                request = nil
                task = nil
                if failures <= 20 { begin() }
            }
        }
        if let tell, let callback { callback(tell.0, tell.1) }
    }

    func feed(_ sound: Data) {
        guard let buffer = pcmBuffer(sound) else { return }
        lock.withLock { request?.append(buffer) }
    }

    func settle() {
        lock.withLock { request?.endAudio() }
    }

    func stop() {
        let task: SFSpeechRecognitionTask? = lock.withLock {
            stopped = true
            request?.endAudio()
            let task = self.task
            request = nil
            self.task = nil
            heard = nil
            return task
        }
        task?.cancel()
    }
}

private struct LocalTrouble: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
