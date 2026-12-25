import Foundation

/// A model that looks at the screen and picks the steps.
struct RouterModel: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var maker: String
    /// Claude and GPT count in pixels of the picture, others in thousandths.
    var pixels: Bool
    /// GPT sends one step at a time, so its tap can carry the next ones along.
    var chains: Bool?
    /// OpenRouter's `reasoning` setting as JSON. Thinking first costs time on every step.
    var reasoning: String?
    /// More request settings as JSON, such as a faster service tier.
    var extra: String?
    /// Our own test, if it took part: seconds to choose a step, requests done
    /// right out of `trials`, and what ten requests cost in US cents.
    var pace: Double?
    var passed: Int?
    var cents: Double?

    /// One the owner named that isn't in OpenRouter's list.
    static func named(_ id: String) -> Self {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        return Self(id: id, name: parts.last ?? id, maker: parts.count > 1 ? parts[0].capitalized : "OpenRouter",
                    pixels: counted(id), chains: id.hasPrefix("openai/") ? true : nil)
    }
    static func counted(_ id: String) -> Bool { ["anthropic/", "openai/"].contains { id.hasPrefix($0) } }
}

/// The owner's own request settings, on top of whichever model is chosen.
/// Nil keeps ours.
struct RouterTuning: Codable, Equatable, Sendable {
    enum Thinking: String, Codable, CaseIterable, Identifiable, Sendable {
        case off, minimal, low, medium, high
        var id: String { rawValue }
    }
    var thinking: Thinking?
    /// The longest side of the picture. Bigger is easier to read and slower.
    var side: Int?
    /// Whether taps count in pixels of the picture or in thousandths of it.
    var pixels: Bool?
    var temperature: Double?
    /// Added to the instructions, and JSON added to every request.
    var words: String?
    var json: String?

    /// The phone's keyboard likes to write curly quotes.
    static func object(_ json: String?) -> [String: Any]? {
        guard let json else { return nil }
        let plain = json.replacingOccurrences(of: "[\u{201C}\u{201D}]", with: "\"", options: .regularExpression)
        return try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any]
    }
    var changes: Int {
        [thinking != nil, side != nil, pixels != nil, temperature != nil, words?.isEmpty == false, Self.object(json)?.isEmpty == false].count { $0 }
    }
}

/// Where vision-model requests are sent: OpenRouter (cloud / BYOK), a local
/// OpenAI-compatible server, or the embedded on-device GGUF engine (100% offline).
enum RouterProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case openRouter
    case local
    case embeddedGGUF
    var id: String { rawValue }
    var name: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .local: return "Local (OpenAI-compatible)"
        case .embeddedGGUF: return "GGUF local (embarqué)"
        }
    }
    /// Compact label for segmented picker on narrow screens.
    var shortName: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .local: return "Serveur local"
        case .embeddedGGUF: return "GGUF embarqué"
        }
    }
}

/// Settings for a local or LAN OpenAI-compatible server running GGUF / VLM models.
struct LocalEndpoint: Codable, Equatable, Sendable {
    static let defaultURL = "http://127.0.0.1:8080/v1"
    static let defaultModel = "local-model"
    static let suggestedModels = ["local-model", "LFM3-VL-2B", "Qwen3.5-4B", "gemma-4-E2B", "gemma-4-E4B"]

    var baseURL: String = defaultURL
    var model: String = defaultModel
    /// Optional API key. When empty, no Authorization header is sent.
    var apiKey: String = ""

    /// Normalizes a user-entered base URL to the `/chat/completions` endpoint.
    /// Accepts `http://127.0.0.1:8080`, `http://127.0.0.1:8080/v1`,
    /// `http://192.168.1.20:8080/v1/`, or a full `.../chat/completions` URL.
    var completionsURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var raw = trimmed
        if !raw.contains("://") { raw = "http://" + raw }
        while raw.hasSuffix("/") { raw.removeLast() }
        guard let parsed = URL(string: raw),
              let scheme = parsed.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = parsed.host, !host.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower.hasSuffix("/chat/completions") {
            return URL(string: raw)
        }
        if lower.hasSuffix("/v1") {
            return URL(string: raw + "/chat/completions")
        }
        return URL(string: raw + "/v1/chat/completions")
    }

    /// Matching `/models` endpoint for connection warming.
    var modelsURL: URL? {
        guard let url = completionsURL else { return nil }
        let s = url.absoluteString
        guard s.lowercased().hasSuffix("/chat/completions") else { return nil }
        return URL(string: String(s.dropLast("/chat/completions".count)) + "/models")
    }

    var effectiveModel: String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? Self.defaultModel : m
    }

    var effectiveKey: String? {
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? nil : k
    }

    var isValid: Bool { completionsURL != nil }
}

