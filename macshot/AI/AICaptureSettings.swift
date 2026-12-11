import Foundation
import Security

nonisolated enum AITranscriptionMode: String, CaseIterable, Codable, Sendable {
    case auto
    case openAICompatible = "openai"
    case appleSpeech = "apple_speech"

    var displayName: String {
        switch self {
        case .auto: return "Automatic"
        case .openAICompatible: return "OpenAI-compatible"
        case .appleSpeech: return "Apple Speech"
        }
    }
}

nonisolated enum AIAgentPreset: String, CaseIterable, Codable, Sendable {
    case hermes
    case codex
    case claude
    case clipboardBundle = "clipboard"
    case customCommand = "custom"
    case webhook

    var displayName: String {
        switch self {
        case .hermes: return "Hermes"
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .clipboardBundle: return "Clipboard Bundle"
        case .customCommand: return "Custom Command"
        case .webhook: return "Webhook"
        }
    }

    var symbolName: String {
        switch self {
        case .hermes: return "bolt.fill"
        case .codex: return "terminal"
        case .claude: return "sparkles"
        case .clipboardBundle: return "doc.on.clipboard"
        case .customCommand: return "chevron.left.forwardslash.chevron.right"
        case .webhook: return "network"
        }
    }

    var needsWorkspace: Bool {
        switch self {
        case .hermes, .codex, .claude, .customCommand: return true
        case .clipboardBundle, .webhook: return false
        }
    }
}

