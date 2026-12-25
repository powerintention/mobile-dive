import CryptoKit
import Foundation
import Security

/// The owner's own OpenRouter key. It stays in this phone's Keychain and goes
/// only to openrouter.ai.
enum RouterVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDive") + ".openrouter",
         kSecAttrAccount as String: "key"]
    }
    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func write(_ key: String) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // OpenRouter keys start with sk-or-. Other keys, such as a provider's own
        // key used through OpenRouter (BYOK), are kept too. Only obvious junk is refused.
        guard RouterVault.plausible(key) else { throw GlideError.account("That doesn’t look like a key. / Cela ne ressemble pas à une clé.") }
        let fields: [String: Any] = [kSecValueData as String: Data(key.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging(fields) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw GlideError.account("Unlock your phone to save the key.") }
    }
    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError.account("Couldn’t remove the saved key. Unlock your iPhone and try again.")
        }
    }
    static var saved: Bool { read() != nil }
    /// A key is one word of a sensible length. No prefix is required.
    static func plausible(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.utf8.count >= 8 && key.utf8.count < 400 && !key.contains(where: { $0.isWhitespace })
    }
}

/// Sign in with OpenRouter. The owner approves it on OpenRouter's page and can
/// set a spending limit there. The app gets a key, never a password.
enum RouterLogin {
    static func address(callback: String, verifier: String) -> URL {
        let hash = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var url = URLComponents(string: "https://openrouter.ai/auth")!
        url.queryItems = [URLQueryItem(name: "callback_url", value: callback), URLQueryItem(name: "code_challenge", value: hash),
                          URLQueryItem(name: "code_challenge_method", value: "S256")]
        return url.url!
    }
    static func key(code: String, verifier: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/auth/keys")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "code_verifier": verifier, "code_challenge_method": "S256"])
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let key = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["key"] as? String else {
            throw GlideError.account("OpenRouter didn’t finish the sign-in. Try again.")
        }
        return key
    }
}
