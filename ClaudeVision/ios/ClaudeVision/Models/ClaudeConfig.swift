import Foundation
import Security

struct ClaudeConfig: Codable {
    var gatewayHost: String = "MR-DULA-SOLUTIONS.local"
    var gatewayPort: Int = 18790
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""

    var baseURL: URL {
        URL(string: "http://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        if !channelToken.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: channelToken)]
        }
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence
    // STORMBREAKER: secrets (channel token, ElevenLabs key) live in the iOS Keychain,
    // readable only by this app on this device and left out of backups. Everything else
    // stays in UserDefaults, saved with the secrets blanked out.

    private static let storageKey = "ClaudeConfig"
    private static let tokenKey = "channelToken"
    private static let elevenLabsKey = "elevenLabsAPIKey"

    func save() {
        SecretStore.set(channelToken, for: Self.tokenKey)
        SecretStore.set(elevenLabsAPIKey, for: Self.elevenLabsKey)
        var plain = self
        plain.channelToken = ""
        plain.elevenLabsAPIKey = ""
        if let data = try? JSONEncoder().encode(plain) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              var config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            var fresh = ClaudeConfig()
            fresh.channelToken = SecretStore.get(tokenKey) ?? ""
            fresh.elevenLabsAPIKey = SecretStore.get(elevenLabsKey) ?? ""
            return fresh
        }
        // One-time move: older builds kept the secrets in UserDefaults.
        let hadPlainSecrets = !config.channelToken.isEmpty || !config.elevenLabsAPIKey.isEmpty
        if let token = SecretStore.get(tokenKey) { config.channelToken = token }
        if let key = SecretStore.get(elevenLabsKey) { config.elevenLabsAPIKey = key }
        if hadPlainSecrets { config.save() }
        return config
    }
}

/// Minimal Keychain wrapper for generic passwords owned by this app.
enum SecretStore {
    private static let service = "VisionClaude"

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var item = baseQuery(account)
        item[kSecValueData as String] = data
        // Available after the first unlock (so the app can reconnect in the background),
        // never copied to backups or another device.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
