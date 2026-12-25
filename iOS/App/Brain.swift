import Foundation

/// Who runs the phone.
enum Brain: String, CaseIterable, Sendable {
    /// Skydive is one OpenAI model that listens, watches and acts. `mix` is a
    /// speech service and a vision model of the owner's choice, both paid from
    /// their OpenRouter account.
    case skydive, mix
    private static let slot = "brain"
    static var chosen: Self {
        // Local dictation is the default, and it belongs to Mobile Dive's own mix.
        get { UserDefaults.standard.string(forKey: slot).flatMap(Self.init) ?? .mix }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: slot) }
    }
    var routed: Bool { self == .mix }
    /// What the app calls it in a sentence or on a button.
    var name: String { routed ? "Mobile Dive" : "Skydive" }
    var account: String { routed ? "OpenRouter" : "ChatGPT" }
}
