import Foundation
import OSLog
import UsageButlerDomain

/// One delivery channel (system notification, Feishu CLI message) with the
/// fixed identifier used in telemetry so outcomes stay attributable.
public struct QuotaAlertChannel: Sendable {
    public let id: String
    public let notifier: any QuotaAlertNotifier

    public init(id: String, notifier: any QuotaAlertNotifier) {
        self.id = id
        self.notifier = notifier
    }
}

/// Evaluates every committed provider snapshot for quota exhaustion and reset
/// edges, then dispatches aggregated payloads across all channels.
///
/// Channels succeed or fail independently; a failed channel is logged with
/// its typed failure code and never suppresses the other channels.
public actor QuotaAlertService {
    public enum Telemetry {
        public static let subsystem = "io.github.obisoldbee.UsageButler"
        public static let category = "QuotaAlerts"
    }

    private let channels: [QuotaAlertChannel]
    private let unavailableChannels: [String]
    private let markerStore: any QuotaAlertMarkerStore
    private let isAlertsEnabled: @Sendable () -> Bool
    private let logger = Logger(
        subsystem: Telemetry.subsystem,
        category: Telemetry.category
    )
    private var markers: [String: String]?
    private var markerLoadTask: Task<[String: String], Never>?
    private var markerSaveTask: Task<Void, Never>?
    private var lastEvaluatedFetchedAt: [ProviderID: Date] = [:]
    private var clearedThrough: [ProviderID: UInt64] = [:]
    private var isStopped = false
    private var deliveries: [String: Task<Void, Never>] = [:]
    private var deliveryRevision: [String: UInt64] = [:]
    private var wakeup: WakeupCoordinator?
    private var destination: @Sendable () -> String? = { nil }
    private var wakeupPreferences: (@Sendable () -> WakeupPreferences)?

    public func attachWakeup(_ coordinator: WakeupCoordinator,
                             preferences: (@Sendable () -> WakeupPreferences)? = nil,
                             destination: @escaping @Sendable () -> String?) {
        self.wakeup = coordinator
        self.wakeupPreferences = preferences
        self.destination = destination
    }

    // One value per producer. Each commit stamps the grant synchronously and
    // orders only marker evaluation, never channel latency or a model response.
    struct Commit: Sendable {
        var assessments: [WakeupGrants.Assessment] = []
        let alerts: Bool
        let chat: String?
        let deliveryGeneration: UInt64?
        let arrived: Date
        let grants: [ResetAutoWakeupTarget: WakeupGrant]
        let windows: [ResetAutoWakeupTarget: Set<WakeupWindow>]
    }

    public struct Feed: Sendable {
        enum Event: Sendable {
            case provider(ProviderProjection)
            case antigravity(AntigravityQuotaRefresh.AlertUpdate)
        }
        let service: QuotaAlertService
        let registry: WakeupGrants?
        let capture: @Sendable () -> Commit
        var pending: Task<Bool, Never>?

        @discardableResult
        mutating func submit(_ event: Event) -> Task<Bool, Never> {
            var commit = capture()
            if let registry, commit.alerts {
                func register(_ target: ResetAutoWakeupTarget, at date: Date) {
                    guard commit.windows[target]?.isEmpty == false else { return }
                    commit.assessments.append(.init(target: target, observed: date, arrived: commit.arrived))
                }
                switch event {
                case let .provider(projection):
                    if let data = projection.state.lastGood {
                        if data.providerID == .openAI { register(.openAICodex, at: data.fetchedAt) }
                        if data.providerID == .miniMax { register(.miniMaxGeneral, at: data.fetchedAt) }
                    }
                case .antigravity(.snapshot(let snapshot)):
                    register(.antigravityGemini, at: snapshot.importedAt)
                    register(.antigravityClaudeGPT, at: snapshot.importedAt)
                case .antigravity(.invalidate): break
                }
                registry.register(commit.assessments)
            }
            let next = Task { [pending, service, registry, commit] in
                defer { registry?.evaluated(commit.assessments) }
                _ = await pending?.value
                switch event {
                case let .provider(projection):
                    await service.consume(projection, commit: commit)
                case let .antigravity(update):
                    await service.consume(update, commit: commit)
                    if case .invalidate = update { return await service.retirementConfirmed() }
                }
                return true
            }
            pending = next
            return next
        }
    }

    public func makeFeed() -> Feed {
        Feed(service: self, registry: wakeup?.grants) { [wakeup, destination, wakeupPreferences, isAlertsEnabled] in
            var grants: [ResetAutoWakeupTarget: WakeupGrant] = [:]
            var windows: [ResetAutoWakeupTarget: Set<WakeupWindow>] = [:]
            let arrived = wakeup?.arrivalTime() ?? Date()
            let generation = wakeup?.grants.deliveryGeneration
            if let wakeup {
                for target in ResetAutoWakeupTarget.allCases { grants[target] = wakeup.grants.snapshot(target) }
                if let preferences = wakeupPreferences?(), preferences.enabled {
                    for target in ResetAutoWakeupTarget.allCases { windows[target] = preferences[target].windows }
                }
            }
            return Commit(alerts: isAlertsEnabled(), chat: destination(), deliveryGeneration: generation,
                          arrived: arrived, grants: grants, windows: windows)
        }
    }

    private func retirementConfirmed() async -> Bool {
        await markerSaveTask?.value
        let saved = await markerStore.loadMarkers()
        var cleared = saved
        QuotaWindowObservation.clear(sourceID: QuotaWindowObservation.antigravitySourceID, in: &cleared)
        return !isStopped && cleared == saved
    }

    func drainDeliveries() async {
        for delivery in deliveries.values { await delivery.value }
    }

    public init(
        channels: [QuotaAlertChannel],
        markerStore: any QuotaAlertMarkerStore,
        unavailableChannels: [String] = [],
        isAlertsEnabled: @escaping @Sendable () -> Bool
    ) {
        self.unavailableChannels = unavailableChannels
        self.channels = channels
        self.markerStore = markerStore
        self.isAlertsEnabled = isAlertsEnabled
    }

    /// Lets every channel perform startup work (e.g. notification
    /// authorization) before the first snapshot arrives.
    public func prepare() async {
        guard !isStopped else { return }
        let channels = self.channels
        await withTaskGroup(of: Void.self) { group in
            for channel in channels {
                group.addTask {
                    await channel.notifier.prepare()
                }
            }
        }
    }

    public func shutdown() {
        guard !isStopped else { return }
        isStopped = true
        markerLoadTask?.cancel()
        markerLoadTask = nil
        markers = nil
        lastEvaluatedFetchedAt = [:]
    }

    /// Called only after the cache has acknowledged removal. A previously
    /// buffered projection must not re-establish a retired comparison.
    public func cacheWasCleared(_ id: ProviderID, through revision: UInt64) async {
        deliveryRevision[id.rawValue, default: 0] &+= 1
        clearedThrough[id] = max(clearedThrough[id] ?? 0, revision)
        guard await loadMarkersIfNeeded(), var current = markers else { return }
        lastEvaluatedFetchedAt[id] = nil
        QuotaWindowObservation.clear(id, in: &current)
        if current != markers { await persist(current) }
    }

    /// Feeds one provider projection into the alert pipeline. Snapshots are
    /// deduplicated by `lastGood.fetchedAt`, so gate-only or failure-only
    /// re-projections never re-evaluate the same data.
    public func receive(_ projection: ProviderProjection) async {
        await consume(projection, commit: nil)
    }

    private func consume(_ projection: ProviderProjection, commit: Commit?) async {
        guard !isStopped else { return }
        let providerID = projection.state.id
        let snapshot = projection.state.lastGood
        if projection.isEnabled && !projection.openAIAccountMissing && snapshot == nil { return }
        guard await loadMarkersIfNeeded(), var current = markers else { return }
        if let floor = clearedThrough[providerID], projection.revision <= floor { return }
        // An account break can outlive an interrupted or delayed marker write.
        // Fence every comparable marker before either last-read check, including
        // when automatic wakeup is off. Never let a retired commit clear its heir.
        let account = providerID == .openAI ? wakeup?.grants.snapshot(.openAICodex).account : nil
        if let account {
            if let commit, commit.grants[.openAICodex]?.account != account { return }
            let key = "quota-account-generation|" + providerID.rawValue
            if (current[key] ?? "") != account {
                QuotaWindowObservation.clear(providerID, in: &current)
                lastEvaluatedFetchedAt[providerID] = nil
                current[key] = account
            }
        }
        if projection.openAIAccountMissing {
            deliveryRevision[providerID.rawValue, default: 0] &+= 1
            QuotaWindowObservation.clear(providerID, in: &current)
            // After a confirmed break the reducer has marked the retained
            // nodes stale. Its old timestamp cannot fence a new live read.
            lastEvaluatedFetchedAt[providerID] = nil
            if let snapshot, account?.isEmpty != false {
                lastEvaluatedFetchedAt[providerID] = snapshot.fetchedAt
                current["quota-last-read|" + providerID.rawValue] = String(snapshot.fetchedAt.timeIntervalSince1970)
            }
            if current != markers { await persist(current) }
            return
        }
        var currentMarkers = current
        guard projection.isEnabled else {
            deliveryRevision[providerID.rawValue, default: 0] &+= 1
            lastEvaluatedFetchedAt[providerID] = nil
            QuotaWindowObservation.clear(providerID, in: &currentMarkers)
            if currentMarkers != markers { await persist(currentMarkers) }
            return
        }
        guard let snapshot, snapshot.providerID == providerID,
              lastEvaluatedFetchedAt[providerID].map({ $0 < snapshot.fetchedAt }) ?? true else { return }
        let statuses = QuotaWindowObservation.actionable(snapshot)
        if statuses.isEmpty && !snapshot.observedZeroResetCredits {
            guard providerID == .openAI, case .fresh = projection.state.freshness else { return }
        }
        let timeKey = "quota-last-read|" + providerID.rawValue
        guard currentMarkers[timeKey].flatMap(Double.init).map({ $0 < snapshot.fetchedAt.timeIntervalSince1970 }) ?? true else { return }
        lastEvaluatedFetchedAt[providerID] = snapshot.fetchedAt
        QuotaWindowObservation.bindScope(snapshot, into: &currentMarkers)
        QuotaWindowObservation.observeResetCredits(snapshot, account: account, into: &currentMarkers)
        currentMarkers[timeKey] = String(snapshot.fetchedAt.timeIntervalSince1970)
        let prior = currentMarkers
        let outcome = QuotaExhaustionTracker.consume(statuses: statuses, observedAt: snapshot.fetchedAt, into: &currentMarkers)
        let direct = OpenAIWeeklyResetTracker.consume(data: snapshot, into: &currentMarkers)
            + QuotaWindowObservation.consume(snapshot, statuses: statuses, into: &currentMarkers)
        let exhaustedKeys = Set(outcome.freshExhaustions.map(\.metricKey))
        let recoveredKeys = Set(outcome.recoveries.map(\.metricKey))
        let resets = direct.filter { s in
            // A refill before an unchanged, still-future boundary proves
            // usability, not a new period (for example a manual Codex refill).
            guard providerID != .miniMax, recoveredKeys.contains(s.metricKey), let previous = prior[s.metricKey],
                  let old = QuotaExhaustionTracker.resetTimestamp(from: previous),
                  let status = statuses.first(where: { $0.metricKey == s.metricKey }) else { return true }
            return !(snapshot.fetchedAt.timeIntervalSince1970 < old
                && QuotaExhaustionTracker.isSameCycle(previous, status.cycleKey))
        }
        let resetKeys = Set(resets.map(\.metricKey))
        let groups: [(QuotaAlertKind, [QuotaMetricStatus])] = [
            (.exhausted, statuses.filter { exhaustedKeys.contains($0.metricKey) }),
            (.reset, resets),
            // MiniMax window refills are announced only by the qualified
            // general reset above. Video and same-window refills stay silent.
            (.recovered, providerID == .miniMax ? [] : outcome.recoveries.filter { !resetKeys.contains($0.metricKey) })
        ]
        let payloads = groups.compactMap { kind, values in
            values.isEmpty ? nil : QuotaAlertMessage.make(kind, values, data: snapshot)
        }
        await recordAndDispatch(payloads, at: snapshot.fetchedAt, markers: currentMarkers,
                                triggers: WakeupTrigger.provider(snapshot, resets: resets, prior: prior),
                                source: providerID.rawValue, commit: commit, resetIndex: groups[0].1.isEmpty ? 0 : 1)
    }

    /// Consumes live committed reads from the Antigravity query owner.
    /// Clearing or turning off the source drops its comparison baseline.
    public func receive(_ update: AntigravityQuotaRefresh.AlertUpdate) async {
        await consume(update, commit: nil)
    }

    private func consume(_ update: AntigravityQuotaRefresh.AlertUpdate, commit: Commit?) async {
        guard await loadMarkersIfNeeded(), var currentMarkers = markers else { return }
        let source = QuotaWindowObservation.antigravitySourceID
        switch update {
        case .invalidate:
            deliveryRevision[source, default: 0] &+= 1
            QuotaWindowObservation.clear(sourceID: source, in: &currentMarkers)
            if currentMarkers != markers { await persist(currentMarkers) }
        case let .snapshot(snapshot):
            let key = "quota-last-read|" + source
            let at = snapshot.importedAt.timeIntervalSince1970
            guard currentMarkers[key].flatMap(Double.init).map({ $0 < at }) ?? true else { return }
            currentMarkers[key] = String(at)
            let resets = QuotaWindowObservation.antigravityResets(snapshot, into: &currentMarkers)
            let rows = resets.map {
                QuotaAlertMessage.antigravityRow(group: $0.group, window: $0.window,
                                                remaining: $0.remaining, nextReset: $0.nextReset)
            }
            let payloads = rows.isEmpty ? [] : [QuotaAlertMessage.make(.reset, rows: rows, provider: "Antigravity")]
            await recordAndDispatch(payloads, at: snapshot.importedAt, markers: currentMarkers,
                                    triggers: WakeupTrigger.antigravity(snapshot, resets: resets),
                                    source: source, commit: commit)
        }
    }

    private func loadMarkersIfNeeded() async -> Bool {
        guard !isStopped else { return false }
        if markers == nil {
            let loadTask = markerLoadTask ?? Task { [markerStore] in
                await markerStore.loadMarkers()
            }
            markerLoadTask = loadTask
            let loadedMarkers = await loadTask.value
            guard !isStopped else { return false }
            // Another waiter may already have published and advanced the map
            // while this receive was suspended. Never replace that state.
            if markers == nil {
                markers = loadedMarkers
                markerLoadTask = nil
            }
        }
        return !isStopped
    }

    private func recordAndDispatch(
        _ payloads: [QuotaAlertPayload], at timestamp: Date, markers nextMarkers: [String: String],
        triggers: [WakeupTrigger], source: String, commit: Commit?, resetIndex: Int = 0
    ) async {
        var currentMarkers = nextMarkers
        // An opt-in while channels are in flight does not retroactively
        // authorize this reset. The coordinator checks again before spending.
        let selected: [WakeupTrigger]
        if let commit {
            selected = triggers.compactMap { event in
                guard let grant = commit.grants[event.target], let windows = commit.windows[event.target] else { return nil }
                var copy = event
                copy.cycles = event.cycles.filter { windows.contains($0.key) }
                copy.grant = grant
                copy.arrived = commit.arrived
                return copy.cycles.isEmpty ? nil : copy
            }
        } else if !triggers.isEmpty, let settings = wakeupPreferences?() {
            selected = triggers.compactMap { $0.selecting(settings) }
        } else { selected = triggers }
        let bound = selected.map { wakeup?.bind($0) ?? $0 }
        let chat = commit == nil ? destination() : commit?.chat
        let generation = commit?.deliveryGeneration ?? wakeup?.grants.deliveryGeneration
        let route = Route(chat: chat, generation: generation, source: source, revision: deliveryRevision[source, default: 0])
        var jobs: [(UUID, QuotaAlertPayload)] = []
        if commit?.alerts != false, isAlertsEnabled(), !payloads.isEmpty {
            var history = QuotaAlertReceipt.history(in: currentMarkers)
            for payload in payloads {
                let id = UUID()
                var planned = Dictionary(uniqueKeysWithValues: channels.map {
                    let addressed = $0.notifier is any AddressedQuotaAlertNotifier
                    let initial: QuotaAlertReceipt.State = addressed ? (chat == nil ? .unavailable : .unsent) : .unconfirmed
                    return ($0.id, QuotaAlertReceipt.Channel(state: initial, attempts: 0))
                })
                for missing in unavailableChannels { planned[missing] = .init(state: .unavailable, attempts: 0) }
                history.insert(.init(id: id, timestamp: timestamp, title: payload.title, channels: planned,
                                     events: payload.events.isEmpty ? nil : payload.events), at: 0)
                jobs.append((id, payload))
            }
            QuotaAlertReceipt.write(history, into: &currentMarkers)
        }
        // A successful recheck can finish while this receipt is being saved.
        // Expose the bound reset now, but keep scheduling behind first delivery.
        let grants = wakeup?.grants
        if let id = jobs.first?.0, let event = bound.first(where: { $0.target == .openAICodex }),
           event.cycles.count == 1, let peer = event.cycles.keys.first,
           event.boundary(for: peer) != nil, valid(route) {
            grants?.announce(event, destination: route.chat, id: id)
        }
        // Report the full confirmed event independently of selected spending
        // windows. Only one bounded fact per target/window survives delivery.
        var attempts: [FirstAttempts] = []
        // The original chat may have changed while this read waited in the
        // feed. Its reset still belongs to the local history of this scope.
        if jobs.indices.contains(resetIndex), let wakeup, sourceActive(route) {
            for var fact in triggers where fact.resetWindows.count == 1 {
                // A value-only Codex reset rules out activation, even though
                // it cannot establish a shared boundary or authorize a call.
                guard let window = fact.resetWindows.first,
                      fact.target == .openAICodex || fact.boundary(for: window) != nil else { continue }
                if let commit {
                    guard commit.windows[fact.target]?.isEmpty == false else { continue }
                    fact.grant = commit.grants[fact.target]
                    fact.arrived = commit.arrived
                }
                let gate = FirstAttempts(channels.map(\.id))
                attempts.append(gate)
                wakeup.grants.remember(.init(event: wakeup.bind(fact), destination: chat, attempts: gate), for: window)
            }
        }
        if let commit { grants?.evaluated(commit.assessments) }
        // Markers and the unsent receipt share one write. After an interruption
        // an unconfirmed receipt stays visible but is never blindly replayed.
        if currentMarkers != markers { await persist(currentMarkers) }
        guard let id = jobs.first?.0 else { return }
        if commit != nil {
            let previous = deliveries[source]
            deliveries[source] = Task { [weak self, jobs, attempts] in
                defer {
                    grants?.finishAnnouncement(id)
                    for gate in attempts { gate.finish() }
                }
                await previous?.value
                await self?.deliver(jobs, bound: bound, route: route, resetIndex: resetIndex, attempts: attempts)
            }
        } else {
            defer {
                grants?.finishAnnouncement(id)
                for gate in attempts { gate.finish() }
            }
            await deliver(jobs, bound: bound, route: route, resetIndex: resetIndex, attempts: attempts)
        }
    }

    private struct Route: Sendable {
        let chat: String?
        let generation: UInt64?
        let source: String
        let revision: UInt64
    }

    private func sourceActive(_ route: Route) -> Bool {
        canDeliver() && deliveryRevision[route.source, default: 0] == route.revision
    }

    private func valid(_ route: Route) -> Bool {
        sourceActive(route) && destination() == route.chat && wakeup?.grants.deliveryGeneration == route.generation
    }

    private func deliver(_ jobs: [(UUID, QuotaAlertPayload)], bound: [WakeupTrigger], route: Route,
                         resetIndex: Int, attempts: [FirstAttempts]) async {
        for (index, (id, payload)) in jobs.enumerated() {
            guard sourceActive(route) else { return }
            await dispatch(id, payload: payload, route: route, attempts: index == resetIndex ? attempts : [])
        }
        guard valid(route), let wakeup else { return }
        let active = bound.filter { wakeup.grants.snapshot($0.target).delivery == $0.grant?.delivery }
        if !active.isEmpty { await wakeup.receive(active, destination: route.chat) }
    }

    private func canDeliver() -> Bool { !isStopped && isAlertsEnabled() }

    private func persist(_ value: [String: String]) async {
        markers = value
        let previous = markerSaveTask
        let task = Task { [markerStore] in
            await previous?.value
            await markerStore.saveMarkers(value)
        }
        markerSaveTask = task
        await task.value
    }

    private func mark(_ id: UUID, channel: String, state: QuotaAlertReceipt.State, attempts: Int? = nil) async {
        guard var value = markers else { return }
        var history = QuotaAlertReceipt.history(in: value)
        guard let i = history.firstIndex(where: { $0.id == id }) else { return }
        let count = attempts ?? ((history[i].channels[channel]?.attempts ?? 0) + 1)
        history[i].channels[channel] = .init(state: state, attempts: count)
        QuotaAlertReceipt.write(history, into: &value)
        await persist(value)
    }

    private func authorize(_ route: Route, id: UUID, channel: String) async -> Bool {
        guard valid(route) else { return false }
        await mark(id, channel: channel, state: .unconfirmed)
        return valid(route)
    }

    private func dispatch(_ id: UUID, payload: QuotaAlertPayload, route: Route, attempts: [FirstAttempts]) async {
        await withTaskGroup(of: (String, QuotaAlertAttempt).self) { group in
            for channel in channels {
                let started: @Sendable () -> Void = {
                    for gate in attempts { gate.started(channel.id) }
                }
                let addressed = channel.notifier as? any AddressedQuotaAlertNotifier
                if (addressed != nil && route.chat == nil) || ((addressed != nil || channel.id == "lark") && !valid(route)) {
                    started()
                    continue
                }
                group.addTask {
                    // A terminal rejection, denial or unavailable route with
                    // no handoff also settles the channel.
                    defer { started() }
                    let attempt = await QuotaAlertAttempt.$didStart.withValue(started) {
                        if let notifier = addressed {
                            return await notifier.deliver(payload, destination: route.chat, beforeLaunch: {
                                await self.authorize(route, id: id, channel: channel.id)
                            }, rejected: {
                                started()
                                await self.mark(id, channel: channel.id, state: .failed, attempts: 1)
                            }, retryAllowed: { await self.valid(route) })
                        }
                        return await channel.notifier.deliver(payload, retryAllowed: { await self.canDeliver() })
                    }
                    return (channel.id, attempt)
                }
            }
            for await (channel, attempt) in group {
                let state: QuotaAlertReceipt.State
                switch attempt.result {
                case .failure where attempt.count == 0 && channel == "lark": state = .unsent
                case .success: state = .accepted
                case let .failure(f):
                    switch f.diagnosticCode {
                    case "quotaAlert.lark.ok_false", "quotaAlert.systemNotification.add_failed": state = .failed
                    case "quotaAlert.lark.chat_id_missing": state = .unavailable
                    case "quotaAlert.systemNotification.authorization_denied": state = .denied
                    default: state = .unconfirmed
                    }
                }
                logger.info("quota_alert_delivery event=\(id.uuidString, privacy: .public) channel=\(channel, privacy: .public) outcome=\(state.rawValue, privacy: .public) attempts=\(attempt.count)")
                await mark(id, channel: channel, state: state, attempts: attempt.count)
            }
        }
    }
}
