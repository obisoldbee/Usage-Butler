import Foundation
import UsageButlerCore
import UsageButlerDomain

/// Reuses the executables chosen for quota reads. No shell, inherited project
/// directory, user-provided arguments, API keys or PATH lookup at invocation.
public actor WakeupCLI: QuotaResetWakeupRunner {
    private let codex: URL?
    private let miniMax: URL?
    private let environment: [String: String]
    private let agy: AntigravityQuotaQuery
    private let process: any ChildProcessClient
    private var agyIDs: Set<String> = []
    private var directoryError: WakeupFailure?

    public init(
        codex: URL?, miniMax: URL?, environment: MinimalChildEnvironment?,
        agy: AntigravityQuotaQuery, process: any ChildProcessClient = OneShotChildProcessClient()
    ) {
        self.codex = codex
        self.miniMax = miniMax
        self.environment = environment?.variables ?? [:]
        self.agy = agy
        self.process = process
    }

    private func codexCache() -> Data? {
        environment["HOME"].flatMap { home -> Data? in
            let url = URL(fileURLWithPath: home).appendingPathComponent(".codex/models_cache.json")
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_777_216 else {
                return nil
            }
            return try? Data(contentsOf: url)
        }
    }

    public func codexCatalog() -> WakeupCatalog { .init(codex: codexCache()) }

    public func catalog() async -> WakeupCatalog {
        let data = codexCache()
        do {
            let (path, env) = try await agy.verifiedCLI()
            let result = await process.run(
                .init(
                    executableURL: path, arguments: ["models"], environment: env,
                    standardInput: nil,
                    limits: .init(
                        timeout: .seconds(8), standardOutputByteLimit: 256 * 1024,
                        standardErrorByteLimit: 8192, lineLimit: 4096),
                    nonZeroExitPolicy: .returnBoundedOutput))
            let output = try result.get()
            guard output.termination == .exited(code: 0) else { throw Self.exitFailure(output) }
            guard let text = String(data: output.standardOutput, encoding: .utf8) else { throw WakeupFailure.model }
            let resultCatalog = WakeupCatalog(codex: data, antigravity: text)
            guard !resultCatalog.models(for: .antigravityGemini).isEmpty
                || !resultCatalog.models(for: .antigravityClaudeGPT).isEmpty
            else { throw Self.exitFailure(output, fallback: .model) }
            agyIDs = Set(
                text.split(whereSeparator: \.isNewline).compactMap { row in
                    let fields = row.split(separator: "\t", maxSplits: 1)
                    return fields.count == 2 ? String(fields[0]) : nil
                })
            directoryError = nil
            return resultCatalog
        } catch {
            directoryError = Self.failure(error)
            agyIDs = []
            return .init(codex: data, antigravityFailure: directoryError)
        }
    }

    private static func failure(_ error: Error) -> WakeupFailure {
        if let error = error as? WakeupFailure { return error }
        if error is CancellationError { return .cancelled }
        if let error = error as? ProviderFailure {
            switch error.code {
            case .timedOut: return .timeout
            case .authenticationRequired, .authenticationExpired: return .authentication
            case .missingExecutable: return .missing
            case .cancelled: return .cancelled
            default: return .nonzero
            }
        }
        switch error as? AntigravityQuotaQuery.QueryError {
        case .cliNotFound: return .missing
        case .untrustedCLI, .unsupportedVersion: return .untrusted
        case .timedOut: return .timeout
        case .queryFailed, .alreadyRunning, .invalidQuota, nil: return .nonzero
        }
    }

    private static func exitFailure(_ output: ChildProcessOutput, fallback: WakeupFailure = .nonzero) -> WakeupFailure {
        let error = String(decoding: output.redactedStandardError + output.standardOutput, as: UTF8.self).lowercased()
        if [
            "unauthorized", "authentication", "login required", "not logged in", "401", "invalid api key",
            "no credentials", "please login", "please log in", "sign in required", "token expired",
            "not authenticated", "unauthenticated", "please sign in", "not signed in", "agy login", "agy auth login",
        ].contains(where: error.contains) { return .authentication }
        if error.contains("timed out") || error.contains("deadline exceeded") || error.contains("timeout") {
            return .timeout
        }
        return fallback
    }

    public func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure> {
        guard WakeupCatalog.isModelID(request.model), !Task.isCancelled else { return .failure(.model) }
        let path: URL
        let env: [String: String]
        switch request.target {
        case .openAICodex:
            guard let codex, let home = environment["HOME"] else { return .failure(.missing) }
            guard let level = request.effort, WakeupCatalog.levels.contains(level) else { return .failure(.model) }
            path = codex
            let proxy = environment.filter { MinimalChildEnvironmentBuilder.allowedProxyKeys.contains($0.key) }
            guard
                let isolated = try? MinimalChildEnvironmentBuilder().build(
                    pathEntries: [
                        codex.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                        "/usr/bin", "/bin", "/usr/sbin", "/sbin",
                    ],
                    homeDirectoryURL: URL(fileURLWithPath: home), explicitProxyEnvironment: proxy
                )
            else { return .failure(.missing) }
            env = isolated.variables
        case .miniMaxGeneral:
            guard let miniMax, environment["HOME"] != nil else { return .failure(.missing) }
            path = miniMax
            env = environment
        case .antigravityGemini, .antigravityClaudeGPT:
            let familyMatches =
                request.target == .antigravityGemini
                ? request.model.hasPrefix("gemini-")
                : request.model.hasPrefix("claude-") || request.model.hasPrefix("gpt-")
            guard familyMatches, agyIDs.contains(request.model) else { return .failure(directoryError ?? .model) }
            do { (path, env) = try await agy.verifiedCLI() } catch { return .failure(Self.failure(error)) }
        }
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("UsageButler-Wake-\(UUID())", isDirectory: true)
        do {
            try manager.createDirectory(
                at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return .failure(.directory) }
        defer { try? manager.removeItem(at: temp) }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let command = Self.command(request, executable: path, environment: env, directory: temp)
        switch await process.run(command, authorizedBy: request.authorize) {
        case .failure(let error): return .failure(Self.failure(error))
        case .success(let output): return Self.reply(output, for: request.target)
        }
    }

    static func command(
        _ request: WakeupRequest, executable: URL, environment: [String: String],
        directory: URL
    ) -> ChildProcessRequest {
        let seconds = request.timeout.rawValue
        let arguments: [String]
        var input: Data?
        switch request.target {
        case .openAICodex:
            // User hooks can also reside outside config.toml. Disable the
            // separate feature, local tool execution and plugin discovery.
            arguments = [
                "exec", "--ephemeral", "--ignore-user-config", "--ignore-rules",
                "--disable", "hooks", "--disable", "plugins", "--disable", "shell_tool",
                "--disable", "multi_agent_v2", "--sandbox", "read-only", "--no-read-memories",
                "--no-subagents", "--web-search", "disabled", "--skip-git-repo-check",
                "-C", directory.path, "-m", request.model, "--effort", request.effort ?? "low", "-",
            ]
            input = Data(request.prompt.utf8)
        case .miniMaxGeneral:
            arguments = [
                "text", "chat", "--model", request.model, "--message", "user:" + request.prompt,
                "--max-tokens", "128", "--non-interactive", "--quiet", "--output", "json",
                "--timeout", String(seconds),
            ]
        case .antigravityGemini, .antigravityClaudeGPT:
            arguments = [
                "--print=\(request.prompt)", "--output-format", "json", "--print-timeout", "\(seconds)s",
                "--disable-slash-commands", "--sandbox", "--model", request.model,
            ]
        }
        return .init(
            executableURL: executable, arguments: arguments, environment: environment,
            standardInput: input,
            limits: .init(
                timeout: .seconds(seconds), standardOutputByteLimit: 128 * 1024,
                standardErrorByteLimit: 64 * 1024, lineLimit: 4096),
            nonZeroExitPolicy: .returnBoundedOutput, isolatedWorkingDirectory: directory)
    }

    private static func hasError(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: false
        case let text as String: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let object as [String: Any]: !object.isEmpty
        case let array as [Any]: !array.isEmpty
        case let flag as Bool: flag
        default: true
        }
    }

    private static func failedCode(_ raw: Any?, allowHTTP: Bool = true) -> Bool {
        guard let raw, !(raw is NSNull) else { return false }
        let code = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (raw as? NSNumber)?.stringValue
        guard let code else { return true }
        return code != "0" && !(allowHTTP && code == "200")
    }

    private static func failedEnvelope(_ node: [String: Any], base: Bool = false) -> Bool {
        if hasError(node["error"]) || failedCode(node["code"], allowHTTP: !base)
            || failedCode(node["status_code"], allowHTTP: !base) { return true }
        let status = (node["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let status, ["ERROR", "FAILED", "FAILURE", "CANCELLED", "TIMEOUT"].contains(status) { return true }
        if let nested = node["base_resp"] as? [String: Any], failedEnvelope(nested, base: true) { return true }
        return node["is_error"] as? Bool == true || node["success"] as? Bool == false
            || node["ok"] as? Bool == false || node["type"] as? String == "error"
    }

    // Inspect every recognized branch before extracting the first answer.
    // A mixed array must not make a failed envelope disappear via a failed cast.
    private static func validReplyTree(_ node: [String: Any], base: Bool = false) -> Bool {
        guard !failedEnvelope(node, base: base) else { return false }
        for key in ["data", "message", "base_resp"] {
            guard let value = node[key] else { continue }
            guard let child = value as? [String: Any],
                  validReplyTree(child, base: base || key == "base_resp") else { return false }
        }
        for key in ["choices", "content"] {
            guard let value = node[key] else { continue }
            if key == "content", value is String { continue }
            guard let items = value as? [[String: Any]], !items.isEmpty,
                  items.allSatisfy({ validReplyTree($0, base: base) }) else { return false }
        }
        return true
    }

    static func reply(_ output: ChildProcessOutput, for target: ResetAutoWakeupTarget) -> Result<String, WakeupFailure>
    {
        let data = output.standardOutput
        let parsed = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        let json = parsed as? [String: Any]
        if target == .miniMaxGeneral, let json, !validReplyTree(json) {
            return .failure(exitFailure(output))
        }
        let body = (json?["data"] as? [String: Any]) ?? json
        let choice = (body?["choices"] as? [[String: Any]])?.first
        let message = (choice?["message"] as? [String: Any]) ?? (body?["message"] as? [String: Any]) ?? body
        let blocks = message?["content"] as? [[String: Any]]
        // Validate the same path used for extraction, including the selected
        // choice, assistant message and content blocks. Errors override text.
        let nodes = [json, body, choice, message].compactMap { $0 }
        let envelopes = nodes + (blocks ?? [])
        let unsuccessful = envelopes.contains { failedEnvelope($0) }
        guard output.termination == .exited(code: 0), !unsuccessful else {
            return .failure(exitFailure(output))
        }
        let text: String?
        switch target {
        case .openAICodex, .miniMaxGeneral:
            // mmx 1.0.31 --quiet prints extracted text even with --output json.
            // Never treat a structured error, request echo or reasoning as text.
            if let message {
                // Codex returns the final assistant text. It can itself be a
                // user-requested JSON value rather than a protocol envelope.
                if target == .openAICodex, let json, !json.isEmpty,
                   json.keys.allSatisfy({ !["message", "choices", "content", "type", "role", "reasoning",
                                            "thinking", "data", "error", "status", "code", "base_resp"].contains($0) }) {
                    text = String(data: data, encoding: .utf8)
                    break
                }
                guard nodes.allSatisfy({ node in
                    (node["role"] == nil || node["role"] as? String == "assistant")
                        && (node["type"] == nil || ["message", "assistant", "text", "output_text"]
                            .contains(node["type"] as? String ?? ""))
                }) else {
                    return .failure(.empty)
                }
                if let blocks {
                    text = blocks.compactMap { block -> String? in
                        guard block["role"] == nil || block["role"] as? String == "assistant",
                            ["text", "output_text"].contains(block["type"] as? String ?? "")
                        else { return nil }
                        return block["text"] as? String
                    }.joined()
                } else {
                    text = message["content"] as? String ?? message["text"] as? String ?? message["reply"] as? String
                }
            } else {
                let plain = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard parsed == nil || parsed is NSNumber || parsed is String,
                      let plain, !plain.hasPrefix("{"), !plain.hasPrefix("[") else {
                    return .failure(.empty)
                }
                text = plain
            }
        case .antigravityGemini, .antigravityClaudeGPT:
            guard json?["status"] == nil || (json?["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "SUCCESS" else { return .failure(.nonzero) }
            text = json?["response"] as? String ?? json?["result"] as? String ?? json?["text"] as? String
        }
        guard let answer = text?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty else {
            return .failure(.empty)
        }
        return .success(answer)
    }
}
