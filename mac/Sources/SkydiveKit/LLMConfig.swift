import Foundation
#if canImport(Security)
import Security
#endif

/// LLM settings handed to the core through its environment (see PROTOCOL.md "Config").
/// The API key is never printed, logged, written to disk or put on argv.
public struct LLMConfig: Sendable {
    public static let apiKeyEnv = "SKYDIVE_LLM_API_KEY"
    public static let keychainService = "nas-setup · ai · qwen4-api-key"
    public static let keychainAccount = "ai"

    public var baseURL: String?
    public var model: String?
    public var api: String?
    public var reasoningEffort: String?
    public var maxSteps: Int?
    /// Where the key came from ("env", "keychain" or nil); safe to display.
    public private(set) var apiKeySource: String?
    private var apiKey: String?

    public init(baseURL: String? = nil, model: String? = nil, api: String? = nil,
                reasoningEffort: String? = nil, maxSteps: Int? = nil, apiKey: String? = nil) {
        self.baseURL = baseURL; self.model = model; self.api = api
        self.reasoningEffort = reasoningEffort; self.maxSteps = maxSteps
        self.apiKey = apiKey
        self.apiKeySource = apiKey == nil ? nil : "explicit"
    }

    public var hasAPIKey: Bool { apiKey != nil }

    /// Resolves the key: env `SKYDIVE_LLM_API_KEY`, else (macOS) the login Keychain.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> LLMConfig {
        var c = LLMConfig()
        if let k = environment[apiKeyEnv], !k.isEmpty {
            c.apiKey = k; c.apiKeySource = "env"
        } else if let k = keychainPassword(service: keychainService, account: keychainAccount) {
            c.apiKey = k; c.apiKeySource = "keychain"
        }
        return c
    }

    /// Variables to add to the child's environment. Unset fields are left to the core's defaults
    /// (or to whatever the parent environment already contains).
    public func childEnvironment() -> [String: String] {
        var env: [String: String] = [:]
        if let v = baseURL { env["SKYDIVE_LLM_BASE_URL"] = v }
        if let v = model { env["SKYDIVE_LLM_MODEL"] = v }
        if let v = api { env["SKYDIVE_LLM_API"] = v }
        if let v = reasoningEffort { env["SKYDIVE_REASONING_EFFORT"] = v }
        if let v = maxSteps { env["SKYDIVE_MAX_STEPS"] = String(v) }
        if let k = apiKey { env[Self.apiKeyEnv] = k }
        return env
    }

    /// Generic-password lookup via Security framework. Returns nil on non-Apple platforms.
    public static func keychainPassword(service: String, account: String) -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
        #else
        return nil
        #endif
    }
}

extension LLMConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Never includes the key itself.
    public var description: String {
        "LLMConfig(base_url: \(baseURL ?? "default"), model: \(model ?? "default"), api_key: \(apiKeySource.map { "set via \($0)" } ?? "unset"))"
    }
    public var debugDescription: String { description }
    /// Keeps `dump()` / debugger mirrors from walking into the stored key.
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