nonisolated final class AICaptureSettings: @unchecked Sendable {
    static let shared = AICaptureSettings()

    private let defaults: UserDefaults
    private let keychainService: String
    private let lock = NSLock()
    private var binaryCache: [String: String?] = [:]
    private var loginShellPath: String?

    init(defaults: UserDefaults = .standard, keychainService: String = "dev.8b49.shotcraft.ai") {
        self.defaults = defaults
        self.keychainService = keychainService
    }

    var transcriptionMode: AITranscriptionMode {
        get { AITranscriptionMode(rawValue: self["TranscriptionMode", ""]) ?? .auto }
        set { self["TranscriptionMode", ""] = newValue.rawValue }
    }
    var transcriptionEndpointURL: String {
        get { self["TranscriptionEndpointURL", ""] }
        set { self["TranscriptionEndpointURL", ""] = newValue }
    }
    var transcriptionModel: String {
        get { self["TranscriptionModel", "whisper-1"] }
        set { self["TranscriptionModel", "whisper-1"] = newValue }
    }
    var transcriptionLanguage: String {
        get { self["TranscriptionLanguage", "pl"] }
        set { self["TranscriptionLanguage", "pl"] = newValue }
    }
    var transcriptionAPIKey: String {
        get { readKeychain(account: "transcriptionAPIKey") }
        set { writeKeychain(newValue, account: "transcriptionAPIKey") }
    }
    var selectedPreset: AIAgentPreset {
        get { AIAgentPreset(rawValue: self["SelectedPreset", ""]) ?? .clipboardBundle }
        set { self["SelectedPreset", ""] = newValue.rawValue }
    }
    var hermesBinaryPath: String {
        get { self["HermesBinaryPath", ""] }
        set { self["HermesBinaryPath", ""] = newValue }
    }
    var codexBinaryPath: String {
        get { self["CodexBinaryPath", ""] }
        set { self["CodexBinaryPath", ""] = newValue }
    }
    var claudeBinaryPath: String {
        get { self["ClaudeBinaryPath", ""] }
        set { self["ClaudeBinaryPath", ""] = newValue }
    }
    var hermesExtraArgs: String {
        get { self["HermesExtraArgs", ""] }
        set { self["HermesExtraArgs", ""] = newValue }
    }
    var codexExtraArgs: String {
        get { self["CodexExtraArgs", ""] }
        set { self["CodexExtraArgs", ""] = newValue }
    }
    var claudeExtraArgs: String {
        get { self["ClaudeExtraArgs", ""] }
        set { self["ClaudeExtraArgs", ""] = newValue }
    }
    var customCommandTemplate: String {
        get { self["CustomCommandTemplate", ""] }
        set { self["CustomCommandTemplate", ""] = newValue }
    }
    var customCommandUseShell: Bool {
        get { self["CustomCommandUseShell", false] }
        set { self["CustomCommandUseShell", false] = newValue }
    }
    var webhookURL: String {
        get { self["WebhookURL", ""] }
        set { self["WebhookURL", ""] = newValue }
    }
    var webhookAPIKey: String {
        get { readKeychain(account: "webhookAPIKey") }
        set { writeKeychain(newValue, account: "webhookAPIKey") }
    }
    var recentWorkspaces: [String] {
        get { Self.normalizedWorkspaces(self["RecentWorkspaces", []]) }
        set { self["RecentWorkspaces", []] = Self.normalizedWorkspaces(newValue) }
    }
    var selectedWorkspace: String {
        get { self["SelectedWorkspace", ""] }
        set { self["SelectedWorkspace", ""] = newValue }
    }
    var appWorkspaceMap: [String: String] {
        get { self["AppWorkspaceMap", [:]] }
        set { self["AppWorkspaceMap", [:]] = newValue }
    }
    var includeOCRContext: Bool {
        get { self["IncludeOCRContext", false] }
        set { self["IncludeOCRContext", false] = newValue }
    }
    var includeAppContext: Bool {
        get { self["IncludeAppContext", true] }
        set { self["IncludeAppContext", true] = newValue }
    }
    var autoCopyImageOnDispatch: Bool {
        get { self["AutoCopyImageOnDispatch", true] }
        set { self["AutoCopyImageOnDispatch", true] = newValue }
    }
    var approvedExternalHosts: Set<String> {
        get { Set(self["ApprovedExternalHosts", [String]()].map { $0.lowercased() }) }
        set { self["ApprovedExternalHosts", [String]()] = Set(newValue.map { $0.lowercased() }).sorted() }
    }

    func isHostApprovedOrLocal(_ urlString: String) -> Bool {
        guard let endpoint = Self.httpEndpoint(urlString) else { return false }
        let host = Self.endpointHost(endpoint)
        return ["localhost", "127.0.0.1", "::1"].contains(host) || approvedExternalHosts.contains(host)
    }

    func approveHost(for urlString: String) {
        guard let endpoint = Self.httpEndpoint(urlString) else { return }
        let host = Self.endpointHost(endpoint)
        lock.withLock {
            _ = approvedExternalHosts.insert(host)
        }
    }

    func recordRecentWorkspace(_ path: String) {
        guard !path.isEmpty else { return }
        lock.withLock {
            recentWorkspaces = [path] + recentWorkspaces
            selectedWorkspace = path
        }
    }

    func suggestedWorkspace(forAppName appName: String?) -> String {
        let mapped = appName.flatMap { appWorkspaceMap[$0] }
        return [mapped, selectedWorkspace, recentWorkspaces.first].compactMap { $0 }
            .first { !$0.isEmpty } ?? NSHomeDirectory()
    }

    func resolveBinaryPath(for preset: AIAgentPreset) -> String? {
        let explicitPath: String
        switch preset {
        case .hermes: explicitPath = hermesBinaryPath
        case .codex: explicitPath = codexBinaryPath
        case .claude: explicitPath = claudeBinaryPath
        default: return nil
        }
        if !explicitPath.isEmpty { return explicitPath }

        let name = preset.rawValue
        return lock.withLock {
            if let cached = binaryCache[name] { return cached }

            let result = Self.lookupInLoginShell(name: name)
            if let path = result?.searchPath, !path.isEmpty {
                loginShellPath = path
            }
            let candidates = [result?.binary].compactMap { $0 } + Self.fallbackDirectories.map { directory in
                URL(fileURLWithPath: directory).appendingPathComponent(name).path
            }
            let binary = candidates.first {
                $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0)
            }
            binaryCache[name] = .some(binary)
            return binary
        }
    }

    func clearBinaryCache() {
        lock.withLock {
            binaryCache.removeAll()
            loginShellPath = nil
        }
    }

    func launchEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let paths = lock.withLock { loginShellPath } ?? environment["PATH"] ?? ""
        var seen = Set<String>()
        environment["PATH"] = (paths.split(separator: ":").map(String.init) + Self.fallbackDirectories)
            .filter { seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }

    static func httpEndpoint(_ string: String) -> URLComponents? {
        guard let components = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.url != nil else { return nil }

        return components
    }

    static func endpointHost(_ endpoint: URLComponents) -> String {
        (endpoint.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    private subscript<Value>(key: String, fallback: Value) -> Value {
        get { defaults.object(forKey: "aiCapture" + key) as? Value ?? fallback }
        set { defaults.set(newValue, forKey: "aiCapture" + key) }
    }

    private static func normalizedWorkspaces(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for path in paths where !path.isEmpty && seen.insert(path).inserted {
            unique.append(path)
            if unique.count == 10 { break }
        }
        return unique
    }

    private static let fallbackDirectories = [
        "/opt/homebrew/bin", NSHomeDirectory() + "/.local/bin", "/usr/local/bin", "/usr/bin", "/bin",
    ]

    private static func lookupInLoginShell(name: String) -> (binary: String, searchPath: String)? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // The name is a built-in preset. NUL markers separate results from startup output.
        process.arguments = ["-lic", #"printf '\0%s\0%s\0' "$(command -v \#(name))" "$PATH""#]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let fields = String(decoding: output, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
        guard fields.count >= 4 else { return nil }
        return (String(fields[1]), String(fields[2]))
    }

    private func keychainQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
    }

    private func readKeychain(account: String) -> String {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func writeKeychain(_ value: String, account: String) {
        lock.withLock {
            let query = keychainQuery(account: account)
            if value.isEmpty {
                SecItemDelete(query as CFDictionary)
                return
            }
            let attributes = [kSecValueData as String: Data(value.utf8)]
            let status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
            if status == errSecDuplicateItem {
                SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
        }
    }
}
