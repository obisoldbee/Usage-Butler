import XCTest
@testable import UsageButlerCore
import UsageButlerDomain
import UsageButlerProviders

final class MiniMaxResetAlertTests: XCTestCase {
    private let origin = 1_800_000_000
    private let interval = 18_000

    // Actual mapper: general.current_interval and general.weekly are remaining
    // percentages; video windows are used/total counts, even the hidden weekly row.
    private func projection(_ t: Int, general: Int, weekly: Int = 100, video: Int = 0,
                            weeklyVideo: Int = 0, generalStatus: Int = 1,
                            first: WakeupWindow? = nil, lag: Int = 0) throws -> ProviderProjection {
        func window(_ duration: Int, _ remaining: Int, status: Int = 1, used: Int = 0, total: Int = 0) -> ParsedMiniMaxQuotaWindow {
            let shift = (duration == interval && first == .weekly || duration == 604_800 && first == .fiveHour) ? lag : 0
            let begin = Int(floor(Double(t - shift) / Double(duration))) * duration + shift
            return .init(startTimeMilliseconds: Int64(origin + begin) * 1000,
                         endTimeMilliseconds: Int64(origin + begin + duration) * 1000,
                         remainsTimeMilliseconds: Int64(begin + duration - t) * 1000,
                         totalCount: Decimal(total), usageCount: Decimal(used), remainingPercent: Decimal(remaining), status: status)
        }
        let at = Date(timeIntervalSince1970: Double(origin + t))
        let context = ParsedMiniMaxParsingContext(completeness: .completeSuccess, sourceVersion: "fixture",
            region: "cn", catalogID: "fixture", contractVersion: "fixture", fetchedAt: at)
        let source = ProviderSourceIdentity(providerID: .miniMax, adapterID: "mmx", executableIdentity: "fixture",
            cliVersion: "fixture", schemaVersion: "fixture", contractVersion: "fixture")
        let sample = ParsedMiniMaxQuotaSnapshot(baseStatusCode: 0, models: [
            .init(modelName: "general", current: window(interval, general, status: generalStatus),
                  weekly: window(604_800, weekly), weeklyBoostPermille: nil),
            .init(modelName: "video", current: window(86_400, video == 3 ? 0 : 100, used: video, total: 3),
                  weekly: window(604_800, weeklyVideo == 21 ? 0 : 100, used: weeklyVideo, total: 21), weeklyBoostPermille: nil)
        ], droppedRowCount: 0, duplicateRowCount: 0, context: context)
        return QuotaAlertFixture.projection(lastGood: try MiniMaxDomainMapper.map(sample, source: source))
    }

