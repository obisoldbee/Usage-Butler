import Foundation
import XCTest
@testable import UsageButlerCore
import UsageButlerDomain

@MainActor
final class AntigravityQuotaRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_786_300_000)

    func testEnabledSourceStartsWithoutClickAndRepeatsAtDefaultCadence() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = makeSnapshot(at: now, remaining: 0.6)
        let second = makeSnapshot(at: now.addingTimeInterval(300), remaining: 0.5)
        let probe = AntigravityQueryProbe(outcomes: [.success(first), .success(second)])
        let source = makeSource(defaults, clock: clock, frequency: .defaultFrequency, probe: probe)

        source.start()
        await probe.waitForCall(1)
        await clock.waitUntilSleepIsRegistered(until: instant(300))
        XCTAssertEqual(source.snapshot, first)
        await clock.advance(to: instant(299).nanoseconds)
        let beforeDeadline = await probe.count()
        XCTAssertEqual(beforeDeadline, 1)

        await clock.advance(to: instant(300).nanoseconds)
        await probe.waitForCall(2)
        await clock.waitUntilSleepIsRegistered(until: instant(600))
        XCTAssertEqual(source.snapshot, second)
        let persisted = try XCTUnwrap(defaults.data(forKey: AntigravityQuotaRefresh.snapshotKey))
        XCTAssertEqual(try JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: persisted), second)
        await source.shutdown()
    }

    func testFreshLegacySnapshotKeepsItsAgeWhenCadenceChanges() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = makeSnapshot(at: now.addingTimeInterval(-20))
        let refreshed = makeSnapshot(at: now.addingTimeInterval(40), remaining: 0.5)
        try seed(previous, in: defaults)
        let probe = AntigravityQueryProbe(outcomes: [.success(refreshed)])
        let source = makeSource(defaults, clock: clock, frequency: .fiveMinutes, probe: probe)

        source.start()
        await clock.waitUntilSleepIsRegistered(until: instant(280))
        XCTAssertEqual(source.snapshot, previous)
        await clock.advance(to: instant(10).nanoseconds)
        source.setFrequency(.oneMinute)
        await clock.waitUntilSleepIsRegistered(until: instant(40))
        await clock.advance(to: instant(40).nanoseconds)
        await probe.waitForCall(1)
        await clock.waitUntilSleepIsRegistered(until: instant(100))
        XCTAssertEqual(source.snapshot, refreshed)
        await source.shutdown()
    }

    func testWakeCanCatchUpWhenOnlyWallTimeAdvanced() async throws {
        let base = TestClock(wallTime: now)
        let clock = WallJumpClock(base: base)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try seed(makeSnapshot(at: now), in: defaults)
        let afterWake = makeSnapshot(at: now.addingTimeInterval(730), remaining: 0.2)
        let probe = AntigravityQueryProbe(outcomes: [.success(afterWake)])
        let source = makeSource(defaults, clock: clock, frequency: .fiveMinutes, probe: probe)

        source.start()
        await base.waitUntilSleepIsRegistered(until: instant(300))
        await base.advance(to: instant(30).nanoseconds)
        await clock.setJump(700)
        source.refreshIfDue()
        await probe.waitForCall(1)
        await base.waitUntilSleepIsRegistered(until: instant(330))
        XCTAssertEqual(source.snapshot, afterWake)
        await source.shutdown()
    }

    func testManualOnlyCancelsScheduleAndExplicitRefreshStillWorks() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try seed(makeSnapshot(at: now), in: defaults)
        let refreshed = makeSnapshot(at: now.addingTimeInterval(900), remaining: 0.4)
        let probe = AntigravityQueryProbe(outcomes: [.success(refreshed)])
        let source = makeSource(defaults, clock: clock, frequency: .oneMinute, probe: probe)

        source.start()
        await clock.waitUntilSleepIsRegistered(until: instant(60))
        source.setFrequency(.manualOnly)
        await clock.advance(to: instant(900).nanoseconds)
        source.refreshIfDue()
        let beforeClick = await probe.count()
        XCTAssertEqual(beforeClick, 0)

        await source.refreshNow()
        let afterClick = await probe.count()
        XCTAssertEqual(afterClick, 1)
        XCTAssertEqual(source.snapshot, refreshed)
        await source.shutdown()
    }

    func testDisablingDuringRefreshDiscardsEvenACompletedLateResponse() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = makeSnapshot(at: now)
        try seed(saved, in: defaults)
        let late = makeSnapshot(at: now.addingTimeInterval(1), remaining: 0.4)
        let probe = AntigravityQueryProbe(outcomes: [.success(late)], blockedCalls: [1])
        let source = makeSource(defaults, clock: clock, frequency: .manualOnly, probe: probe)

        source.start()
        let manualRefresh = Task { await source.refreshNow() }
        await probe.waitForCall(1)
        XCTAssertTrue(source.isRefreshing)
        source.setEnabled(false)
        await probe.release(1)
        await manualRefresh.value
        XCTAssertFalse(source.isEnabled)
        XCTAssertFalse(source.isRefreshing)
        XCTAssertEqual(source.snapshot, saved)
        XCTAssertFalse(defaults.bool(forKey: AntigravityQuotaRefresh.enabledKey))
        let bytes = try XCTUnwrap(defaults.data(forKey: AntigravityQuotaRefresh.snapshotKey))
        XCTAssertEqual(try JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: bytes), saved)
        await source.shutdown()
    }

    func testFailureRetainsSavedQuotaAndWaitsOneCadence() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = makeSnapshot(at: now.addingTimeInterval(-90))
        try seed(saved, in: defaults)
        let success = makeSnapshot(at: now.addingTimeInterval(60), remaining: 0.4)
        let probe = AntigravityQueryProbe(outcomes: [.failure(.offline), .success(success)])
        let source = makeSource(defaults, clock: clock, frequency: .oneMinute, probe: probe)

        source.start()
        await probe.waitForCall(1)
        await clock.waitUntilSleepIsRegistered(until: instant(60))
        XCTAssertEqual(source.snapshot, saved)
        XCTAssertNotNil(source.feedback)
        source.refreshIfDue()
        await clock.advance(to: instant(59).nanoseconds)
        let beforeDeadline = await probe.count()
        XCTAssertEqual(beforeDeadline, 1)
        await clock.advance(to: instant(60).nanoseconds)
        await probe.waitForCall(2)
        await clock.waitUntilSleepIsRegistered(until: instant(120))
        XCTAssertEqual(source.snapshot, success)
        XCTAssertNil(source.feedback)
        await source.shutdown()
    }

    func testClearingPreservesManualOnlyAndDoesNotRestoreInFlightData() async throws {
        let clock = TestClock(wallTime: now)
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let value = makeSnapshot(at: now)
        try seed(value, in: defaults)
        let probe = AntigravityQueryProbe(outcomes: [.success(value)], blockedCalls: [1])
        let source = makeSource(defaults, clock: clock, frequency: .manualOnly, probe: probe)

        source.start()
        let manualRefresh = Task { await source.refreshNow() }
        await probe.waitForCall(1)
        source.clear()
        await probe.release(1)
        await manualRefresh.value
        XCTAssertNil(source.snapshot)
        XCTAssertNil(defaults.object(forKey: AntigravityQuotaRefresh.snapshotKey))
        await source.shutdown()
    }

    private func makeSource(
        _ defaults: UserDefaults, clock: any ClockPort,
        frequency: ProviderRefreshFrequency, probe: AntigravityQueryProbe
    ) -> AntigravityQuotaRefresh {
        AntigravityQuotaRefresh(defaults: defaults, clock: clock, frequency: frequency) {
            try await probe.read()
        }
    }

    private func isolatedDefaults() -> (String, UserDefaults) {
        let suite = "AntigravityQuotaRefreshTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: AntigravityQuotaRefresh.enabledKey)
        return (suite, defaults)
    }

    private func seed(_ snapshot: AntigravityQuotaSnapshot, in defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(snapshot), forKey: AntigravityQuotaRefresh.snapshotKey)
    }

    private func makeSnapshot(at date: Date, remaining: Decimal = 0.9) -> AntigravityQuotaSnapshot {
        .init(importedAt: date, groups: [
            .init(name: "Gemini", buckets: [
                .init(id: "gemini-5h", window: .fiveHour,
                      remainingFraction: remaining, resetAt: nil)
            ])
        ])
    }

    private func instant(_ seconds: UInt64) -> MonotonicInstant {
        MonotonicInstant(nanoseconds: RefreshDuration.seconds(seconds).nanoseconds)
    }
}

