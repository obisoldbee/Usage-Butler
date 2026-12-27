import Foundation
import Security
import UsageButlerCore
import UsageButlerDomain

/// Reads quota on demand through the official CLI. The caller owns when to query.
public actor AntigravityQuotaQuery {
    public enum QueryError: LocalizedError, Equatable, Sendable {
        case cliNotFound
        case untrustedCLI
        case unsupportedVersion
        case alreadyRunning
        case timedOut
        case queryFailed
        case invalidQuota

        public var errorDescription: String? {
            switch self {
            case .cliNotFound:
                String(localized: "未找到 Antigravity CLI，请先安装官方 agy。")
            case .untrustedCLI:
                String(localized: "无法验证 agy 的 Google 签名，请检查 CLI 安装来源。")
            case .unsupportedVersion:
                String(localized: "当前 agy 版本未通过只读查询检查，请更新官方 CLI。")
            case .alreadyRunning:
                String(localized: "正在查询 Antigravity 额度。")
            case .timedOut:
                String(localized: "Antigravity 查询超时，请稍后重试。")
            case .queryFailed:
                String(localized: "Antigravity 查询失败，请确认 agy 已登录并重试。")
            case .invalidQuota:
                String(localized: "Antigravity 返回的额度数据无法识别。")
            }
        }
    }

    private let processClient: any ChildProcessClient
    private let locate: @Sendable () throws -> URL
    private let validateSignature: @Sendable (URL) -> Bool
    private let homeDirectoryURL: URL
    private var isRunning = false

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(
            processClient: OneShotChildProcessClient(),
            locate: {
                try CLIExecutableLocator().locate(
                    executableName: "agy",
                    pathEntries: [
                        home.appendingPathComponent(".local/bin", isDirectory: true).path,
                        "/opt/homebrew/bin",
                        "/usr/local/bin"
                    ]
                ).resolvedFileURL
            },
            validateSignature: Self.hasGoogleSignature,
            homeDirectoryURL: home
        )
    }

    init(
        processClient: any ChildProcessClient,
        locate: @escaping @Sendable () throws -> URL,
        validateSignature: @escaping @Sendable (URL) -> Bool,
        homeDirectoryURL: URL
    ) {
        self.processClient = processClient
        self.locate = locate
        self.validateSignature = validateSignature
        self.homeDirectoryURL = homeDirectoryURL
    }

    public func refresh() async throws -> AntigravityQuotaSnapshot {
        try Task.checkCancellation()
        guard !isRunning else { throw QueryError.alreadyRunning }
        isRunning = true
        defer { isRunning = false }

        let (executable, environment) = try await verifiedCLI()
        return try await readUsage(executable, environment: environment)
    }

    func verifiedCLI() async throws -> (URL, [String: String]) {
        try Task.checkCancellation()
        let executable: URL
        do { executable = try locate() }
        catch { throw QueryError.cliNotFound }
        guard validateSignature(executable) else { throw QueryError.untrustedCLI }

        // The verified CLI owns its sign-in state under HOME. No API keys,
        // parent-shell variables or proxy credentials are passed to the child.
        let environment = try MinimalChildEnvironmentBuilder().build(
            pathEntries: ["/usr/bin", "/bin", "/usr/sbin", "/sbin"],
            homeDirectoryURL: homeDirectoryURL
        ).variables
        let version = try await run(ChildProcessRequest(
            executableURL: executable,
            arguments: ["--version"],
            environment: environment,
            standardInput: nil,
            limits: .init(timeout: .seconds(5), standardOutputByteLimit: 4096,
                          standardErrorByteLimit: 4096, lineLimit: 16)
        ))
        guard Self.supportsReadOnlyUsage(version) else { throw QueryError.unsupportedVersion }
        try Task.checkCancellation()
        return (executable, environment)
    }

    private func readUsage(_ executable: URL, environment: [String: String]) async throws -> AntigravityQuotaSnapshot {
        // Older releases could treat slash input as a model prompt. The
        // version gate and per-process override are deliberate; never retry
        // with different arguments if the quota call fails.
        let output = try await run(ChildProcessRequest(
            executableURL: executable,
            arguments: ["--settings", #"{"disableSlashCommands":false}"#,
                        "-p", "/usage", "--output-format", "json"],
            environment: environment,
            standardInput: nil,
            limits: .init(timeout: .seconds(25), standardOutputByteLimit: 128 * 1024,
                          standardErrorByteLimit: 8 * 1024, lineLimit: 2048)
        ))
        try Task.checkCancellation()
        guard let json = String(data: output, encoding: .utf8),
              let snapshot = try? AntigravityQuotaSnapshot.parse(json) else {
            throw QueryError.invalidQuota
        }
        return snapshot
    }

    private func run(_ request: ChildProcessRequest) async throws -> Data {
        switch await processClient.run(request) {
        case let .success(output) where output.termination == .exited(code: 0):
            return output.standardOutput
        case let .failure(failure) where failure.code == .timedOut:
            throw QueryError.timedOut
        case let .failure(failure) where failure.code == .cancelled:
            throw CancellationError()
        default:
            throw QueryError.queryFailed
        }
    }

    private static func supportsReadOnlyUsage(_ data: Data) -> Bool {
        guard let output = String(data: data, encoding: .utf8) else { return false }
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3,
              components.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let major = Int(components[0]), let minor = Int(components[1]),
              let patch = Int(components[2]) else { return false }
        // v1.1.11 introduced the structured non-interactive /usage response.
        // Restrict this command contract to the verified major version.
        return major == 1 && (minor > 1 || (minor == 1 && patch >= 11))
    }

    private static func hasGoogleSignature(_ url: URL) -> Bool {
        let identity = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(identity as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(
            code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement
        ) == errSecSuccess
    }
}
