import Foundation
import XCTest
@testable import UsageButlerCore
import UsageButlerDomain

@MainActor
final class AntigravityQuotaRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_786_300_000)

    private actor ReplyStub: QuotaResetWakeupRunner {
        var calls = 0
        func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure> {
            guard await request.authorize() else { return .failure(.cancelled) }
            calls += 1
            return .success("ok")
        }
    }

    func testWakeupNotificationUsesOnlyQueryStartedAfterReplyAndRejectsOlderDataOnFailure() async throws {
        for mode in ["success", "failure", "missing", "revoke", "window"] {
            let succeeds = mode != "failure"
            let (suite, defaults) = isolatedDefaults()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            defaults.set(true, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
            let target = ResetAutoWakeupTarget.antigravityGemini
            let reset = makeSnapshot(at: now, remaining: 1, resetAt: now.addingTimeInterval(18000))
            let old = makeSnapshot(at: now.addingTimeInterval(2), resetAt: now.addingTimeInterval(18002))
            let fresh = makeSnapshot(at: now.addingTimeInterval(4), resetAt: mode == "missing" ? nil : now.addingTimeInterval(18004))
            let probe = AntigravityQueryProbe(
                outcomes: [.success(reset), .success(old), succeeds ? .success(fresh) : .failure(.offline)], blockedCalls: [2])
            let source = makeSource(defaults, clock: TestClock(), frequency: .manualOnly, probe: probe)
            source.start()
            await source.refreshNow()
            let earlier = Task { await source.refreshNow() }
            await probe.waitForCall(2)

            let runner = ReplyStub()
            let (signals, started) = AsyncStream<Void>.makeStream()
            var received: [QuotaAlertPayload] = []
            let coordinator = WakeupCoordinator(defaults: defaults, ledgerURL: directory.appendingPathComponent("ledger"),
                runners: [target: runner], load: { WakeupCatalog(antigravity: "gemini-4-carbon-low\tGemini") },
                current: { unit in
                    guard source.feedback == nil, let value = source.currentLiveSnapshot else { return nil }
                    return WakeupReading(value, for: unit)
                },
                notify: { payload, _ in received.append(payload); return .accepted },
                guardedRefresh: { unit, permitted in
                    started.yield()
                    let result = await source.recheckAfterWakeup(for: unit) { data in
                        permitted(data.map { WakeupReading($0, for: unit) })
                    }
                    return result.map { WakeupReading($0, for: unit) }
                }, now: { [now] in now }, pause: { _ in })
            source.monitorWakeup(coordinator)
            coordinator.preferences.enabled = true
            coordinator.preferences[target].windows = [.fiveHour]
            let event = WakeupTrigger(target: target, reading: WakeupReading(reset, for: target),
                                      cycles: [.fiveHour: "cycle"])
            coordinator.receive([event], destination: "fixture")
            var iterator = signals.makeAsyncIterator()
            _ = await iterator.next()
            let replyCount = await runner.calls
            let inFlight = await probe.count()
            XCTAssertEqual(replyCount, 1)
            XCTAssertEqual(inFlight, 2)
            XCTAssertTrue(received.isEmpty)
            if mode == "revoke" {
                coordinator.preferences.enabled = false
                coordinator.preferences.enabled = true
            } else if mode == "window" {
                coordinator.preferences[target].windows = []
                coordinator.preferences[target].windows = [.fiveHour]
            }
            await probe.release(2)
            await earlier.value
            await coordinator.drain()
            let total = await probe.count()
            let revoked = mode == "revoke" || mode == "window"
            XCTAssertEqual(total, revoked ? 2 : 3)
            XCTAssertEqual(received.count, succeeds && !revoked ? 1 : 0)
            if succeeds && !revoked {
                let line = try XCTUnwrap(received.first?.bodyLines.last)
                XCTAssertEqual(line, event.summary(WakeupReading(fresh, for: target)))
                XCTAssertEqual(line.contains("暂未返回"), mode == "missing")
            } else {
                XCTAssertTrue(coordinator.history.isEmpty)
            }
            print("live agy \(mode) model=\(replyCount) reads=\(total) sends=\(received.count)")
            await source.shutdown()
        }
    }

    func testInterruptedAndRestoredLiveReadingCancelsPendingLaunch() async {
        let (suite, defaults) = isolatedDefaults()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let target = ResetAutoWakeupTarget.antigravityGemini
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = makeSnapshot(at: at, remaining: 1, resetAt: at.addingTimeInterval(18000))
        let recovered = makeSnapshot(at: at.addingTimeInterval(5), remaining: 1, resetAt: at.addingTimeInterval(18000))
        let probe = AntigravityQueryProbe(outcomes: [.success(reset), .failure(.offline), .success(recovered)])
        let source = makeSource(defaults, clock: TestClock(), frequency: .manualOnly, probe: probe)
        source.start()
        await source.refreshNow()
        let runner = ReplyStub(), gate = TestClock()
        await gate.blockNextReading()
        let model = WakeupCoordinator(defaults: defaults, ledgerURL: directory.appendingPathComponent("ledger"),
            runners: [target: runner], load: {
                _ = await gate.reading()
                return WakeupCatalog(antigravity: "gemini-4-carbon-low\tGemini")
            }, current: { unit in source.currentLiveSnapshot.map { WakeupReading($0, for: unit) } },
            refresh: { _ in XCTFail("old callback"); return nil },
            notify: { _, _ in XCTFail("old notification"); return .unsent }, now: { at }, pause: { _ in })
        source.monitorWakeup(model)
        model.preferences.enabled = true
        model.preferences[target].windows = [.fiveHour]
        let event = WakeupTrigger(target: target, reading: WakeupReading(reset, for: target), cycles: [.fiveHour: "a"])
        model.receive([event], destination: "fixture")
        await gate.waitUntilReadingIsBlocked()
        await source.refreshNow()
        XCTAssertNil(source.currentLiveSnapshot)
        await source.refreshNow()
        XCTAssertNotNil(source.currentLiveSnapshot)
        await gate.resumeReading()
        await model.drain()
        let calls = await runner.calls
        XCTAssertEqual(calls, 0)
        await source.shutdown()
    }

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

    func testRetryKeepsLastFailureUntilItActuallySucceeds() async throws {
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = makeSnapshot(at: now.addingTimeInterval(-60))
        let new = makeSnapshot(at: now, remaining: 0.2)
        try seed(saved, in: defaults)
        let probe = AntigravityQueryProbe(outcomes: [.failure(.offline), .success(new)], blockedCalls: [2])
        let source = makeSource(defaults, clock: TestClock(wallTime: now), frequency: .manualOnly, probe: probe)
        source.start()
        await source.refreshNow()
        let failure = try XCTUnwrap(source.feedback)
        let retry = Task { await source.refreshNow() }
        await probe.waitForCall(2)
        XCTAssertTrue(source.isRefreshing)
        XCTAssertEqual(source.snapshot, saved)
        XCTAssertEqual(source.feedback, failure)
        XCTAssertEqual(source.dataState(at: now), .stale(asOf: saved.importedAt))
        await probe.release(2)
        await retry.value
        XCTAssertNil(source.feedback)
        XCTAssertEqual(source.snapshot, new)
        XCTAssertEqual(source.dataState(at: now), .fresh(asOf: now))
        await source.shutdown()
    }

    func testOnlyLiveDataIsFreshAndUsesTheSharedAgeLimit() async throws {
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let snapshot = makeSnapshot(at: now)
        try seed(snapshot, in: defaults)
        let probe = AntigravityQueryProbe(outcomes: [.success(snapshot), .failure(.offline)])
        let source = makeSource(defaults, clock: TestClock(wallTime: now), frequency: .manualOnly, probe: probe)
        source.start()
        XCTAssertEqual(source.dataState(at: now), .stale(asOf: now))
        await source.refreshNow()
        XCTAssertEqual(source.dataState(at: now.addingTimeInterval(3599)), .fresh(asOf: now))
        XCTAssertEqual(source.dataState(at: now.addingTimeInterval(3600)), .stale(asOf: now))
        source.setFrequency(.oneMinute)
        XCTAssertEqual(source.dataState(at: now.addingTimeInterval(599)), .fresh(asOf: now))
        XCTAssertEqual(source.dataState(at: now.addingTimeInterval(600)), .stale(asOf: now))
        source.setFrequency(.manualOnly)
        await source.refreshNow()
        XCTAssertEqual(source.dataState(at: now), .stale(asOf: now))
        source.setEnabled(false)
        source.setEnabled(true)
        XCTAssertEqual(source.dataState(at: now), .stale(asOf: now))
        await source.clear()
        XCTAssertEqual(source.dataState(at: now), .unknown)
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
        await source.clear()
        await probe.release(1)
        await manualRefresh.value
        XCTAssertNil(source.snapshot)
        XCTAssertNil(defaults.object(forKey: AntigravityQuotaRefresh.snapshotKey))
        await source.shutdown()
    }

    private actor SlowChannel: QuotaAlertNotifier {
        let gate = TestClock()
        var first = 0
        func prepare() async {}
        func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
            first += 1
            if first == 1 { _ = await gate.reading() }
            return .success(())
        }
    }

    func testBlockedChannelCannotReauthorizeACommittedSiblingOrRestoreClearedMarkers() async throws {
        for mode in ["later", "toggle", "window", "destination", "chatCycle", "valid", "clear", "clearExit", "clearNew"] {
            let (suite, defaults) = isolatedDefaults()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let chat = ProviderPreferenceKey.larkQuotaAlertChatID
            defaults.set("oc_first", forKey: chat)
            let epoch = now
            func sample(_ offset: Double) -> AntigravityQuotaSnapshot {
                let advanced = offset >= 20 && offset != 30
                return .init(importedAt: epoch.addingTimeInterval(offset), groups: [
                    .init(name: "Gemini", buckets: [
                        .init(id: "gemini-5h", window: .fiveHour, remainingFraction: offset < 0 ? 0 : 1,
                              resetAt: epoch.addingTimeInterval(offset < 0 ? 0 : 18000))]),
                    .init(name: "Claude", buckets: [
                        .init(id: "3p-5h", window: .fiveHour, remainingFraction: advanced ? 1 : 0,
                              resetAt: epoch.addingTimeInterval(offset >= 18020 ? 36020 : offset >= 20 ? 18020 : 20))])
                ])
            }
            let target = ResetAutoWakeupTarget.antigravityClaudeGPT
            let probe = AntigravityQueryProbe(outcomes: [-30.0, 0, 20, 30, 18020].map { .success(sample($0)) })
            let source = makeSource(defaults, clock: TestClock(), frequency: .manualOnly, probe: probe)
            let runner = ReplyStub(), channel = SlowChannel(), store = FakeQuotaAlertMarkerStore()
            let alerts = QuotaAlertService(channels: [.init(id: "lark", notifier: channel)],
                                           markerStore: store, isAlertsEnabled: { true })
            await channel.gate.blockNextReading()
            var checks = 0, sent: [String] = []
            let model = WakeupCoordinator(defaults: defaults, ledgerURL: directory.appendingPathComponent("ledger"),
                runners: [target: runner], load: { WakeupCatalog(antigravity: "claude-sonnet-5-5-low\tClaude") },
                current: { unit in source.currentLiveSnapshot.map { WakeupReading($0, for: unit) } },
                refresh: { unit in
                    checks += 1
                    let later = source.currentLiveSnapshot?.importedAt == epoch.addingTimeInterval(18020)
                    return WakeupReading(sample(later ? 18022 : 22), for: unit)
                },
                notify: { _, to in sent.append(to); return .accepted },
                now: { epoch.addingTimeInterval(20) }, pause: { _ in })
            source.monitorWakeup(model)
            model.preferences.enabled = true
            model.preferences[target].windows = mode == "later" ? [] : [.fiveHour]
            await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                destination: { UserDefaults(suiteName: suite)?.string(forKey: ProviderPreferenceKey.larkQuotaAlertChatID) })
            source.monitorAlerts(await alerts.makeFeed())
            source.start()
            await source.refreshNow()
            await source.refreshNow()
            await channel.gate.waitUntilReadingIsBlocked()
            await source.refreshNow()
            switch mode {
            case "later": model.preferences[target].windows = [.fiveHour]
            case "toggle": model.preferences.enabled = false; model.preferences.enabled = true
            case "window": model.preferences[target].windows = []; model.preferences[target].windows = [.fiveHour]
            case "destination": defaults.set("oc_next", forKey: chat)
            case "chatCycle": defaults.set("oc_next", forKey: chat); defaults.set("oc_first", forKey: chat)
            case "clear", "clearExit", "clearNew":
                model.invalidate()
                let cleared = await source.clear()
                XCTAssertEqual(cleared, .cleared)
                if mode == "clearNew" {
                    await source.refreshNow()
                    await source.refreshNow()
                    await source.drainAlerts()
                    break
                }
                if mode == "clearExit" {
                    await source.shutdown()
                    await alerts.shutdown()
                }
                let sink = FakeQuotaAlertNotifier(id: "lark")
                let reopened = QuotaAlertService(channels: [.init(id: "lark", notifier: sink)],
                    markerStore: store, isAlertsEnabled: { true })
                await reopened.receive(.snapshot(sample(22)))
                let replay = await sink.payloads.count
                print("clear acknowledged while channel blocked, replay=\(replay)")
                XCTAssertEqual(replay, 0)
            default: break
            }
            await channel.gate.resumeReading()
            await source.drainAlerts()
            await alerts.drainDeliveries()
            await model.drain()
            let calls = await runner.calls, first = await channel.first
            print("backlog \(mode) first=\(first) calls=\(calls) checks=\(checks) sends=\(sent.count)")
            let expected = mode == "valid" || mode == "clearNew" ? 1 : 0
            XCTAssertEqual(calls, expected)
            XCTAssertEqual(checks, expected)
            XCTAssertEqual(sent, expected == 1 ? ["oc_first"] : [])
            if ["later", "toggle", "window", "destination", "chatCycle"].contains(mode) {
                await source.refreshNow()
                await source.refreshNow()
                await source.drainAlerts()
                await alerts.drainDeliveries()
                await model.drain()
                let total = await runner.calls
                print("backlog independent \(mode) calls=\(total) checks=\(checks) sends=\(sent.count)")
                XCTAssertEqual(total, 1)
                XCTAssertEqual(checks, 1)
                XCTAssertEqual(sent, [mode == "destination" ? "oc_next" : "oc_first"])
            }
            if mode == "clear" {
                let saved = await store.stored
                XCTAssertNil(saved["quota-last-read|antigravity"])
            }
            await source.shutdown()
        }
    }

    func testOnlyAcceptedLiveReadsCanSendOneGeminiReset() async throws {
        let (suite, defaults) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let reset = now.addingTimeInterval(300)
        let baseline = makeSnapshot(at: now, remaining: 0, resetAt: reset)
        let newWindow = reset.addingTimeInterval(5 * 3600)
        let renewed = makeSnapshot(at: reset, remaining: 0.98, resetAt: newWindow)
        let repeated = makeSnapshot(at: reset.addingTimeInterval(60), remaining: 0.96, resetAt: newWindow)
        try seed(makeSnapshot(at: now.addingTimeInterval(-3600), resetAt: now), in: defaults)
        let probe = AntigravityQueryProbe(outcomes: [.success(baseline), .failure(.offline), .success(renewed), .success(repeated)])
        let source = makeSource(defaults, clock: TestClock(wallTime: now), frequency: .manualOnly, probe: probe)

        let updates = source.alertUpdates()
        source.start()
        for _ in 0..<4 { await source.refreshNow() }
        await source.shutdown()

        let lark = FakeQuotaAlertNotifier(id: "lark")
        let store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark)], markerStore: store,
                                       isAlertsEnabled: { true })
        var count = 0
        for await update in updates {
            count += 1
            await service.receive(update)
        }
        let payloads = await lark.payloads
        let markers = await store.stored
        let receipts = QuotaAlertReceipt.history(in: try JSONEncoder().encode(markers))
        XCTAssertEqual(count, 3, "Cached and failed reads should be absent")
        XCTAssertEqual(payloads.map(\.title), ["Antigravity Gemini 5 小时额度已重置"])
        XCTAssertTrue(payloads.first?.bodyLines.first?.hasPrefix("剩余 98% · 下次重置 ") == true)
        XCTAssertEqual(receipts.first?.channels["lark"]?.state, .accepted)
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

    private func makeSnapshot(at date: Date, remaining: Decimal = 0.9, resetAt: Date? = nil) -> AntigravityQuotaSnapshot {
        .init(importedAt: date, groups: [
            .init(name: "Gemini", buckets: [
                .init(id: "gemini-5h", window: .fiveHour,
                      remainingFraction: remaining, resetAt: resetAt)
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
