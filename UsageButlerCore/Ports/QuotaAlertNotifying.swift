import Foundation
import UsageButlerDomain

public struct QuotaAlertPayload: Equatable, Sendable {
    public let title: String
    public let bodyLines: [String]

    let events: [QuotaAlertReceipt.Event]

    public init(title: String, bodyLines: [String], events: [QuotaAlertReceipt.Event] = []) {
        self.events = events
        self.title = title
        self.bodyLines = bodyLines
    }
}

/// A delivery channel for quota exhaustion and reset alerts. Implementations own their
/// transport; a typed failure is reported per channel and must never affect
/// sibling channels.
public protocol QuotaAlertNotifier: Actor {
    /// One-time channel setup (e.g. system authorization). Failures are the
    /// channel's own concern and surface through `send`.
    func prepare() async

    func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure>
    func deliver(_ payload: QuotaAlertPayload, retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt
}

/// A configurable channel must bind the accepted destination through the
/// final launch check. System notifications have no such destination.
public protocol AddressedQuotaAlertNotifier: QuotaAlertNotifier {
    func deliver(_ payload: QuotaAlertPayload, destination: String?,
                 beforeLaunch: (@Sendable () async -> Bool)?,
                 rejected: (@Sendable () async -> Void)?,
                 retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt
}

public struct QuotaAlertAttempt: Sendable {
    /// Scoped to an original notification. A channel signals at actual handoff,
    /// independently of when its completion callback or retry finishes.
    @TaskLocal public static var didStart: (@Sendable () -> Void)?

    public let result: Result<Void, ProviderFailure>
    public let count: Int
    public init(_ result: Result<Void, ProviderFailure>, count: Int = 1) { self.result = result; self.count = count }
}

public extension QuotaAlertNotifier {
    func deliver(_ payload: QuotaAlertPayload, retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt {
        .init(await send(payload))
    }
}

/// Persists quota alert state across launches. Plain stable metric keys store
/// exhaustion cycle markers; private namespaced keys may store versioned reset
/// observations used for edge detection and deduplication.
public protocol QuotaAlertMarkerStore: Actor {
    func loadMarkers() async -> [String: String]
    func saveMarkers(_ markers: [String: String]) async
}