private actor AntigravityQueryProbe {
    enum Issue: Error { case offline }

    private let outcomes: [Result<AntigravityQuotaSnapshot, Issue>]
    private let blockedCalls: Set<Int>
    private var calls = 0
    private var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]

    init(outcomes: [Result<AntigravityQuotaSnapshot, Issue>], blockedCalls: Set<Int> = []) {
        self.outcomes = outcomes
        self.blockedCalls = blockedCalls
    }

    func read() async throws -> AntigravityQuotaSnapshot {
        calls += 1
        let number = calls
        for waiter in waiters.removeValue(forKey: number) ?? [] {
            waiter.resume()
        }
        if blockedCalls.contains(number) {
            // Deliberately ignores cancellation to model a response that has
            // already left the subprocess before cancellation reached it.
            await withCheckedContinuation { pending[number] = $0 }
        }
        return try outcomes[min(number, outcomes.count) - 1].get()
    }

    func count() -> Int { calls }

    func waitForCall(_ number: Int) async {
        if calls >= number { return }
        await withCheckedContinuation { waiters[number, default: []].append($0) }
    }

    func release(_ number: Int) {
        pending.removeValue(forKey: number)?.resume()
    }
}

private actor WallJumpClock: ClockPort {
    let base: TestClock
    private var offset: TimeInterval = 0

    init(base: TestClock) { self.base = base }
    func setJump(_ seconds: TimeInterval) { offset = seconds }

    func reading() async -> ClockReading {
        let reading = await base.reading()
        return .init(wallTime: reading.wallTime.addingTimeInterval(offset),
                     monotonicTime: reading.monotonicTime)
    }

    func sleep(until deadline: MonotonicInstant) async throws {
        try await base.sleep(until: deadline)
    }
}
