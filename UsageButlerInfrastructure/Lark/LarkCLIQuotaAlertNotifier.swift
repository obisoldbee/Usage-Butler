import Foundation
import UsageButlerCore
import UsageButlerDomain

public enum LarkCLIQuotaAlertAvailability: Equatable, Sendable {
    case ready
    case needsSetup
    case needsChatID
    case unavailable
}

public enum LarkQuotaAlertConfiguration {
    public static func validatedChatID(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.count <= 256 else {
            return nil
        }

        let disallowedCharacters = CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters)
        guard trimmed.rangeOfCharacter(from: disallowedCharacters) == nil else {
            return nil
        }
        return trimmed
    }
}

/// Performs the CLI's local, read-only auth-status check for the Bot identity
/// used by quota alerts. It never starts login and never sends a message.
public actor LarkCLIQuotaAlertStatusReader {
    private struct Envelope: Decodable {
        struct Identities: Decodable {
            struct Bot: Decodable {
                let status: String
                let available: Bool
            }

            let bot: Bot?
        }

        let ok: Bool?
        let identities: Identities?
    }

    private let processClient: any ChildProcessClient
    private let executableURL: URL
    private let environment: [String: String]
    private let isDestinationConfigured: @Sendable () -> Bool

    public init(
        processClient: any ChildProcessClient,
        executableURL: URL,
        baseEnvironment: [String: String],
        isDestinationConfigured: @escaping @Sendable () -> Bool
    ) {
        self.processClient = processClient
        self.executableURL = executableURL
        self.environment = larkQuotaAlertEnvironment(
            baseEnvironment: baseEnvironment
        )
        self.isDestinationConfigured = isDestinationConfigured
    }

    public init(
        processClient: any ChildProcessClient,
        executableURL: URL,
        baseEnvironment: [String: String],
        isDestinationConfigured: Bool
    ) {
        self.init(
            processClient: processClient,
            executableURL: executableURL,
            baseEnvironment: baseEnvironment,
            isDestinationConfigured: { isDestinationConfigured }
        )
    }

    public func read() async -> LarkCLIQuotaAlertAvailability {
        let request = ChildProcessRequest(
            executableURL: executableURL,
            arguments: ["auth", "status", "--json"],
            environment: environment,
            standardInput: nil,
            limits: ChildProcessLimits(
                timeout: LarkCLIQuotaAlertNotifier.Contract.timeout,
                standardOutputByteLimit: LarkCLIQuotaAlertNotifier.Contract.standardOutputByteLimit,
                standardErrorByteLimit: LarkCLIQuotaAlertNotifier.Contract.standardErrorByteLimit,
                lineLimit: LarkCLIQuotaAlertNotifier.Contract.lineLimit
            )
        )

        guard case let .success(output) = await processClient.run(request),
              let envelope = try? JSONDecoder().decode(
                  Envelope.self,
                  from: output.standardOutput
              ) else {
            return .unavailable
        }
        if let bot = envelope.identities?.bot {
            guard bot.status == "ready" && bot.available else {
                return .needsSetup
            }
            return isDestinationConfigured() ? .ready : .needsChatID
        }
        return envelope.ok == false ? .needsSetup : .unavailable
    }
}

