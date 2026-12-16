import Foundation
#if canImport(Security)
import Security
#endif

/// LLM settings handed to the core through its environment (see PROTOCOL.md "Config").
/// The API key is never printed, logged, written to disk or put on argv.
public struct LLMConfig: Sendable {
    public static let apiKeyEnv = "SKYDIVE_LLM_API_KEY"
    /// The Keychain item is configurable (`LocalSettings.keychainItem`); this is the default.
    public static let keychainService = "open-skydive"
    public static let keychainAccount = "llm-api-key"

    public var baseURL: String?
    public var model: String?
    public var api: String?
    public var reasoningEffort: String?
    public var maxSteps: Int?
    /// Send screenshot crops to the model (`SKYDIVE_SEND_SCREENSHOT=1`).
    public var sendScreenshot = false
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

    /// Resolves the key (env `SKYDIVE_LLM_API_KEY`, else the login Keychain) and the endpoint
    /// settings (env `SKYDIVE_LLM_*`, else the app's defaults `LLMBaseURL`, `LLMModel`, `LLMAPI`,
    /// `ReasoningEffort`). The HUD app passes an empty environment: it trusts only its defaults.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> LLMConfig {
        var c = LLMConfig()
        c.baseURL = LocalSettings.value(env: "SKYDIVE_LLM_BASE_URL", key: "LLMBaseURL", environment: environment)
        c.model = LocalSettings.value(env: "SKYDIVE_LLM_MODEL", key: "LLMModel", environment: environment)
        c.api = LocalSettings.value(env: "SKYDIVE_LLM_API", key: "LLMAPI", environment: environment)
        c.reasoningEffort = LocalSettings.value(env: "SKYDIVE_REASONING_EFFORT", key: "ReasoningEffort",
                                                environment: environment)
        if let k = environment[apiKeyEnv], !k.isEmpty {
            c.apiKey = k; c.apiKeySource = "env"
        } else if case let item = LocalSettings.keychainItem(environment: environment),
                  let k = keychainPassword(service: item.service, account: item.account) {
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
        if sendScreenshot { env["SKYDIVE_SEND_SCREENSHOT"] = "1" }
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