    func testWakeupMappingRestrictsBothWindowsToGeneralExcludingVideo() throws {
        let sample = try XCTUnwrap(projection(20, general: 100, weekly: 81, video: 1, weeklyVideo: 11).state.lastGood)
        let statuses = QuotaExhaustionEvaluator.statuses(in: sample)
        let triggers = WakeupTrigger.provider(sample, resets: statuses)
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers[0].target, .miniMaxGeneral)
        XCTAssertEqual(triggers[0].reading.samples[.fiveHour]?.remaining, 100)
        XCTAssertEqual(triggers[0].reading.samples[.weekly]?.remaining, 81)
        XCTAssertEqual(triggers[0].cycles.count, 2)
        let video = statuses.filter { $0.metricKey.contains("video") }
        XCTAssertFalse(video.isEmpty)
        XCTAssertTrue(WakeupTrigger.provider(sample, resets: video).isEmpty)
    }

    private func service(_ channel: FakeQuotaAlertNotifier, _ store: FakeQuotaAlertMarkerStore) -> QuotaAlertService {
        .init(channels: [.init(id: "lark", notifier: channel)], markerStore: store, isAlertsEnabled: { true })
    }

    private actor Model: QuotaResetWakeupRunner {
        private(set) var calls = 0
        func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure> {
            guard await request.authorize() else { return .failure(.cancelled) }
            calls += 1
            return .success("ok")
        }
    }

    @MainActor
    func testManualWinnerAndDelayedSiblingShareAReadingButNotAnIndependentSpend() async throws {
        for first in WakeupWindow.allCases {
            let other: WakeupWindow = first == .fiveHour ? .weekly : .fiveHour
            for delay in [60, 61] {
                let suite = UUID().uuidString
                let defaults = UserDefaults(suiteName: suite)!
                let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    try? FileManager.default.removeItem(at: path)
                }
                func sample(_ offset: Int) throws -> ProviderQuotaData {
                    try XCTUnwrap(projection(offset, general: 100).state.lastGood)
                }
                let initial = try sample(0), winner = try sample(delay), target = ResetAutoWakeupTarget.miniMaxGeneral
                let discovery = SuccessfulProviderDiscovery(providerID: .miniMax,
                    authority: .init(source: initial.source, operationID: "test"), observedAt: initial.fetchedAt,
                    connection: .connected, authentication: .healthy(.init(authority: .initialDetection, observedAt: initial.fetchedAt)),
                    presence: .entitled)
                let adapter = FakeProviderAdapter(id: .miniMax, capabilities: ControllerFixture.capabilities,
                    discoveryResults: [.success(discovery)],
                    readResults: [.success(initial), .success(winner), .success(try sample(delay + 2))])
                let clock = TestClock(wallTime: initial.fetchedAt)
                let controller = try ProviderController(initialState: ProviderBootstrap.initialState(
                    id: .miniMax, capabilities: ControllerFixture.capabilities, now: initial.fetchedAt),
                    initiallyEnabled: true, adapter: adapter, cache: FakeProviderQuotaCache(), clock: clock,
                    scheduler: RefreshScheduler(clock: clock),
                    policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20),
                                  retryBackoff: [.seconds(60)], shutdownGrace: .seconds(2)))
                await controller.send(.start)
                await controller.send(.refresh(.manual(scope: .provider)))
                let runner = Model()
                var delivered: [QuotaAlertPayload] = [], checks: [Date] = []
                let model = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: runner],
                    load: { .init() }, current: { unit in
                        await controller.currentWakeupData().map { WakeupReading($0, for: unit) }
                    }, notify: { value, _ in delivered.append(value); return .accepted },
                    guardedRefresh: { unit, permit in
                        let result = await controller.recheckAfterWakeup { data in
                            permit(data.map { WakeupReading($0, for: unit) })
                        }
                        if let result { checks.append(result.fetchedAt) }
                        return result.map { WakeupReading($0, for: unit) }
                    }, now: { initial.fetchedAt }, pause: { _ in })
                await controller.monitorWakeup(model)
                model.preferences.enabled = true
                model.preferences[target].windows = [.weekly, .fiveHour]
                await clock.advance(by: .seconds(20))
                await adapter.blockNextRead()
                let old = Task { await controller.send(.refresh(.manual(scope: .provider))) }
                await adapter.waitUntilReadIsBlocked()
                await clock.blockNextReading()
                var event = WakeupTrigger(target: target, reading: WakeupReading(initial, for: target), cycles: [first: "a"])
                event.arrived = initial.fetchedAt
                model.receive([event], destination: "local")
                await clock.waitUntilReadingIsBlocked()
                await adapter.resumeRead(with: .success(try sample(20)))
                _ = await old.value
                await clock.advance(by: .seconds(UInt64(delay - 20)))
                let manual = await controller.send(.refresh(.manual(scope: .provider)))
                XCTAssertEqual(manual, .completed)
                await clock.resumeReading()
                await model.drain()
                XCTAssertEqual(checks, [winner.fetchedAt])
                let shared = WakeupReading(winner, for: target)
                XCTAssertFalse(model.grants.wasRecheck(shared, for: target))
                var delayed = WakeupTrigger(target: target, reading: shared, cycles: [other: "b"])
                delayed.arrived = winner.fetchedAt
                model.receive([delayed, delayed], destination: "local")
                await model.drain()
                let calls = await runner.calls, reads = await adapter.readScopes.count
                print("manual winner \(first) +\(delay) calls=\(calls) reads=\(reads) checks=\(checks.count) sends=\(delivered.count)")
                XCTAssertEqual(calls, delay == 60 ? 1 : 2)
                XCTAssertEqual(reads, 2 + calls)
                XCTAssertEqual(checks.count, calls)
                XCTAssertEqual(delivered.count, calls)
                if delay == 61 {
                    let last = await controller.currentWakeupData()
                    XCTAssertTrue(model.grants.wasRecheck(WakeupReading(try XCTUnwrap(last), for: target), for: target))
                }
                await controller.send(.shutdown)
            }
        }
    }

    private final class ArrivalClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        func update(_ next: Date) { lock.withLock { value = next } }
        func read() -> Date { lock.withLock { value } }
    }

    @MainActor
    func testDedicatedControllerRecheckCanDeliverAnIndependentWindowThroughAlerts() async throws {
        for first in WakeupWindow.allCases {
            for delay in [60, 61, 600] {
                for both in [true, false] {
                    let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
                    let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
                    defer {
                        defaults.removePersistentDomain(forName: suite)
                        try? FileManager.default.removeItem(at: path)
                    }
                    func value(_ t: Int) throws -> ProviderQuotaData {
                        try XCTUnwrap(projection(t, general: t < (first == .fiveHour ? 0 : delay) ? 0 : 100,
                            weekly: t < (first == .weekly ? 0 : delay) ? 0 : 100, first: first, lag: delay).state.lastGood)
                    }
                    let seed = try value(-1), initial = try value(0), next = try value(delay)
                    let discovery = SuccessfulProviderDiscovery(providerID: .miniMax,
                        authority: .init(source: initial.source, operationID: "test"), observedAt: initial.fetchedAt,
                        connection: .connected, authentication: .healthy(.init(authority: .initialDetection, observedAt: initial.fetchedAt)),
                        presence: .entitled)
                    let adapter = FakeProviderAdapter(id: .miniMax, capabilities: ControllerFixture.capabilities,
                        discoveryResults: [.success(discovery)], readResults: [.success(initial), .success(next), .success(try value(delay + 2))])
                    let clock = TestClock(wallTime: initial.fetchedAt)
                    let controller = try ProviderController(initialState: ProviderBootstrap.initialState(
                        id: .miniMax, capabilities: ControllerFixture.capabilities, now: initial.fetchedAt),
                        initiallyEnabled: true, adapter: adapter, cache: FakeProviderQuotaCache(), clock: clock,
                        scheduler: RefreshScheduler(clock: clock), policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20),
                            retryBackoff: [.seconds(60)], shutdownGrace: .seconds(2)))
                    await controller.send(.start)
                    await controller.send(.refresh(.manual(scope: .provider)))
                    let runner = Model(), target = ResetAutoWakeupTarget.miniMaxGeneral
                    let sink = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
                    let alerts = service(sink, store)
                    let arrival = ArrivalClock(initial.fetchedAt)
                    var sent = 0, checks = 0
                    let model = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: runner],
                        load: { .init() }, current: { unit in
                            await controller.currentWakeupData().map { WakeupReading($0, for: unit) }
                        }, notify: { _, _ in sent += 1; return .accepted },
                        guardedRefresh: { unit, permit in
                            checks += 1
                            await clock.advance(by: .seconds(UInt64(checks == 1 ? delay : 2)))
                            let fresh = await controller.recheckAfterWakeup { permit($0.map { WakeupReading($0, for: unit) }) }
                            if let fresh { arrival.update(fresh.fetchedAt) }
                            await alerts.receive(controller.projection())
                            return fresh.map { WakeupReading($0, for: unit) }
                        }, now: { arrival.read() }, pause: { _ in })
                    await controller.monitorWakeup(model)
                    model.preferences.enabled = true
                    model.preferences[target].windows = both ? [.weekly, .fiveHour] : [first]
                    await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                        destination: { "oc_test" })
                    await alerts.receive(QuotaAlertFixture.projection(lastGood: seed))
                    await alerts.receive(controller.projection())
                    await model.drain()
                    let restart = service(sink, store)
                    let reopened = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: runner],
                        load: { .init() }, current: { unit in WakeupReading(next, for: unit) },
                        refresh: { _ in XCTFail("replayed check"); return nil },
                        notify: { _, _ in XCTFail("replayed message"); return .unsent },
                        now: { arrival.read() }, pause: { _ in })
                    await restart.attachWakeup(reopened, destination: { "oc_test" })
                    await restart.receive(QuotaAlertFixture.projection(lastGood: next))
                    let replay = WakeupTrigger.provider(next, resets: QuotaExhaustionEvaluator.statuses(in: next))
                    reopened.receive(replay, destination: "oc_test")
                    await reopened.drain()
                    let calls = await runner.calls, titles = await sink.payloads.map(\.title)
                    print("dedicated \(first) +\(delay) both=\(both) firstResets=\(titles.filter { $0.contains("已重置") }.count) calls=\(calls) checks=\(checks) sends=\(sent)")
                    XCTAssertEqual(titles.filter { $0.contains("已重置") }.count, 2)
                    XCTAssertEqual(calls, delay > 60 && both ? 2 : 1)
                    XCTAssertEqual(sent, calls)
                    XCTAssertEqual(checks, calls)
                    await controller.send(.shutdown)
                }
            }
        }
    }

    @MainActor
    func testAbortedIntentPreservesReportedZeroAndAdjacentRecovery() async throws {
        for automatic in [false, true] {
            for login in [true, false] {
                for recovery in [true, false] {
                    let suite = UUID().uuidString
                    let defaults = UserDefaults(suiteName: suite)!
                    defer { defaults.removePersistentDomain(forName: suite) }
                    let wake = WakeupCoordinator(defaults: defaults, ledgerURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent(suite), runners: [:], load: { .init() },
                        refresh: { _ in nil }, notify: { _, _ in .unsent })
                    wake.preferences.enabled = automatic
                    let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
                    let app = service(channel, store)
                    await app.receive(try projection(-60, general: 0))
                    let prior = wake.grants.snapshot(.miniMaxGeneral)
                    if login { wake.invalidate(.miniMax) } else { wake.invalidate() }
                    let current = wake.grants.snapshot(.miniMaxGeneral)
                    XCTAssertNotEqual(current.revision, prior.revision)
                    XCTAssertEqual(current.account, prior.account)
                    let sample = try projection(recovery ? 20 : -5, general: recovery ? 91 : 0)
                    await app.receive(sample)
                    let restarted = service(channel, store)
                    await restarted.receive(try projection(recovery ? 30 : -1, general: recovery ? 90 : 0))
                    let titles = await channel.payloads.map(\.title)
                    print("intent login=\(login) automatic=\(automatic) adjacent=\(recovery) alerts=\(titles)")
                    XCTAssertEqual(titles, ["MiniMax 当前周期额度已用完"] + (recovery ? ["MiniMax 当前周期额度已重置"] : []))
                }
            }
        }
    }

    func testHealthyFiveHourRolloversStaySilentInBothChannelsAndHistory() async throws {
        let system = FakeQuotaAlertNotifier(id: "system"), lark = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = QuotaAlertService(channels: [.init(id: "system", notifier: system), .init(id: "lark", notifier: lark)],
                                   markerStore: store, isAlertsEnabled: { true })
        for (t, remaining) in [(-30, 1), (20, 100), (interval + 30, 97)] {
            await app.receive(try projection(t, general: remaining))
        }
        let systemCount = await system.payloads.count, larkCount = await lark.payloads.count, saved = await store.stored
        XCTAssertEqual(systemCount, 0); XCTAssertEqual(larkCount, 0)
        XCTAssertTrue(QuotaAlertReceipt.history(in: try JSONEncoder().encode(saved)).isEmpty)
    }

    func testOnlyNextResetAfterExhaustionSurvivesRestart() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let first = service(channel, store)
        await first.receive(try projection(-60, general: 0))
        await first.receive(try projection(-15, general: 0))
        let after = service(channel, store)
        await after.receive(try projection(40, general: 89))
        await after.receive(try projection(300, general: 83))
        await after.receive(try projection(interval + 60, general: 100))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["MiniMax 当前周期额度已用完", "MiniMax 当前周期额度已重置"])
        XCTAssertTrue(messages.last?.bodyLines.first?.hasPrefix("剩余 89%") == true)
    }

    func testDailyAndWeeklyVideoExhaustionStillDispatchesButRefillsNeverDo() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = service(channel, store)
        await app.receive(try projection(-60, general: 40, video: 3, weeklyVideo: 21))
        await app.receive(try projection(-30, general: 40, video: 1, weeklyVideo: 20))
        await app.receive(try projection(30, general: 100, video: 0, weeklyVideo: 0))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["MiniMax 2 项额度已用完"])
        XCTAssertTrue(messages.first?.bodyLines.allSatisfy { $0.contains("赠送视频") } == true)
    }

    func testSameWindowRefillDoesNotSpeakOrDisarmNextReset() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = service(channel, store)
        await app.receive(try projection(-600, general: 0))
        await app.receive(try projection(-200, general: 2))
        let before = await channel.payloads
        XCTAssertEqual(before.map(\.title), ["MiniMax 当前周期额度已用完"])
        await app.receive(try projection(30, general: 100))
        let after = await channel.payloads
        XCTAssertEqual(after.map(\.title), ["MiniMax 当前周期额度已用完", "MiniMax 当前周期额度已重置"])
    }

    func testSamePeriodResetCardsAllowNewExhaustionsButOnlyOneScheduledReset() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = service(channel, store)
        for (index, balance) in [0, 0, 100, 0, 0, 100, 0].enumerated() {
            await app.receive(try projection(-600 + index * 60, general: balance))
        }
        await app.receive(try projection(30, general: 100))
        await app.receive(try projection(90, general: 100))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), Array(repeating: "MiniMax 当前周期额度已用完", count: 3)
            + ["MiniMax 当前周期额度已重置"])
    }

    func testSkippedSuccessorAndUnknownValuesDoNotArmFutureResets() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let first = service(channel, store)
        await first.receive(try projection(-30, general: 0))
        let next = service(channel, store)
        await next.receive(try projection(interval + 30, general: 96))
        await next.receive(try projection(2 * interval - 30, general: 0, generalStatus: 99))
        await next.receive(try projection(2 * interval + 30, general: 100))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["MiniMax 当前周期额度已用完"])
    }

    func testWeeklyExhaustionDoesNotArmFiveHourWindowOrVideo() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = service(channel, store)
        await app.receive(try projection(-30, general: 40, weekly: 0, video: 3))
        await app.receive(try projection(30, general: 98, weekly: 99, video: 0))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["MiniMax 2 项额度已用完", "MiniMax 周额度已重置"])
    }

    func testExplicitSourceZeroInGeneralStatusTwoArmsOnlyItsNextReset() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let app = service(channel, store)
        await app.receive(try projection(-120, general: 0, generalStatus: 2))
        await app.receive(try projection(20, general: 96))
        await app.receive(try projection(interval - 30, general: 1, generalStatus: 2))
        await app.receive(try projection(interval + 30, general: 100))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["MiniMax 当前周期额度已用完", "MiniMax 当前周期额度已重置"])
    }

    func testStatusTwoWithOtherCountsOrInvalidWindowIsNotEvidenceOfExhaustion() throws {
        for (name, count, end) in [("video", 3, 2000), ("video", 0, 2000),
                                   ("general", 2, 2000), ("general", 0, 1000)] {
            let raw = ParsedMiniMaxQuotaWindow(startTimeMilliseconds: 1000, endTimeMilliseconds: Int64(end),
                remainsTimeMilliseconds: 500, totalCount: Decimal(count), usageCount: Decimal(count),
                remainingPercent: 0, status: 2)
            let model = ParsedMiniMaxModelQuota(modelName: name, current: raw, weekly: raw, weeklyBoostPermille: nil)
            let first = try XCTUnwrap(MiniMaxQuotaProjector.project(model).first)
            XCTAssertEqual(first.value, .unavailable(.unsupportedStatus(2)))
        }
    }

    func testLegacyZeroCarriesAcrossUpgradeAndWaitsForUsableSuccessor() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        await service(channel, store).receive(try projection(-30, general: 0))
        var legacy = await store.stored
        for (key, value) in legacy where key.hasPrefix("quota-window-v1|") {
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
            fields["miniMaxReachedLimit"] = nil
            fields["miniMaxResetPending"] = nil
            legacy[key] = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        }
        let upgraded = FakeQuotaAlertMarkerStore(stored: legacy)
        await service(channel, upgraded).receive(try projection(10, general: 0))
        let before = await channel.payloads
        XCTAssertFalse(before.contains { $0.title.contains("已重置") })
        let restarted = service(channel, upgraded)
        await restarted.receive(try projection(60, general: 80))
        await restarted.receive(try projection(130, general: 79))
        let after = await channel.payloads
        XCTAssertEqual(after.filter { $0.title.contains("已重置") }.count, 1)
        XCTAssertTrue(after.last?.bodyLines.first?.hasPrefix("剩余 80%") == true)
    }

    @MainActor
    func testTwoRealBoundariesWithNoIntermediateReadKeepOneFirstAlertAndRecheckEachSpend() async throws {
        for first in WakeupWindow.allCases {
            for gap in [0, 60, 61, 600] {
                for mode in ["both", "five", "week", "used", "changed"] {
                    let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
                    defer {
                        defaults.removePersistentDomain(forName: suite)
                        try? FileManager.default.removeItem(at: file)
                    }
                    let target = ResetAutoWakeupTarget.miniMaxGeneral, runner = Model()
                    let sink = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
                    let alerts = service(sink, store)
                    let seed = try projection(-1, general: 0, weekly: 0, first: first, lag: gap)
                    let batch = try projection(gap, general: mode == "used" && first == .fiveHour ? 90 : 100,
                        weekly: mode == "used" && first == .weekly ? 90 : 100, first: first, lag: gap)
                    let initial = try XCTUnwrap(batch.state.lastGood)
                    let used = mode == "changed" ? 99 : 100
                    let next = try XCTUnwrap(projection(gap + 2, general: used, weekly: used, first: first, lag: gap).state.lastGood)
                    var current = WakeupReading(initial, for: target)
                    var reports: [String] = [], checks = 0
                    func make() -> WakeupCoordinator {
                        WakeupCoordinator(defaults: defaults, ledgerURL: file, runners: [target: runner],
                            load: { .init() }, current: { _ in current }, refresh: { _ in
                                checks += 1
                                current = WakeupReading(next, for: target)
                                return current
                            }, notify: { p, _ in reports.append(p.bodyLines.last ?? ""); return .accepted },
                            now: { initial.fetchedAt }, pause: { _ in })
                    }
                    let model = make()
                    model.preferences.enabled = true
                    model.preferences[target].windows = mode == "five" ? [.fiveHour] : mode == "week" ? [.weekly] : [.fiveHour, .weekly]
                    await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                              destination: { "oc_test" })
                    await alerts.receive(seed)
                    await alerts.receive(batch)
                    await model.drain()
                    let reopened = make()
                    reopened.receive(WakeupTrigger.provider(initial, resets: QuotaExhaustionEvaluator.statuses(in: initial)), destination: "oc_test")
                    await reopened.drain()
                    let calls = await runner.calls, resets = await sink.payloads.filter { $0.title.contains("已重置") }
                    let ledger = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: file))
                    let signatures = ledger.filter { !$0.key.hasPrefix("pair.") }.values.flatMap { $0 }.count
                    print("batch \(first) gap=\(gap) \(mode) first=\(resets.count) signatures=\(signatures) calls=\(calls) checks=\(checks) reports=\(reports)")
                    XCTAssertEqual(resets.count, 1)
                    XCTAssertEqual(resets.first?.bodyLines.count, 2)
                    XCTAssertEqual(signatures, mode == "week" || mode == "five" ? 1 : 2)
                    XCTAssertEqual(calls, gap > 60 && mode == "both" ? 2 : 1)
                    XCTAssertEqual(checks, calls)
                    XCTAssertEqual(reports.count, calls)
                    for report in reports {
                        let five = report.contains("5 小时"), week = report.contains("周重置")
                        XCTAssertEqual(five && week, gap <= 60)
                        if gap > 60 {
                            XCTAssertTrue(five || week)
                            if mode == "five" { XCTAssertFalse(week) }
                            if mode == "week" { XCTAssertFalse(five) }
                        }
                    }
                    if calls == 2 { XCTAssertNotEqual(reports.first, reports.last) }
                }
            }
        }
    }
}