/// Delivers quota-exhaustion alerts to a Feishu chat via the local
/// `lark-cli` executable.
///
/// Credentials never enter the app: the CLI authenticates from its own
/// login state under the user's home directory. The success contract is
/// exit status 0 (enforced by the process client) plus a stdout JSON
/// envelope with `ok == true`; anything else is a typed failure.
public actor LarkCLIQuotaAlertNotifier: AddressedQuotaAlertNotifier {
    public enum Contract {
        public static let timeout: Duration = .seconds(20)
        public static let standardOutputByteLimit = 64 * 1024
        public static let standardErrorByteLimit = 16 * 1024
        public static let lineLimit = 400

        /// Notification-suppression flags; they carry no credential value.
        public static let environmentFlags: [String: String] = [
            "LARKSUITE_CLI_NO_UPDATE_NOTIFIER": "1",
            "LARKSUITE_CLI_NO_SKILLS_NOTIFIER": "1"
        ]
    }

    private struct Envelope: Decodable {
        let ok: Bool
    }

    private let processClient: any ChildProcessClient
    private let executableURL: URL
    private let environment: [String: String]
    private let chatIDProvider: @Sendable () -> String?

    public init(
        processClient: any ChildProcessClient,
        executableURL: URL,
        baseEnvironment: [String: String],
        chatIDProvider: @escaping @Sendable () -> String?
    ) {
        self.processClient = processClient
        self.executableURL = executableURL
        self.environment = larkQuotaAlertEnvironment(
            baseEnvironment: baseEnvironment
        )
        self.chatIDProvider = chatIDProvider
    }

    public init?(
        processClient: any ChildProcessClient,
        executableURL: URL,
        baseEnvironment: [String: String],
        chatID: String
    ) {
        guard let validated = LarkQuotaAlertConfiguration.validatedChatID(chatID) else {
            return nil
        }
        self.init(
            processClient: processClient,
            executableURL: executableURL,
            baseEnvironment: baseEnvironment,
            chatIDProvider: { validated }
        )
    }

    public func prepare() async {}

    public func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
        guard let rawChatID = chatIDProvider(),
              let chatID = LarkQuotaAlertConfiguration.validatedChatID(rawChatID) else {
            return .failure(Self.destinationMissing)
        }

        return await transmit(payload, to: chatID)
    }

    public func deliver(_ payload: QuotaAlertPayload, retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt {
        await deliver(payload, destination: nil, retryAllowed: retryAllowed)
    }

    public func deliverFollowup(_ payload: QuotaAlertPayload, to destination: String,
                                permission: WakeupCoordinator.DeliveryCheck,
                                enabled: @escaping @Sendable () -> Bool) async -> WakeupReceipt.Delivery {
        let attempt = await deliver(payload, destination: destination, beforeLaunch: {
            guard enabled() else { return false }
            return await permission()
        }, rejected: { await permission.recordRejection() }) {
            guard enabled() else { return false }
            return await permission.preflight()
        }
        guard attempt.count > 0 else { return .unsent }
        switch attempt.result {
        case .success: return .accepted
        case let .failure(error):
            return error.diagnosticCode == Self.rejected.diagnosticCode ? .failed : .uncertain
        }
    }

    public func deliver(_ payload: QuotaAlertPayload, destination: String?,
                        beforeLaunch: (@Sendable () async -> Bool)? = nil,
                        rejected: (@Sendable () async -> Void)? = nil,
                        retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt {
        guard let chatID = chatIDProvider().flatMap(LarkQuotaAlertConfiguration.validatedChatID) else {
            return .init(.failure(Self.destinationMissing), count: 0)
        }
        guard destination == nil || destination == chatID else {
            return .init(.failure(Self.destinationMissing), count: 0)
        }
        if destination != nil, !(await retryAllowed()) {
            return .init(.failure(Self.destinationMissing), count: 0)
        }
        let gate = destination == nil ? nil : (beforeLaunch ?? retryAllowed)
        let first = await attempt(payload, to: chatID, authorizedBy: gate)
        // Only an explicit negative acknowledgement permits a single retry.
        // Freeze the destination and never resend an ambiguous timeout/response.
        if case let .failure(f) = first.result, f.diagnosticCode == Self.rejected.diagnosticCode {
            await rejected?()
            guard await retryAllowed(), !Task.isCancelled,
                  chatIDProvider().flatMap(LarkQuotaAlertConfiguration.validatedChatID) == chatID else { return first }
            let retry = await attempt(payload, to: chatID, authorizedBy: gate)
            if retry.count > 0 { return .init(retry.result, count: first.count + retry.count) }
        }
        return first
    }

    private final class Handoff: @unchecked Sendable {
        private let lock = NSLock()
        private var authorized = false
        func mark() { lock.withLock { authorized = true } }
        var count: Int { lock.withLock { authorized ? 1 : 0 } }
    }

    private func attempt(_ payload: QuotaAlertPayload, to chatID: String,
                         authorizedBy gate: (@Sendable () async -> Bool)?) async -> QuotaAlertAttempt {
        guard let gate else { return .init(await transmit(payload, to: chatID)) }
        let handoff = Handoff()
        let result = await transmit(payload, to: chatID) { [chatIDProvider] in
            guard !Task.isCancelled, chatIDProvider().flatMap(LarkQuotaAlertConfiguration.validatedChatID) == chatID,
                  await gate(), !Task.isCancelled,
                  chatIDProvider().flatMap(LarkQuotaAlertConfiguration.validatedChatID) == chatID else { return false }
            handoff.mark()
            return true
        }
        if case let .failure(failure) = result, failure.diagnosticCode.hasPrefix("process.launch.") {
            return .init(result, count: 0)
        }
        return .init(result, count: handoff.count)
    }

    private func transmit(_ payload: QuotaAlertPayload, to chatID: String,
                          permitted: (@Sendable () async -> Bool)? = nil) async -> Result<Void, ProviderFailure> {
        let text = ([payload.title] + payload.bodyLines)
            .joined(separator: "\n")
        let request = ChildProcessRequest(
            executableURL: executableURL,
            arguments: [
                "im", "+messages-send",
                "--as", "bot",
                "--chat-id", chatID,
                "--text", text,
                "--format", "json"
            ],
            environment: environment,
            standardInput: nil,
            limits: ChildProcessLimits(
                timeout: Contract.timeout,
                standardOutputByteLimit: Contract.standardOutputByteLimit,
                standardErrorByteLimit: Contract.standardErrorByteLimit,
                lineLimit: Contract.lineLimit
            )
        )

        switch await processClient.run(request, authorizedBy: permitted) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(output):
            guard let envelope = try? JSONDecoder().decode(
                Envelope.self,
                from: output.standardOutput
            ) else {
                return .failure(ProviderFailure(code: .protocolViolation, retryClass: .never,
                    userMessageKey: "quota.alert.lark.unconfirmed", diagnosticCode: "quotaAlert.lark.unconfirmed", recovery: nil))
            }
            guard envelope.ok else { return .failure(Self.rejected) }
            return .success(())
        }
    }

    private static let destinationMissing = ProviderFailure(
        code: .protocolViolation,
        retryClass: .never,
        userMessageKey: "quota.alert.lark.chat_id_missing",
        diagnosticCode: "quotaAlert.lark.chat_id_missing",
        recovery: nil
    )

    private static let rejected = ProviderFailure(
        code: .processFailed,
        retryClass: .backoff,
        userMessageKey: "quota.alert.lark.delivery_rejected",
        diagnosticCode: "quotaAlert.lark.ok_false",
        recovery: .retry
    )
}

private func larkQuotaAlertEnvironment(
    baseEnvironment: [String: String]
) -> [String: String] {
    LarkCLIQuotaAlertNotifier.Contract.environmentFlags.merging(
        baseEnvironment
    ) { _, baseValue in baseValue }
}
