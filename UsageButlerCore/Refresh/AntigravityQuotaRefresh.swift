import Combine
import Foundation
import UsageButlerDomain

/// Owns the enabled source's refresh lifecycle independently of the panel.
@MainActor
public final class AntigravityQuotaRefresh: ObservableObject {
    public static let enabledKey = "usageButler.antigravity.importEnabled"
    public static let snapshotKey = "usageButler.antigravity.importedQuota.v1"

    @Published public private(set) var snapshot: AntigravityQuotaSnapshot?
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var isEnabled: Bool
    @Published public private(set) var feedback: String?

    private struct ActiveQuery {
        let id: UUID
        let automatic: Bool
        let task: Task<Void, Never>
    }

    private let defaults: UserDefaults
    private let clock: any ClockPort
    private let query: @Sendable () async throws -> AntigravityQuotaSnapshot
    private var frequency: ProviderRefreshFrequency
    private var started = false
    private var stopped = false
    private var scheduleID: UUID?
    private var timer: Task<Void, Never>?
    private var active: ActiveQuery?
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
        snapshot = defaults.data(forKey: Self.snapshotKey).flatMap {
            try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: $0)
        }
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
            feedback = nil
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
            await draining.value
            guard canQuery, revision == intentRevision, !Task.isCancelled else { return }
        }
        let task = active?.task ?? beginQuery(automatic: false)
        await task.value
    }

    public func refreshIfDue() {
        guard canSchedule else { return }
        // Uptime can stop during sleep. On a wake or panel signal, allow the
        // wall-clock age to bring a deadline forward, never to postpone it.
        scheduleAutomatic(allowWallCatchUp: true)
    }

    public func clear() {
        guard !stopped else { return }
        invalidatePending()
        snapshot = nil
        feedback = nil
        defaults.removeObject(forKey: Self.snapshotKey)
        lastAttempt = nil
        initialCacheReading = nil
        scheduleAutomatic()
    }

    public func shutdown() async {
        if stopped {
            await active?.task.value
            return
        }
        stopped = true
        let pendingTimer = timer
        invalidatePending()
        await active?.task.value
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

    private func beginQuery(automatic: Bool) -> Task<Void, Never> {
        cancelTimer()
        let id = UUID()
        let task = Task { [weak self, query, clock] in
            let result: Result<AntigravityQuotaSnapshot, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await query())
            } catch {
                result = .failure(error)
            }
            let completedAt = await clock.reading()
            self?.finishQuery(id, result: result, at: completedAt)
        }
        active = ActiveQuery(id: id, automatic: automatic, task: task)
        isRefreshing = true
        feedback = nil
        return task
    }

    private func finishQuery(
        _ id: UUID, result: Result<AntigravityQuotaSnapshot, Error>, at completedAt: ClockReading
    ) {
        guard let active, active.id == id else { return }
        self.active = nil
        isRefreshing = false
        if canQuery, !active.task.isCancelled {
            // Failed attempts also reset the timer, avoiding a retry on
            // every wake or panel presentation while the source is down.
            lastAttempt = completedAt
            switch result {
            case let .success(value):
                if let data = try? JSONEncoder().encode(value) {
                    defaults.set(data, forKey: Self.snapshotKey)
                    snapshot = value
                }
            case let .failure(error) where !(error is CancellationError):
                feedback = error.localizedDescription
            case .failure:
                break
            }
        }
        scheduleAutomatic()
    }
}