/// What listens, what acts and how eager both are.
struct RouterSetup: Codable, Equatable, Sendable {
    enum Ears: String, Codable, CaseIterable, Identifiable, Sendable {
        case scribe3 = "elevenlabs/scribe-v3-live", scribe2 = "elevenlabs/scribe-v2-realtime"
        var id: String { rawValue }
        var name: String { self == .scribe3 ? "Scribe v3 Live" : "Scribe v2 Realtime" }
        /// v3 also says how likely it is that the owner has finished.
        var foresees: Bool { self == .scribe3 }
    }
    var hands: RouterModel
    var ears = Ears.scribe3
    /// Think as soon as the owner seems to have finished, and open a named app
    /// while they are still talking.
    var eager = true
    /// Do "Open Maps", "Ouvre Plans" or "Go home" without a model.
    var instant = true
    /// Optional, so a setup saved by an earlier build still opens.
    private var tuned: RouterTuning?
    var tuning: RouterTuning {
        get { tuned ?? RouterTuning() }
        set { tuned = newValue == RouterTuning() ? nil : newValue }
    }
    /// Optional provider fields so setups saved by earlier builds still decode cleanly.
    private var backend: RouterProvider?
    private var localEndpoint: LocalEndpoint?
    private var ggufConfig: EmbeddedGGUFConfig?
    var provider: RouterProvider {
        get { backend ?? .openRouter }
        set { backend = newValue == .openRouter ? nil : newValue }
    }
    var local: LocalEndpoint {
        get { localEndpoint ?? LocalEndpoint() }
        set { localEndpoint = newValue == LocalEndpoint() ? nil : newValue }
    }
    var embeddedGGUF: EmbeddedGGUFConfig {
        get { ggufConfig ?? EmbeddedGGUFConfig() }
        set { ggufConfig = newValue == EmbeddedGGUFConfig() ? nil : newValue }
    }
    var isLocal: Bool { provider == .local }
    var isEmbeddedGGUF: Bool { provider == .embeddedGGUF }
    var embeddedGGUFReady: Bool { isEmbeddedGGUF && embeddedGGUF.isValid }
    var localReady: Bool { (isLocal && local.isValid) || embeddedGGUFReady }
    var activeModelName: String {
        switch provider {
        case .openRouter: return hands.name
        case .local: return local.effectiveModel
        case .embeddedGGUF: return embeddedGGUF.displayModelName
        }
    }
    var activeMakerName: String {
        switch provider {
        case .openRouter: return hands.maker
        case .local: return "Local server"
        case .embeddedGGUF: return "GGUF embarqué (hors ligne)"
        }
    }
    /// Timeout adapted to local inference (90 s) vs OpenRouter cloud (20 s).
    var requestTimeout: TimeInterval { (isLocal || isEmbeddedGGUF) ? 90 : 20 }

    static let openRouterCompletionsURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    func chatCompletionsURL() throws -> URL {
        if isLocal {
            guard let url = local.completionsURL else {
                throw GlideError.account("URL du serveur local invalide. Vérifiez Your AI. / Invalid local server URL. Check Your AI.")
            }
            return url
        }
        return Self.openRouterCompletionsURL
    }

    init(hands: RouterModel) { self.hands = hands }
    /// How many of the settings under Advanced its owner has changed.
    var changes: Int { tuning.changes + (eager ? 0 : 1) + (instant ? 0 : 1) }

    /// Everything in a request but its words, picture and tools.
    func options(for hands: RouterModel) -> [String: Any] {
        var body: [String: Any] = [
            "model": isLocal ? local.effectiveModel : hands.id,
            "stream": true,
            "temperature": tuning.temperature ?? 0,
            "max_tokens": 1200,
            "tool_choice": "auto",
        ]
        if !isLocal {
            body["provider"] = ["sort": "latency", "data_collection": "deny"]
            body["usage"] = ["include": true]
        }
        func add(_ json: String?) {
            for (key, value) in RouterTuning.object(json) ?? [:] where !["messages", "tools", "stream"].contains(key) {
                if isLocal, key == "provider" { continue }
                // Naming a provider shouldn't lose the rest of our rules for them.
                if key == "provider", let old = body[key] as? [String: Any], let new = value as? [String: Any] { body[key] = old.merging(new) { $1 } } else { body[key] = value }
            }
        }
        if !isLocal {
            add(hands.extra)
            body["reasoning"] = RouterTuning.object(hands.reasoning)
            if let thinking = tuning.thinking {
                body["reasoning"] = ["effort": thinking == .off ? "none" : thinking.rawValue]
                // Thoughts count toward the length of an answer.
                if [.medium, .high].contains(thinking) { body["max_tokens"] = 8000 }
            }
        } else if let thinking = tuning.thinking, [.medium, .high].contains(thinking) {
            body["max_tokens"] = 8000
        }
        add(tuning.json)
        return body
    }

