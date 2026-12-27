import Combine
import Foundation
import UsageButlerDomain

/// Owns the enabled source's refresh lifecycle independently of the panel.
@MainActor
public final class AntigravityQuotaRefresh: ObservableObject {
    public nonisolated static let enabledKey = "usageButler.antigravity.importEnabled"
    public static let snapshotKey = "usageButler.antigravity.importedQuota.v1"

    // Only a successful read in the current session can certify the cached values.
    private enum Reading {
        case cached(AntigravityQuotaSnapshot?)
        case live(AntigravityQuotaSnapshot)
        case failed(AntigravityQuotaSnapshot?, String)
    }

    @Published private var reading: Reading {
        didSet { observeWakeupData() }
    }
    private var wakeupGrants: WakeupGrants?

    public func monitorWakeup(_ coordinator: WakeupCoordinator) {
        wakeupGrants = coordinator.grants
        observeWakeupData()
    }

    private func observeWakeupData() {
        guard let wakeupGrants else { return }
        for target in [ResetAutoWakeupTarget.antigravityGemini, .antigravityClaudeGPT] {
            let sample = currentLiveSnapshot.map { WakeupReading($0, for: target) }
            wakeupGrants.observe(sample, for: target, recheck: committingRecheck == target)
        }
    }

    private var committingRecheck: ResetAutoWakeupTarget?
    @Published public private(set) var isEnabled: Bool
    @Published public private(set) var frequency: ProviderRefreshFrequency

    public var isRefreshing: Bool { active != nil }

    public var snapshot: AntigravityQuotaSnapshot? {
        switch reading {
        case let .cached(value), let .failed(value, _): value
        case let .live(value): value
        }
    }

    public var currentLiveSnapshot: AntigravityQuotaSnapshot? {
        guard canQuery, case let .live(value) = reading else { return nil }
        return value
    }

    public var feedback: String? {
        if case let .failed(_, message) = reading { return message }
        return nil
    }

    public func dataState(at now: Date) -> Stage3ProviderDataState {
        guard let date = snapshot?.importedAt else { return .unknown }
        guard case .live = reading, date <= now,
              now.timeIntervalSince(date) < ProviderFreshnessSLA.staleAfter(frequency: frequency)
        else { return .stale(asOf: date) }
        return .fresh(asOf: date)
    }

    public enum AlertUpdate: Sendable {
        case snapshot(AntigravityQuotaSnapshot)
        case invalidate
    }

    private var alertContinuation: AsyncStream<AlertUpdate>.Continuation?
    private var alertFeed: QuotaAlertService.Feed?

    public func monitorAlerts(_ feed: QuotaAlertService.Feed) {
        alertFeed = feed
        if !isEnabled { alertFeed?.submit(.antigravity(.invalidate)) }
    }

    func drainAlerts() async { _ = await alertFeed?.pending?.value }

    private struct ActiveQuery {
        let id: UUID
        let automatic: Bool
        let task: Task<AntigravityQuotaSnapshot?, Never>
    }

    private let defaults: UserDefaults
    private let clock: any ClockPort
    private let query: @Sendable () async throws -> AntigravityQuotaSnapshot
    private var started = false
    private var stopped = false
    private var scheduleID: UUID?
    private var timer: Task<Void, Never>?
    @Published private var active: ActiveQuery?
    private var intentRevision: UInt64 = 0
    private var lastAttempt: ClockReading?
    private var initialCacheReading: ClockReading?

