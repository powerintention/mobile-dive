import AVFAudio
import Foundation

/// Reads Skydive's answers out loud, with the better voice or the phone's own.
/// A call started in the background may have no app-managed audio session.
/// In that case iOS routes the synthesizer's speech independently.
/// The shared microphone has no echo cancelling. Skydive hears the voice too,
/// unless its owner chose to pause the microphone until it has finished.
@MainActor final class SpokenReply {
    private var synthesizer = SpokenReply.fresh()
    private var systemSpeech = false
    private let microphone: MicRoute
    private var voices = [String: AVSpeechSynthesisVoice]()
    private var turn: Task<Void, Never>?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private static let sound = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    /// When the better voice's last sound ends.
    private var until = 0.0
    /// What has been handed to a voice since the last silence.
    private var voiced = ""
    /// Seconds and sound levels, for the report. Never the words.
    var onSpoken: ((String) -> Void)?

    init(_ microphone: MicRoute) {
        self.microphone = microphone
    }
    private static func fresh(systemSpeech: Bool = false) -> AVSpeechSynthesizer {
        let next = AVSpeechSynthesizer()
        next.usesApplicationAudioSession = !systemSpeech
        return next
    }
    @discardableResult func begin(systemSpeech: Bool) -> Bool {
        if self.systemSpeech != systemSpeech {
            self.systemSpeech = systemSpeech
            synthesizer = Self.fresh(systemSpeech: systemSpeech)
        }
        prepare()
        return !systemSpeech && engine?.isRunning == true && player?.isPlaying == true
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    /// An answer is being read out. Never longer than any voice needs.
    var talking: Bool { !voiced.isEmpty }
    private var speaking: Bool { synthesizer.isSpeaking || now < until }
    /// Nothing leaks back into the microphone from these.
    private static var inEar: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        return !outputs.isEmpty && outputs.allSatisfy { [.headphones, .bluetoothHFP, .bluetoothLE].contains($0) }
    }

    /// Called when playback becomes available and again after interruptions.
    func prepare() {
        guard !systemSpeech, SpeechChoice.aloud,
              engine?.isRunning != true || player?.isPlaying != true else { return }
        // A stopped engine can restart and still play nothing. Use a new one.
        engine?.stop()
        engine = nil
        player = nil
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        do {
            try engine.connectNode(player, to: engine.mainMixerNode, format: Self.sound)
            try engine.start()
            try player.playAudio()
        } catch {
            engine.stop()
            return
        }
        self.engine = engine
        self.player = player
        BetterVoice.shared.warm()
    }
    /// The call is over.
    func finish() {
        stop()
        engine?.stop()
        engine = nil
        player = nil
    }

    func say(_ text: String) {
        guard SpeechChoice.aloud else { return }
        prepare()
        if !systemSpeech && (engine?.isRunning != true || player?.isPlaying != true) {
            begin(systemSpeech: true)
        }
        // An answer that grew carries on. A new one replaces the old.
        let more = speaking && !voiced.isEmpty && text.hasPrefix(voiced)
        let words = (more ? String(text.dropFirst(voiced.count)) : text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        turn?.cancel()
        if !more { hush() }
        // A system-managed voice may be using a different output route.
        let inEar = !systemSpeech && Self.inEar, open = inEar || SpeechChoice.open
        microphone.speaking(muted: !open)
        // Asked, not told, when it ends. A missed callback would leave
        // Skydive deaf for the rest of the call.
        turn = Task { [weak self] in
            guard let self else { return }
            let start = now, language = Self.language(of: words)
            let sound = systemSpeech ? nil : await BetterVoice.shared.sound(for: words, language: language)
            guard !Task.isCancelled else { return }
            let thought = now - start
            if let sound { play(sound) } else {
                let utterance = AVSpeechUtterance(string: words)
                utterance.voice = voice(for: language)
                synthesizer.speak(utterance)
            }
            voiced = text
            // Longer than any voice needs, in case one never says it is done.
            let limit = max(until, now + 3 + 0.3 * Double(text.count))
            repeat { do { try await Task.sleep(for: .milliseconds(80)) } catch { return } }
                while now - start < thought + 0.5 || (speaking && now < limit)
            // The room still echoes for a moment.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            voiced = ""
            onSpoken?(String(format: "%.1f s · %@ voice after %d ms · %@ · microphone %@ · %@", now - start - thought, sound == nil ? "basic" : "better",
                             Int(thought * 1000), inEar ? "headphones" : "speaker", open ? "open" : "paused", microphone.listening()))
        }
    }

    func stop() {
        turn?.cancel()
        turn = nil
        hush()
        _ = microphone.listening()
    }
    private func hush() {
        voiced = ""
        if now < until {
            until = 0
            player?.stop()
            try? player?.playAudio()
        }
        if synthesizer.isSpeaking {
            // One that is cut off and spoken to again can claim to be
            // speaking for good. Start over with another.
            synthesizer.stopSpeaking(at: .immediate)
            synthesizer = Self.fresh(systemSpeech: systemSpeech)
        }
    }
    private func play(_ sound: [Float]) {
        guard let player, let buffer = AVAudioPCMBuffer(pcmFormat: Self.sound, frameCapacity: AVAudioFrameCount(sound.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: sound.count) }
        player.scheduleBuffer(buffer, completionHandler: nil)
        until = max(until, now) + Double(sound.count) / Self.sound.sampleRate
    }

    /// Such as "en". The language chosen in Settings, so replies are read by the
    /// voice of that language (Paradee: fr = ffSiwis, es = emAlex, en = afHeart).
    private static func language(of text: String) -> String {
        VoiceLanguage.current.short
    }
    /// The best voice of the phone's own for a language.
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        if let known = voices[language] { return known }
        let home = Locale.preferredLanguages.first ?? "en-US"
        let found = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.prefix { $0 != "-" } == language && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let local = found.contains { $0.language == home } ? home : found.first?.language
        let better = found.filter { $0.quality != .default }
            .max { ($0.quality.rawValue, $0.language == local ? 1 : 0) < ($1.quality.rawValue, $1.language == local ? 1 : 0) }
        let chosen = better ?? local.flatMap(AVSpeechSynthesisVoice.init(language:))
        voices[language] = chosen
        return chosen
    }
}
