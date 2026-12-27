import Foundation
import UsageButlerDomain

struct WakeupGrant: Equatable, Sendable {
    let revision: String
    let account: String
    let continuity: UInt64
    let delivery: UInt64
    let windows: [WakeupWindow: UInt64]

    // A local receipt still describes the same read after a chat change.
    // This comparison never authorizes delivery or spending.
    func sameReportScope(as other: Self?) -> Bool {
        guard let other else { return false }
        return revision == other.revision && account == other.account
            && continuity == other.continuity && windows == other.windows
    }

    func covers(_ prior: Self?, windows selected: Set<WakeupWindow>) -> Bool {
        guard let prior, revision == prior.revision, account == prior.account, continuity == prior.continuity else { return false }
        return selected.allSatisfy { windows[$0] == prior.windows[$0] }
    }
}

/// A cancellable rendezvous for one target's serial reporting job. An
/// unavailable channel also settles its slot. Completion and retries are
/// deliberately outside this barrier.
final class FirstAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Set<String>
    private let signal = AsyncStream<Void>.makeStream()

    init(_ channels: [String]) {
        pending = Set(channels)
        if pending.isEmpty { finish() }
    }

    func started(_ id: String) {
        if lock.withLock({ pending.remove(id) != nil && pending.isEmpty }) { finish() }
    }

    func finish() { signal.continuation.finish() }

    func wait() async {
        for await _ in signal.stream {}
    }
}

