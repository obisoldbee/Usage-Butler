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
    private var isStopped = false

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

    /// Feeds one provider projection into the alert pipeline. Snapshots are
    /// deduplicated by `lastGood.fetchedAt`, so gate-only or failure-only
    /// re-projections never re-evaluate the same data.
    public func receive(_ projection: ProviderProjection) async {
        guard !isStopped else { return }
        let providerID = projection.state.id
        let snapshot = projection.state.lastGood
        if projection.isEnabled {
            guard let snapshot, lastEvaluatedFetchedAt[providerID].map({ $0 < snapshot.fetchedAt }) ?? true else { return }
        }

        if markers == nil {
            let loadTask = markerLoadTask ?? Task { [markerStore] in
                await markerStore.loadMarkers()
            }
            markerLoadTask = loadTask
            let loadedMarkers = await loadTask.value
            guard !isStopped else { return }
            // Another waiter may already have published and advanced the map
            // while this receive was suspended. Never replace that state.
            if markers == nil {
                markers = loadedMarkers
                markerLoadTask = nil
            }
        }
        guard !isStopped, var currentMarkers = markers else { return }

        guard projection.isEnabled else {
            lastEvaluatedFetchedAt[providerID] = nil
            QuotaWindowObservation.clear(providerID, in: &currentMarkers)
            if currentMarkers != markers { await persist(currentMarkers) }
            return
        }
        guard let snapshot, snapshot.providerID == providerID,
              lastEvaluatedFetchedAt[providerID].map({ $0 < snapshot.fetchedAt }) ?? true else { return }
        let statuses = QuotaWindowObservation.actionable(snapshot)
        guard !statuses.isEmpty else { return }
        let timeKey = "quota-last-read|" + providerID.rawValue
        guard currentMarkers[timeKey].flatMap(Double.init).map({ $0 < snapshot.fetchedAt.timeIntervalSince1970 }) ?? true else { return }
        lastEvaluatedFetchedAt[providerID] = snapshot.fetchedAt
        QuotaWindowObservation.bindScope(snapshot, into: &currentMarkers)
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
        var jobs: [(UUID, QuotaAlertPayload)] = []
        if isAlertsEnabled() {
            var history = QuotaAlertReceipt.history(in: currentMarkers)
            for (kind, values) in groups where !values.isEmpty {
                let payload = QuotaAlertMessage.make(kind, values, data: snapshot)
                let id = UUID()
                var planned = Dictionary(uniqueKeysWithValues: channels.map {
                    ($0.id, QuotaAlertReceipt.Channel(state: .unconfirmed, attempts: 0))
                })
                for missing in unavailableChannels { planned[missing] = .init(state: .unavailable, attempts: 0) }
                history.insert(.init(id: id, timestamp: snapshot.fetchedAt, title: payload.title, channels: planned), at: 0)
                jobs.append((id, payload))
            }
            if !jobs.isEmpty { QuotaAlertReceipt.write(history, into: &currentMarkers) }
        }
        // Markers and the unsent receipt share one write. After an interruption
        // an unconfirmed receipt stays visible but is never blindly replayed.
        if currentMarkers != markers { await persist(currentMarkers) }
        for (id, payload) in jobs {
            guard canDeliver() else { return }
            await dispatch(id, payload: payload)
        }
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

    private func dispatch(_ id: UUID, payload: QuotaAlertPayload) async {
        await withTaskGroup(of: (String, QuotaAlertAttempt).self) { group in
            for channel in channels {
                group.addTask {
                    (channel.id, await channel.notifier.deliver(payload, retryAllowed: { await self.canDeliver() }))
                }
            }
            for await (channel, attempt) in group {
                let state: QuotaAlertReceipt.State
                switch attempt.result {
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
                guard var value = markers else { continue }
                var history = QuotaAlertReceipt.history(in: value)
                guard let i = history.firstIndex(where: { $0.id == id }) else { continue }
                history[i].channels[channel] = .init(state: state, attempts: attempt.count)
                QuotaAlertReceipt.write(history, into: &value)
                await persist(value)
            }
        }
    }
}