    private static let slot = "router-setup"
    @MainActor private static var kept: Self?
    @MainActor static var saved: Self {
        get {
            if let kept { return kept }
            let read = UserDefaults.standard.data(forKey: slot).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }.map { setup in
                // Tested models keep the settings this version of the app ships.
                var setup = setup
                if let known = RouterModel.tested.first(where: { $0.id == setup.hands.id }) { setup.hands = known }
                return setup
            } ?? Self(hands: Preset.balanced.model)
            kept = read
            return read
        }
        set {
            kept = newValue
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: slot)
        }
    }

    /// Three places between fast and careful.
    enum Preset: Int, CaseIterable, Identifiable, Sendable {
        case fastest, balanced, careful
        var id: Int { rawValue }
    }
    var preset: Preset? { Preset.allCases.first { $0.model.id == hands.id } }
}

/// The last call, in numbers only. Shown to its owner, kept on this phone.
struct RouterTally: Codable, Equatable, Sendable {
    var model: String
    var ended = Date()
    var requests = 0, steps = 0
    /// From the end of the owner's voice to the first step, and from step to step.
    var first: Double?
    var each: Double?
    var dollars = 0.0

    private static let slot = "router-tally"
    static var last: Self? {
        get { UserDefaults.standard.data(forKey: slot).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: slot) }
    }
    static func middle(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }
}

/// OpenRouter's public list and the owner's own balance.
enum RouterCatalog {
    static func models() async throws -> [RouterModel] {
        let (data, _) = try await URLSession(configuration: .ephemeral).data(from: URL(string: "https://openrouter.ai/api/v1/models")!)
        return read(data)
    }
    /// Only models that can see a picture and answer with steps.
    static func read(_ data: Data) -> [RouterModel] {
        let all = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return all.compactMap { entry in
            guard let id = entry["id"] as? String, !id.contains(":"), !id.hasPrefix("~"), !id.hasPrefix("openrouter/"),
                  let shape = entry["architecture"] as? [String: Any],
                  (shape["input_modalities"] as? [String])?.contains("image") == true, (shape["output_modalities"] as? [String])?.contains("text") == true,
                  (entry["supported_parameters"] as? [String])?.contains("tools") == true else { return nil }
            if let known = RouterModel.tested.first(where: { $0.id == id }) { return known }
            let full = entry["name"] as? String ?? id, parts = full.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let price = entry["pricing"] as? [String: Any]
            func cost(_ key: String) -> Double { Double(price?[key] as? String ?? "") ?? 0 }
            let thought = entry["reasoning"] as? [String: Any], efforts = thought?["supported_efforts"] as? [String] ?? []
            let calm = thought == nil ? nil : thought?["mandatory"] as? Bool == true
                ? ["minimal", "low", "medium"].first(where: efforts.contains).map { "{\"effort\":\"\($0)\"}" } : #"{"enabled":false}"#
            // About seven steps a request, 3,000 tokens in and 70 out each.
            let cents = 10 * 7 * (3000 * cost("prompt") + 70 * cost("completion")) * 100
            return RouterModel(id: id, name: parts.last ?? id, maker: parts.count > 1 ? parts[0] : id.split(separator: "/").first.map { $0.capitalized } ?? "",
                               pixels: RouterModel.counted(id), chains: id.hasPrefix("openai/") ? true : nil, reasoning: calm, cents: cents > 0 ? cents : nil)
        }
    }
    /// A model by its full name on OpenRouter. The part after a colon, such as
    /// `:nitro`, picks how it runs, and the list leaves it out.
    static func find(_ id: String, in list: [RouterModel]) -> RouterModel? {
        let plain = id.split(separator: ":").first.map(String.init) ?? id
        guard var found = list.first(where: { $0.id == plain }) else { return nil }
        if plain != id { found = RouterModel(id: id, name: "\(found.name) (\(id.dropFirst(plain.count + 1)))", maker: found.maker, pixels: found.pixels, chains: found.chains, reasoning: found.reasoning) }
        return found
    }
    /// What is left on the key, in dollars. Nil when it has no limit.
    static func credit() async -> Double? {
        guard let key = RouterVault.read(), let (data, _) = try? await about(key),
              let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any] else { return nil }
        return body["limit_remaining"] as? Double
    }
    static func accepts(_ key: String) async throws -> Bool {
        (try await about(key).1 as? HTTPURLResponse)?.statusCode == 200
    }
    private static func about(_ key: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!, timeoutInterval: 10)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return try await URLSession(configuration: .ephemeral).data(for: request)
    }
}
