import Foundation

/// The language the owner talks in and hears back. Kept on this phone.
/// It picks how local dictation listens, which voice reads the answers,
/// and the language the model is asked to answer in.
enum VoiceLanguage: String, CaseIterable, Identifiable, Sendable {
    case french = "fr-FR", spanish = "es-ES", english = "en-US"
    var id: String { rawValue }
    static let slot = "flight.language"

    /// French unless the owner chose otherwise, whatever the phone's language.
    static var current: VoiceLanguage {
        get { UserDefaults.standard.string(forKey: slot).flatMap(VoiceLanguage.init) ?? .french }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: slot) }
    }
    var locale: Locale { Locale(identifier: rawValue) }
    /// Such as "fr", for the voices.
    var short: String { String(rawValue.prefix { $0 != "-" }) }
    /// The name in its own language.
    var name: String {
        switch self {
        case .french: "Français (fr-FR)"
        case .spanish: "Español (es-ES)"
        case .english: "English (en-US)"
        }
    }
    /// Added to the model's instructions, so answers follow the chosen language.
    var instruction: String {
        switch self {
        case .french: "\nThe owner chose French. The owner speaks French, and every reply you give, including questions and confirmations, must be in French (français)."
        case .spanish: "\nThe owner chose Spanish. The owner speaks Spanish, and every reply you give, including questions and confirmations, must be in Spanish (español)."
        case .english: "\nThe owner chose English. The owner speaks English, and every reply you give, including questions and confirmations, must be in English."
        }
    }
}

/// Who turns the owner's voice into words. Local is free and stays on the device.
enum EarsChoice: String, CaseIterable, Identifiable, Sendable {
    case local, router
    var id: String { rawValue }
    static let slot = "flight.ears"

    static var current: EarsChoice {
        get { UserDefaults.standard.string(forKey: slot).flatMap(EarsChoice.init) ?? .local }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: slot) }
    }
    static var isLocal: Bool { current == .local }
    var name: String { self == .local ? "Local (0 €)" : "OpenRouter / ElevenLabs" }
}

/// What local dictation ended up using, for the settings. Never the words.
enum EarsState {
    static let slot = "flight.earsState"
    static var note: String? { UserDefaults.standard.string(forKey: slot) }
    static func set(_ note: String) { UserDefaults.standard.set(note, forKey: slot) }
}