    public init(
        defaults: UserDefaults,
        clock: any ClockPort,
        frequency: ProviderRefreshFrequency,
        query: @escaping @Sendable () async throws -> AntigravityQuotaSnapshot
    ) {
        self.defaults = defaults
        self.clock = clock
        self.frequency = frequency
        self.query = query
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        reading = .cached(defaults.data(forKey: Self.snapshotKey).flatMap {
            try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: $0)
        })
    }

    /// One runtime consumer observes accepted queries and explicit invalidations in order.
    /// Loading the display cache never emits a successful query.
    public func alertUpdates() -> AsyncStream<AlertUpdate> {
        alertContinuation?.finish()
        let (stream, continuation) = AsyncStream<AlertUpdate>.makeStream()
        alertContinuation = continuation
        if !isEnabled { continuation.yield(.invalidate) }
        return stream
    }

    public func start() {
        guard !started, !stopped else { return }
        started = true
        scheduleAutomatic()
    }

    public func setEnabled(_ enabled: Bool) {
        guard !stopped, enabled != isEnabled else { return }
        defaults.set(enabled, forKey: Self.enabledKey)
        isEnabled = enabled
        if enabled {
            scheduleAutomatic(allowWallCatchUp: true)
        } else {
            invalidatePending()
            alertContinuation?.yield(.invalidate)
            alertFeed?.submit(.antigravity(.invalidate))
            reading = .cached(snapshot)
        }
    }

    public func setFrequency(_ frequency: ProviderRefreshFrequency) {
        guard !stopped, frequency != self.frequency else { return }
        self.frequency = frequency
        cancelTimer()
        if frequency == .manualOnly, let active, active.automatic {
            active.task.cancel()
        }
        scheduleAutomatic()
    }

    /// The timer and callers share the same request, so clicking Refresh at
    /// a scheduled deadline does not start a second CLI invocation.
    public func refreshNow() async {
        guard canQuery, !Task.isCancelled else { return }
        let revision = intentRevision
        if let draining = active?.task, draining.isCancelled {
            _ = await draining.value
            guard canQuery, revision == intentRevision, !Task.isCancelled else { return }
        }
        let task = active?.task ?? beginQuery(automatic: false)
        _ = await task.value
    }

    /// An existing query predates this recheck. Drain it without using its
    /// result. Only a task begun after entry can supply the new anchor.
    public func recheckAfterWakeup(
        for target: ResetAutoWakeupTarget? = nil,
        permitted: @escaping @Sendable (AntigravityQuotaSnapshot?) -> Bool = { _ in true }
    ) async -> AntigravityQuotaSnapshot? {
        guard canQuery, !Task.isCancelled else { return nil }
        let revision = intentRevision
        if let earlier = active { _ = await earlier.task.value }
        guard canQuery, revision == intentRevision, !Task.isCancelled else { return nil }
        guard permitted(currentLiveSnapshot) else { return nil }
        let previous = snapshot?.importedAt ?? .distantPast
        let fresh = active?.task ?? beginQuery(automatic: false, target: target, permitted: permitted)
        guard let result = await fresh.value, result.importedAt > previous,
              canQuery, revision == intentRevision, !Task.isCancelled, permitted(currentLiveSnapshot) else { return nil }
        return result
    }

    public func refreshIfDue() {
        guard canSchedule else { return }
        // Uptime can stop during sleep. On a wake or panel signal, allow the
        // wall-clock age to bring a deadline forward, never to postpone it.
        scheduleAutomatic(allowWallCatchUp: true)
    }

    @discardableResult
    public func clear() async -> QuotaCacheClearStatus {
        guard !stopped else { return .notAccepted }
        invalidatePending()
        defaults.removeObject(forKey: Self.snapshotKey)
        defer { scheduleAutomatic() }
        guard defaults.object(forKey: Self.snapshotKey) == nil else { return .unknown }
        reading = .cached(nil)
        lastAttempt = nil
        initialCacheReading = nil
        alertContinuation?.yield(.invalidate)
        // The retirement is ordered after all old commits and before any new
        // reads. Delay acknowledgement only for marker persistence, not sends.
        guard let retirement = alertFeed?.submit(.antigravity(.invalidate)) else { return .unknown }
        return await retirement.value ? .cleared : .unknown
    }

    public func shutdown() async {
        if stopped {
            _ = await active?.task.value
            return
        }
        stopped = true
        alertContinuation?.finish()
        alertContinuation = nil
        let pendingTimer = timer
        invalidatePending()
        _ = await active?.task.value
        await pendingTimer?.value
    }

    private var canQuery: Bool { started && !stopped && isEnabled }

    private var canSchedule: Bool {
        canQuery && frequency != .manualOnly && active == nil
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        scheduleID = nil
    }

    private func invalidatePending() {
        intentRevision &+= 1
        cancelTimer()
        active?.task.cancel()
    }

    private func scheduleAutomatic(allowWallCatchUp: Bool = false) {
        guard canSchedule, case let .automatic(interval) = frequency.cadence else { return }
        cancelTimer()
        let id = UUID()
        scheduleID = id
        timer = Task { [weak self, clock] in
            let reading = await clock.reading()
            guard !Task.isCancelled,
                  let deadline = self?.deadline(
                      schedule: id, interval: interval, reading: reading,
                      allowWallCatchUp: allowWallCatchUp
                  ) else { return }
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.timerFired(id)
        }
    }

    private func deadline(
        schedule: UUID, interval: RefreshDuration, reading: ClockReading, allowWallCatchUp: Bool
    ) -> MonotonicInstant? {
        guard schedule == scheduleID, canSchedule else { return nil }
        let anchor: ClockReading
        let wallTime: Date
        if let lastAttempt {
            anchor = lastAttempt
            wallTime = lastAttempt.wallTime
        } else if let snapshot {
            // A persisted snapshot has no usable monotonic timestamp across
            // launches. Bind its previously elapsed wall age only once.
            let first = initialCacheReading ?? reading
            initialCacheReading = first
            anchor = first
            wallTime = snapshot.importedAt
        } else {
            return reading.monotonicTime
        }

        let anchored = RefreshDecisionEngine.adding(
            remaining(interval, since: wallTime, at: anchor.wallTime),
            to: anchor.monotonicTime
        )
        guard allowWallCatchUp else { return anchored }
        let fromWall = RefreshDecisionEngine.adding(
            remaining(interval, since: wallTime, at: reading.wallTime),
            to: reading.monotonicTime
        )
        return min(anchored, fromWall)
    }

    private func remaining(_ interval: RefreshDuration, since date: Date, at now: Date) -> RefreshDuration {
        let maximum = Double(interval.nanoseconds) / 1_000_000_000
        let age = now.timeIntervalSince(date)
        let clampedAge = age.isFinite ? min(max(age, 0), maximum) : maximum
        return .init(nanoseconds: UInt64((maximum - clampedAge) * 1_000_000_000))
    }

    private func timerFired(_ id: UUID) {
        guard scheduleID == id, canSchedule else { return }
        timer = nil
        scheduleID = nil
        _ = beginQuery(automatic: true)
    }

    private func beginQuery(
        automatic: Bool, target: ResetAutoWakeupTarget? = nil, permitted: (@Sendable (AntigravityQuotaSnapshot?) -> Bool)? = nil
    ) -> Task<AntigravityQuotaSnapshot?, Never> {
        cancelTimer()
        let id = UUID()
        let task = Task<AntigravityQuotaSnapshot?, Never> { [weak self, query, clock] in
            let result: Result<AntigravityQuotaSnapshot, Error>
            do {
                try Task.checkCancellation()
                if let permitted, !permitted(self?.currentLiveSnapshot) { throw CancellationError() }
                result = .success(try await query())
            } catch {
                result = .failure(error)
            }
            let completedAt = await clock.reading()
            guard let self else { return nil }
            if let permitted, !permitted(currentLiveSnapshot) {
                return finishQuery(id, result: .failure(CancellationError()), at: completedAt)
            }
            committingRecheck = target
            defer { committingRecheck = nil }
            return finishQuery(id, result: result, at: completedAt)
        }
        active = ActiveQuery(id: id, automatic: automatic, task: task)
        return task
    }

    private func finishQuery(
        _ id: UUID, result: Result<AntigravityQuotaSnapshot, Error>, at completedAt: ClockReading
    ) -> AntigravityQuotaSnapshot? {
        guard let active, active.id == id else { return nil }
        self.active = nil
        defer { scheduleAutomatic() }
        if canQuery, !active.task.isCancelled {
            // Failed attempts also reset the timer, avoiding a retry on
            // every wake or panel presentation while the source is down.
            lastAttempt = completedAt
            switch result {
            case let .success(value):
                if let data = try? JSONEncoder().encode(value) {
                    defaults.set(data, forKey: Self.snapshotKey)
                    reading = .live(value)
                    alertFeed?.submit(.antigravity(.snapshot(value)))
                    alertContinuation?.yield(.snapshot(value))
                    return value
                }
            case let .failure(error) where !(error is CancellationError):
                reading = .failed(snapshot, error.localizedDescription)
            case .failure:
                break
            }
        }
        return nil
    }
}