/// Capture opt-in before the first channel suspends. Comparing booleans after
/// the await alone misses off/on and destination A/B/A transitions.
final class WakeupGrants: NSObject, @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var delivery: UInt64 = 0
    var deliveryGeneration: UInt64 { lock.withLock { delivery } }
    private var continuity: [ResetAutoWakeupTarget: UInt64] = [:]
    private var interruptions: [ResetAutoWakeupTarget: [WakeupWindow: UInt64]] = [:]
    private var live: [ResetAutoWakeupTarget: WakeupReading] = [:]
    private struct Origin {
        let at: Date
        let source: ProviderSourceIdentity?
        let sameWindows: Set<WakeupWindow>
    }
    private var checking: [ResetAutoWakeupTarget: WakeupTrigger] = [:]

    // Register before joining the feed's marker queue. A refresh can cover
    // an accepted sample whose tracker has not run yet. Snapshot the overlap
    // at report time, never subscribe to future reads.
    struct Assessment: Sendable {
        let id = UUID()
        let target: ResetAutoWakeupTarget
        let observed: Date
        let arrived: Date
        let evaluated = FirstAttempts(["tracker"])
    }

    struct ResetFact: Sendable {
        let event: WakeupTrigger
        let destination: String?
        let attempts: FirstAttempts
    }

    private var evaluating: [UUID: Assessment] = [:]
    private var recent: [ResetAutoWakeupTarget: [WakeupWindow: ResetFact]] = [:]

    func register(_ samples: [Assessment]) {
        lock.withLock { for item in samples { evaluating[item.id] = item } }
    }

    func evaluated(_ samples: [Assessment]) {
        lock.withLock { for item in samples { evaluating[item.id] = nil } }
        for item in samples { item.evaluated.finish() }
    }

    func remember(_ fact: ResetFact, for window: WakeupWindow) {
        lock.withLock { recent[fact.event.target, default: [:]][window] = fact }
    }

    enum PeerEvidence: Sendable {
        case resetOnly
        case comparable(ResetFact)
    }

    func coveredPeer(of event: WakeupTrigger, through fresh: WakeupReading,
                     destination: String?) async -> PeerEvidence? {
        guard let grant = event.grant, event.resetWindows.count == 1, let first = event.resetWindows.first,
              event.boundary(for: first) != nil else { return nil }
        let other: WakeupWindow = first == .weekly ? .fiveHour : .weekly
        func matches(_ fact: ResetFact, delivery: UInt64) -> Bool {
            // Only an irrevocably unsendable job can use a fact across routes.
            if grant.delivery != delivery { return grant.sameReportScope(as: fact.event.grant) }
            return fact.event.grant == grant && fact.destination == destination
        }
        // An already submitted read can disprove apparent activation even
        // outside the round. Only its tracker decision is needed in that case.
        let checkActivation = event.target == .openAICodex && event.discoversActivation(other, in: fresh)
        // A missing week breaks pairing, but the tracker can still confirm a
        // reset on this very read. Its new deadline cannot prove activation.
        func confirmsResetOnly(_ fact: ResetFact, in scope: WakeupGrant) -> Bool {
            let reading = fact.event.reading
            return checkActivation && other == .weekly && scope.covers(grant, windows: [first])
                && scope.windows[other] != grant.windows[other] && scope.sameReportScope(as: fact.event.grant)
                && fresh.source == event.reading.source && fresh.at > event.reading.at && reading.at == fresh.at
                && fresh.matches(reading, windows: [other])
                && reading.samples[other]?.resetAt == fresh.samples[other]?.resetAt
                && reading.samples[other]?.remaining == fresh.samples[other]?.remaining
        }
        let submitted = snapshot(event.target)
        let accepted: [Assessment] = lock.withLock {
            // Persistence can publish the same sample again. Its tracker
            // decision is final, even if its original marker write is pending.
            if let fact = recent[event.target]?[other], fact.event.reading.at == fresh.at,
               matches(fact, delivery: delivery) || confirmsResetOnly(fact, in: submitted) { return [] }
            return evaluating.values.filter {
                $0.target == event.target && $0.observed <= fresh.at
                    && $0.observed > event.reading.at
                    && (checkActivation || WakeupLedger.withinRound(event, arrived: $0.arrived, observed: $0.observed))
            }
        }
        for item in accepted { await item.evaluated.wait() }
        let current = snapshot(event.target)
        guard !Task.isCancelled, let peer = lock.withLock({ recent[event.target]?[other] }),
              peer.event.reading.isCurrent([other], at: fresh.at),
              fresh.matches(peer.event.reading, windows: [other]) else { return nil }
        if current.sameReportScope(as: grant), matches(peer, delivery: current.delivery) {
            return .comparable(peer)
        }
        return confirmsResetOnly(peer, in: current) ? .resetOnly : nil
    }

    // A confirmed reset can still be awaiting its first channel callback.
    // Expose the bound fact only until normal delivery hands it to the queue.
    private var announcing: [UUID: (event: WakeupTrigger, destination: String?)] = [:]

    func announce(_ event: WakeupTrigger, destination: String?, id: UUID) {
        lock.withLock { announcing[id] = (event, destination) }
    }

    func finishAnnouncement(_ id: UUID) {
        lock.withLock { announcing[id] = nil }
    }

    func announcements(for target: ResetAutoWakeupTarget, destination: String?) -> [WakeupTrigger] {
        lock.withLock {
            announcing.values.compactMap {
                $0.event.target == target && $0.destination == destination ? $0.event : nil
            }
        }
    }

    func beginCheck(_ trigger: WakeupTrigger) {
        lock.withLock { checking[trigger.target] = trigger }
    }

    func endCheck(_ target: ResetAutoWakeupTarget) {
        lock.withLock { checking[target] = nil }
    }
    private var dedicated: [ResetAutoWakeupTarget: [Origin]] = [:]
    private var observed: [String: String]
    private static let keys = [
        ProviderPreferenceKey.openAIEnabled, ProviderPreferenceKey.miniMaxEnabled,
        AntigravityQuotaRefresh.enabledKey, ProviderPreferenceKey.quotaAlertsEnabled,
        ProviderPreferenceKey.larkQuotaAlertChatID
    ]

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        self.observed = Self.values(defaults)
        super.init()
        // The preference names contain literal dots. KVO would interpret them
        // as a path, losing a revoke/restore between two asynchronous checks.
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged),
                                                name: UserDefaults.didChangeNotification, object: defaults)
    }

    private static func values(_ defaults: UserDefaults) -> [String: String] {
        Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.string(forKey: $0) ?? "") })
    }

    @objc private func defaultsChanged() {
        let latest = Self.values(defaults)
        let changed = lock.withLock {
            let keys = Self.keys.filter { observed[$0] != latest[$0] }
            observed = latest
            // The original reminder is independent of automatic spending.
            if keys.contains(ProviderPreferenceKey.larkQuotaAlertChatID)
                || keys.contains(ProviderPreferenceKey.quotaAlertsEnabled) {
                delivery &+= 1
                if keys.contains(ProviderPreferenceKey.quotaAlertsEnabled) { recent.removeAll() }
            }
            return keys
        }
        for key in changed { invalidateSetting(key) }
    }

    private func invalidateSetting(_ key: String) {
        switch key {
        case ProviderPreferenceKey.openAIEnabled: invalidate(.openAICodex)
        case ProviderPreferenceKey.miniMaxEnabled: invalidate(.miniMaxGeneral)
        case AntigravityQuotaRefresh.enabledKey:
            invalidate(.antigravityGemini)
            invalidate(.antigravityClaudeGPT)
        case ProviderPreferenceKey.quotaAlertsEnabled: invalidateAll()
        default: break
        }
    }

    /// Called by the actual read owner, before projecting the result. A
    /// transient loss matters even if there is a good sample at the next await.
    func observe(_ sample: WakeupReading?, for target: ResetAutoWakeupTarget, recheck: Bool) {
        let broken = lock.withLock {
            let previous = live[target]
            live[target] = sample
            if recheck, let sample, sample.at != previous?.at {
                // Only suppress a repeated observation of the initiating period.
                // The other window may independently reset during a slow call.
                var same = Set<WakeupWindow>()
                if let trigger = checking[target] {
                    for window in trigger.cycles.keys where sample.matches(trigger.reading, windows: [window]) {
                        same.insert(window)
                    }
                }
                let origin = Origin(at: sample.at, source: sample.source, sameWindows: same)
                dedicated[target] = [origin] + (dedicated[target] ?? []).prefix(63)
            }
            guard let previous else { return false }
            guard let sample, previous.source == sample.source, sample.at >= previous.at else { return true }
            for (window, old) in previous.samples where old.remaining != nil {
                if let next = sample.samples[window], next.key == old.key,
                   let left = next.remaining, (0...100).contains(left) { continue }
                interruptions[target, default: [:]][window, default: 0] &+= 1
            }
            return false
        }
        if broken {
            lock.withLock { continuity[target, default: 0] &+= 1 }
            invalidate(target)
        }
    }

    func wasRecheck(_ reading: WakeupReading, for target: ResetAutoWakeupTarget) -> Bool {
        recheckedWindows(reading, for: target) != nil
    }

    func recheckedWindows(_ reading: WakeupReading, for target: ResetAutoWakeupTarget) -> Set<WakeupWindow>? {
        lock.withLock {
            dedicated[target]?.first { $0.at == reading.at && $0.source == reading.source }?.sameWindows
        }
    }

    func invalidateAll() {
        for target in ResetAutoWakeupTarget.allCases { invalidate(target) }
    }

    func invalidate(_ target: ResetAutoWakeupTarget, newAccount: Bool = false) {
        lock.withLock { recent[target] = nil }
        let key = "usageButler.wakeGrant." + target.rawValue
        defaults.set(UUID().uuidString, forKey: key)
        if newAccount { defaults.set(UUID().uuidString, forKey: key + ".account") }
    }

    func snapshot(_ target: ResetAutoWakeupTarget) -> WakeupGrant {
        let key = "usageButler.wakeGrant." + target.rawValue
        return .init(revision: defaults.string(forKey: key) ?? "",
                     account: defaults.string(forKey: key + ".account") ?? "",
                     continuity: lock.withLock { continuity[target] ?? 0 },
                     delivery: deliveryGeneration, windows: lock.withLock { interruptions[target] ?? [:] })
    }
}
