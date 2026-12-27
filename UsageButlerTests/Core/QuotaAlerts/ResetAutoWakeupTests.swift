import Foundation
import SwiftUI
import UsageButlerDomain
import UsageButlerUI
import UsageButlerInfrastructure
import XCTest

@testable import UsageButlerCore

@MainActor
final class ResetAutoWakeupTests: XCTestCase {
    func testAccountGenerationScopesWeeklyAndExhaustionMarkersWithAutomaticOff() async {
        for changed in [false, true] {
            for scenario in ["weekly", "recovery", "exhaustion", "older"] {
                let s = Setup(), store = FakeQuotaAlertMarkerStore()
                defer { s.cleanup() }
                let sink = FakeQuotaAlertNotifier(id: "system")
                let boundary = Date(timeIntervalSince1970: 1_800_000_000)
                func sample(_ t: Double, _ remaining: Int, _ next: Double) -> ProviderProjection {
                    QuotaAlertFixture.projection(lastGood: QuotaAlertFixture.openAIWeeklyQuotaData(
                        remainingPercent: Decimal(remaining), fetchedAt: boundary.addingTimeInterval(t),
                        resetAt: boundary.addingTimeInterval(next)))
                }
                func open() async -> QuotaAlertService {
                    let service = QuotaAlertService(channels: [.init(id: "system", notifier: sink)],
                        markerStore: store, isAlertsEnabled: { true })
                    let model = s.make()
                    XCTAssertFalse(model.preferences.enabled)
                    await service.attachWakeup(model, destination: { nil })
                    return service
                }
                let prior = await open()
                let exhaust = scenario == "exhaustion" || scenario == "recovery"
                await prior.receive(sample(-30, exhaust ? 0 : 28, 0))
                await prior.shutdown()
                if changed { s.make().grants.invalidate(.openAICodex, newAccount: true) }
                let next = await open()
                switch scenario {
                case "weekly": await next.receive(sample(1, 100, 604800))
                case "exhaustion": await next.receive(sample(-10, 0, 0))
                case "older": await next.receive(sample(-40, 0, 0))
                default: await next.receive(sample(-10, 45, 0))
                }
                let titles = await sink.payloads.map(\.title)
                let history = QuotaAlertReceipt.history(in: await store.loadMarkers())
                print("automatic off", scenario, "changed", changed, titles, "history", history.count)
                let independent = scenario == "older" || scenario == "exhaustion"
                XCTAssertEqual(titles.count, (exhaust ? 1 : 0) + (independent == changed ? 1 : 0))
                XCTAssertEqual(history.count, titles.count)
                await next.shutdown()
            }
        }
    }

    func testCompletedIdentityBreakDoesNotCarryDisplayedTimestampIntoNewAccount() async {
        let s = Setup(), store = FakeQuotaAlertMarkerStore()
        defer { s.cleanup() }
        let sink = FakeQuotaAlertNotifier(id: "system")
        let boundary = Date(timeIntervalSince1970: 1_800_000_000)
        let model = s.make()
        func service() async -> QuotaAlertService {
            let service = QuotaAlertService(channels: [.init(id: "system", notifier: sink)],
                markerStore: store, isAlertsEnabled: { true })
            await service.attachWakeup(model, destination: { nil })
            return service
        }
        let prior = await service()
        let initial = QuotaAlertFixture.projection(lastGood: QuotaAlertFixture.openAIWeeklyQuotaData(
            remainingPercent: 28, fetchedAt: boundary, resetAt: boundary.addingTimeInterval(300)))
        await prior.receive(initial)
        model.grants.invalidate(.openAICodex, newAccount: true)
        let missing = ProviderReducer.reduce(state: initial.state, event: .readAccountMissing, now: boundary)
        let projection = ProviderProjection(revision: 2, isEnabled: true, phase: .running, state: missing)
        XCTAssertTrue(projection.openAIAccountMissing)
        await prior.receive(projection)
        await prior.shutdown()
        let reopened = await service()
        let new = QuotaAlertFixture.projection(lastGood: QuotaAlertFixture.openAIWeeklyQuotaData(
            remainingPercent: 0, fetchedAt: boundary, resetAt: boundary.addingTimeInterval(300)))
        await reopened.receive(new)
        await reopened.receive(new)
        let titles = await sink.payloads.map(\.title)
        print("completed break, equal timestamp, fresh exhaustion", titles)
        XCTAssertEqual(titles.count, 1)
        XCTAssertTrue(titles.first?.contains("已用完") == true)
        await reopened.shutdown()
    }

    private actor Stub: QuotaResetWakeupRunner {
        var localReads = 0
        var directoryReads = 0
        func localCatalog() -> WakeupCatalog {
            localReads += 1
            let json = #"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["high"]}]}"#
            return WakeupCatalog(codex: Data(json.utf8))
        }
        func directory() -> WakeupCatalog {
            directoryReads += 1
            return WakeupCatalog(antigravity: "gemini-4-carbon-low\tGemini\nclaude-sonnet-5-5-low\tClaude")
        }
        private(set) var requests: [WakeupRequest] = []
        private(set) var firstDelivered = false
        private(set) var reserved = false
        private(set) var pauses: [Duration] = []
        let system = FakeQuotaAlertNotifier(id: "system")
        let lark = FakeQuotaAlertNotifier(id: "lark")
        let file: URL
        var replyGate: TestClock?
        func suspendReply(_ gate: TestClock) { replyGate = gate }
        var result: Result<String, WakeupFailure> = .success("ok")
        init(_ file: URL) { self.file = file }
        func set(_ result: Result<String, WakeupFailure>) { self.result = result }
        func pause(_ t: Duration) { pauses.append(t) }
        func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure> {
            let a = await system.payloads.last?.title
            let b = await lark.payloads.last?.title
            firstDelivered = a == b && a?.contains("已重置") == true
            reserved = (try? String(contentsOf: file, encoding: .utf8))?.contains(request.target.rawValue) == true
            guard await request.authorize() else { return .failure(.cancelled) }
            requests.append(request)
            if let replyGate { _ = await replyGate.reading() }
            return result
        }
    }

    @MainActor private final class Setup {
        let suite = "io.github.obisoldbee.UsageButler.Tests.Wake." + UUID().uuidString
        let defaults: UserDefaults
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file: URL
        let stub: Stub
        var checks = 0
        var second: [QuotaAlertPayload] = []
        var replies: [WakeupReading] = []
        var current: WakeupReading?
        init() {
            defaults = UserDefaults(suiteName: suite)!
            file = directory.appendingPathComponent("ledger")
            stub = Stub(file)
            for key in [
                ProviderPreferenceKey.quotaAlertsEnabled, ProviderPreferenceKey.openAIEnabled,
                ProviderPreferenceKey.miniMaxEnabled, AntigravityQuotaRefresh.enabledKey,
            ] {
                defaults.set(true, forKey: key)
            }
        }
        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        func make(now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) },
                  catalog: (@Sendable () async -> WakeupCatalog)? = nil) -> WakeupCoordinator {
            WakeupCoordinator(
                defaults: defaults, ledgerURL: file,
                runners: Dictionary(
                    uniqueKeysWithValues: ResetAutoWakeupTarget.allCases.map {
                        ($0, stub as any QuotaResetWakeupRunner)
                    }),
                load: { [stub] in await stub.directory() }, codexOnly: catalog ?? { ResetAutoWakeupTests.verified },
                current: { [weak self] _ in self?.current },
                refresh: { [weak self] _ in
                    guard let self else { return nil }
                    checks += 1
                    return replies.isEmpty ? nil : replies.removeFirst()
                },
                notify: { [weak self] payload, chat in
                    XCTAssertEqual(chat, "same-fixture")
                    self?.second.append(payload)
                    return .accepted
                }, now: now, pause: { [stub] t in await stub.pause(t) })
        }
        func alerts(_ model: WakeupCoordinator) async -> QuotaAlertService {
            let service = QuotaAlertService(
                channels: [.init(id: "system", notifier: stub.system), .init(id: "lark", notifier: stub.lark)],
                markerStore: FakeQuotaAlertMarkerStore(), isAlertsEnabled: { true })
            await service.attachWakeup(model, preferences: { [suite] in
                WakeupPreferences.load(UserDefaults(suiteName: suite)!)
            }, destination: { "same-fixture" })
            return service
        }
    }

    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private func reading(left: Decimal = 100, delay: Double = 0, five: Bool = true, week: Bool = true) -> WakeupReading
    {
        .init(
            at: date.addingTimeInterval(delay),
            samples: [
                .fiveHour: .init(remaining: left, resetAt: five ? date.addingTimeInterval(18000) : nil, key: "5"),
                .weekly: .init(remaining: left, resetAt: week ? date.addingTimeInterval(604800) : nil, key: "7"),
            ])
    }
    private func trigger(_ value: WakeupReading, _ cycle: String = "A") -> WakeupTrigger {
        .init(target: .openAICodex, reading: value, cycles: [.fiveHour: cycle, .weekly: cycle])
    }
    private func enable(_ model: WakeupCoordinator, target: ResetAutoWakeupTarget = .openAICodex) {
        model.preferences.enabled = true
        model.preferences[target].windows = [.fiveHour, .weekly]
    }

    nonisolated private static let verified = WakeupCatalog(codex: Data(
        #"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))

    private final class WallClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant: Date
        init(_ value: Date) { instant = value }
        func set(_ value: Date) { lock.withLock { instant = value } }
        func read() -> Date { lock.withLock { instant } }
    }

    func testPromptEditingCannotSpendDraftOrSaveItUntilExplicitCommit() async {
        for draft in ["虚构半句", "", "  "] {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            model.preferences.prompt = "完整 文本"
            model.promptText = draft
            XCTAssertTrue(model.hasPendingPrompt)
            XCTAssertEqual(WakeupPreferences.load(s.defaults).effectivePrompt, "完整 文本")
            model.test(.openAICodex)
            await model.drain()
            s.current = reading()
            s.replies = [reading(delay: 2)]
            model.receive([trigger(reading())], destination: "same-fixture")
            await model.drain()
            let calls = await s.stub.requests
            XCTAssertEqual(calls.map(\.prompt), ["完整 文本"])
            XCTAssertEqual(s.second.count, 1)
            model.cancelPrompt()
            XCTAssertEqual(model.promptText, "完整 文本")
            model.promptText = draft
            model.savePrompt()
            XCTAssertFalse(model.hasPendingPrompt)
            XCTAssertEqual(WakeupPreferences.load(s.defaults).prompt, draft == "虚构半句" ? draft : WakeupPreferences.defaultPrompt)
        }
    }

    func testRedactionCoversOverlappingPromptAndFieldBeforeTruncation() async {
        for (index, pair) in [
            ("token", "token: toy7 ok"), ("api_key", "\"api_key\" \n : \"toy7 toy8\" ok"),
            ("token =", "refresh_token   =   'toy7' ok"), ("to", "secret: toy7 ok"),
            ("password", String(repeating: "x ", count: 17) + "password=toy7 ok"),
            ("authorization", String(repeating: "x ", count: 26) + "authorization: Bearer toy7 ok")
        ].enumerated() {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            model.preferences.prompt = pair.0
            await s.stub.set(.success(pair.1))
            s.current = reading()
            s.replies = [reading(delay: 2)]
            model.test(.openAICodex)
            await model.drain()
            let local = model.feedback[.openAICodex] ?? ""
            model.receive([trigger(reading())], destination: "same-fixture")
            await model.drain()
            let reopened = s.make()
            XCTAssertEqual(reopened.history.count, 2)
            XCTAssertEqual(s.second.count, 1)
            let views = [local, s.second.flatMap(\.bodyLines).joined()] + reopened.history.map(\.summary)
            let leaks = views.filter { $0.contains("toy") || $0.contains("y7") || $0.contains("token") }.count
            print("summary case \(index) exposedSurfaces=\(leaks) diagnostics=\(model.diagnostics.count)")
            XCTAssertEqual(leaks, 0)
            XCTAssertTrue(model.diagnostics.isEmpty)
            if index < 4 { XCTAssertTrue(views.allSatisfy { $0.contains("ok") }) }
        }
    }

    private actor FollowupProcess: ChildProcessClient {
        let mode: String, gate: TestClock
        var handoffs = 0
        init(_ mode: String, _ gate: TestClock) { self.mode = mode; self.gate = gate }
        func shutdown() async {}
        func run(_ request: ChildProcessRequest) async -> Result<ChildProcessOutput, ProviderFailure> {
            XCTFail("Follow-up must have a launch gate")
            return .failure(Self.cancelled)
        }
        private static let cancelled = ProviderFailure(code: .cancelled, retryClass: .never,
            userMessageKey: "cancelled", diagnosticCode: "process.cancelled", recovery: nil)
        func run(_ request: ChildProcessRequest, authorizedBy check: (@Sendable () async -> Bool)?) async
            -> Result<ChildProcessOutput, ProviderFailure> {
            if mode == "first" || mode == "retry" && handoffs == 1 { _ = await gate.reading() }
            guard let check, await check() else { return .failure(Self.cancelled) }
            handoffs += 1
            if mode == "ambiguous" || mode == "accepted" && handoffs == 2 { _ = await gate.reading() }
            let answer = mode == "ambiguous" ? "" : handoffs == 1 ? #"{"ok":false}"# : #"{"ok":true}"#
            return .success(.init(termination: .exited(code: 0), standardOutput: Data(answer.utf8), redactedStandardError: Data()))
        }
    }

    func testRealNotifierPersistsOnlyAtHandoffAndNeverReplaysAnUnconfirmedDelivery() async throws {
        for mode in ["first", "retry", "accepted", "ambiguous"] {
            let s = Setup(), gate = TestClock()
            defer { s.cleanup() }
            await gate.blockNextReading()
            let client = FollowupProcess(mode, gate)
            let notifier = try XCTUnwrap(LarkCLIQuotaAlertNotifier(processClient: client,
                executableURL: URL(fileURLWithPath: "/fake/lark-cli"), baseEnvironment: [:], chatID: "oc_test_chat"))
            let model = WakeupCoordinator(defaults: s.defaults, ledgerURL: s.file, runners: [.openAICodex: s.stub],
                load: { Self.verified }, codexOnly: { Self.verified }, current: { _ in s.current },
                refresh: { _ in s.checks += 1; return self.reading(delay: 2) },
                notify: { _, _ in XCTFail(); return .unsent },
                guardedNotify: { payload, destination, permission in
                    await notifier.deliverFollowup(payload, to: destination, permission: permission, enabled: { true })
                }, now: { Date(timeIntervalSince1970: 1_800_000_000) }, pause: { _ in })
            enable(model)
            s.current = reading()
            model.receive([trigger(reading())], destination: "oc_test_chat")
            await gate.waitUntilReadingIsBlocked()
            let reboot = s.make(), pending = try XCTUnwrap(reboot.history.first?.delivery)
            XCTAssertEqual(pending, mode == "first" ? .unsent : mode == "retry" ? .failed : .uncertain)
            reboot.receive([trigger(reading())], destination: "same-fixture")
            await reboot.drain()
            if mode == "first" || mode == "retry" { model.preferences.enabled = false; model.preferences.enabled = true }
            await gate.resumeReading()
            await model.drain()
            let actual = await client.handoffs, calls = await s.stub.requests.count
            let final = try XCTUnwrap(s.make().history.first?.delivery)
            print("transport \(mode) barrier=\(pending.rawValue) final=\(final.rawValue) handoffs=\(actual) calls=\(calls) checks=\(s.checks)")
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(s.checks, 1)
            XCTAssertTrue(s.second.isEmpty)
            XCTAssertEqual(actual, mode == "first" ? 0 : mode == "accepted" ? 2 : 1)
            XCTAssertEqual(final, mode == "accepted" ? .accepted : pending)
        }
    }

    func testNormalizedEchoAndUnacknowledgedDeliveryAreSafeAcrossRestart() async {
        let s = Setup(), gate = TestClock()
        defer { s.cleanup() }
        await gate.blockNextReading()
        let model = WakeupCoordinator(defaults: s.defaults, ledgerURL: s.file, runners: [.openAICodex: s.stub],
            load: { Self.verified }, codexOnly: { Self.verified }, current: { _ in s.current },
            refresh: { _ in s.checks += 1; return self.reading(delay: 2) },
            notify: { payload, _ in
                s.second.append(payload)
                _ = await gate.reading()
                return .accepted
            }, now: { Date(timeIntervalSince1970: 1_800_000_000) }, pause: { _ in })
        enable(model)
        s.current = reading()
        model.preferences.prompt = "虚构   句子"
        await s.stub.set(.success("虚构\n句子  \"token\": \"fixture value\"  Bearer abc  ok"))
        model.receive([trigger(reading())], destination: "same-fixture")
        await gate.waitUntilReadingIsBlocked()
        let reboot = s.make()
        XCTAssertEqual(reboot.history.first?.delivery, .uncertain)
        for value in [reboot.history.first?.summary ?? "", s.second.first?.bodyLines.joined() ?? ""] {
            XCTAssertFalse(value.contains("虚构"))
            XCTAssertFalse(value.contains("fixture"))
            XCTAssertFalse(value.contains("value"))
            XCTAssertFalse(value.contains("abc"))
            XCTAssertTrue(value.contains("ok"))
        }
        reboot.receive([trigger(reading())], destination: "same-fixture")
        await reboot.drain()
        await gate.resumeReading()
        await model.drain()
        let calls = await s.stub.requests.count
        print("interrupted delivery \(reboot.history.first?.delivery.rawValue ?? "-") calls=\(calls) checks=\(s.checks) second=\(s.second.count)")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(s.second.count, 1)
        XCTAssertEqual(s.make().history.first?.delivery, .accepted)
    }

    func testCrossingActualEndDuringDirectoryReplyAndDeliveryWithoutANewSample() async {
        for point in ["directory", "reply", "delivery", "before"] {
            let s = Setup()
            defer { s.cleanup() }
            let clock = WallClock(date), gate = TestClock()
            await gate.blockNextReading()
            if point == "reply" { await s.stub.suspendReply(gate) }
            s.current = reading()
            let model = WakeupCoordinator(defaults: s.defaults, ledgerURL: s.file, runners: [.openAICodex: s.stub],
                load: { .init() }, codexOnly: {
                    if point == "directory" || point == "before" { _ = await gate.reading() }
                    return Self.verified
                }, current: { _ in s.current }, refresh: { _ in s.checks += 1; return self.reading(delay: 2) },
                notify: { _, _ in XCTFail(); return .unsent }, guardedNotify: { payload, _, allowed in
                    if point == "delivery" { _ = await gate.reading() }
                    guard await allowed() else { return .unsent }
                    s.second.append(payload)
                    return .accepted
                }, now: { clock.read() }, pause: { _ in })
            enable(model)
            model.receive([single(.fiveHour, at: 0)], destination: "same-fixture")
            await gate.waitUntilReadingIsBlocked()
            if point == "delivery" {
                // Channel preflight has not permitted an attempt yet.
                XCTAssertEqual(s.make().history.first?.delivery, .unsent)
            }
            clock.set(date.addingTimeInterval(point == "before" ? 17_999 : 18_000))
            await gate.resumeReading()
            await model.drain()
            let count = await s.stub.requests.count
            print("wall clock \(point) calls=\(count) checks=\(s.checks) sends=\(s.second.count)")
            XCTAssertEqual(count, point == "directory" ? 0 : 1)
            XCTAssertEqual(s.checks, ["delivery", "before"].contains(point) ? 1 : 0)
            XCTAssertEqual(s.second.count, point == "before" ? 1 : 0)
        }
    }

    func testExpiredLiveAtLaunchWithoutNewReadDoesNotSpend() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        let at = Date(timeIntervalSince1970: 1_000_000_000)
        let expired = WakeupReading(at: at, samples: [
            .fiveHour: .init(remaining: 100, resetAt: at.addingTimeInterval(60), key: "expired")])
        s.current = expired
        model.receive([single(.fiveHour, at: 0, data: expired)], destination: "same-fixture")
        await model.drain()
        let calls = await s.stub.requests.count
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(s.second.isEmpty)
    }

    func testClickCannotAdoptChangedSettingsOrValidateAnotherScope() async {
        for change in ["prompt", "model", "timeout", "account", "cache", "revert"] {
            let s = Setup()
            defer { s.cleanup() }
            let gate = TestClock()
            await gate.blockNextReading()
            let beforeLaunch = ["model", "prompt", "timeout", "revert"].contains(change)
            let model = s.make(catalog: {
                if beforeLaunch { _ = await gate.reading() }
                return .init()
            })
            let t = ResetAutoWakeupTarget.openAICodex
            model.preferences[t].choose("explicit", for: t, in: .init())
            if !beforeLaunch { await s.stub.suspendReply(gate) }
            model.test(t)
            await gate.waitUntilReadingIsBlocked()
            switch change {
            case "prompt": model.preferences.prompt = "new"
            case "timeout": model.preferences.timeout = .sixty
            case "model": model.preferences[t].choose("changed", for: t, in: .init())
            case "account": model.invalidate(.openAI, newAccount: true)
            case "revert":
                model.preferences[t].effort = "high"
                model.preferences[t].effort = "low"
            default: model.invalidate()
            }
            await gate.resumeReading()
            await model.drain()
            let calls = await s.stub.requests
            print("manual \(change) calls=\(calls.count) validated=\(model.canInvokeAutomatically(t))")
            XCTAssertEqual(calls.count, beforeLaunch ? 0 : 1)
            XCTAssertFalse(model.canInvokeAutomatically(t))
            XCTAssertTrue(model.history.isEmpty)
            XCTAssertTrue(s.second.isEmpty)
            XCTAssertEqual(s.checks, 0)
        }
    }

    func testDirectoryAbsenceDamageAndExplicitDenialNeverAuthorizePresets() async {
        let target = ResetAutoWakeupTarget.openAICodex
        for raw in ["", "broken", #"{"models":[]}"#,
                    #"{"models":[{"slug":"gpt-6-luna","visibility":"hide","supported_reasoning_levels":["low"]}]}"#,
                    #"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["persistent"]}]}"#] {
            let s = Setup()
            defer { s.cleanup() }
            let directory = WakeupCatalog(codex: raw.isEmpty ? nil : Data(raw.utf8))
            let model = s.make(catalog: { directory })
            enable(model)
            s.current = reading()
            model.receive([trigger(reading())], destination: nil)
            await model.drain()
            let requests = await s.stub.requests.count
            print("catalog bytes=\(raw.utf8.count) calls=\(requests) checks=\(s.checks)")
            XCTAssertEqual(requests, 0)
            XCTAssertEqual(s.checks, 0)
            XCTAssertFalse(model.canInvokeAutomatically(target))
            let next = s.make(catalog: { Self.verified })
            next.receive([trigger(reading(), "new")], destination: nil)
            await next.drain()
            let calls = await s.stub.requests
            XCTAssertEqual(calls.map(\.effort), ["low"])
            XCTAssertTrue(next.canInvokeAutomatically(target))
        }
    }

    func testPairRequiresMatchingCyclesAndBothClocks() async throws {
        for first in WakeupWindow.allCases {
            let other: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            for change in ["missing", "boundary", "different", "key", "lateSample", "lateArrival", "negative", "same",
                           "oldSame", "oldDifferent"] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model, target: .miniMaxGeneral)
                var a = reading(), b = reading(delay: change == "lateSample" ? 61 : 60)
                for w in WakeupWindow.allCases {
                    a.samples[w]?.startsAt = date
                    b.samples[w]?.startsAt = date
                }
                switch change {
                case "missing": b.samples[first] = nil
                case "boundary": a.samples[first] = .init(remaining: 100, resetAt: nil, key: "absent")
                case "key": b.samples[first] = .init(remaining: 100, resetAt: a.samples[first]?.resetAt, key: "other")
                case "different", "oldDifferent":
                    let duration: Double = other == .weekly ? 604800 : 18000
                    let start = date.addingTimeInterval(-600)
                    let old = WakeupReading.Sample(remaining: 100, resetAt: start.addingTimeInterval(duration),
                                                   key: "old", startsAt: start)
                    a.samples[other] = old
                    b.samples[other] = old
                default: break
                }
                let one = single(first, at: 0, target: .miniMaxGeneral, data: a)
                let arrival: Double = change == "lateArrival" ? 61 : change == "negative" ? -1 : 60
                let two = single(other, at: arrival, target: .miniMaxGeneral, data: b)
                let reportable = WakeupLedger.sameRound(model.bind(one), model.bind(two))
                XCTAssertEqual(reportable, change == "same" || change == "oldSame", change)
                print("reportable", first, change, reportable)
                s.current = a
                model.receive([one], destination: "same-fixture")
                await model.drain()
                if change.hasPrefix("old") {
                    // Previous ledgers included MiniMax's explicit start and end.
                    var saved = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: s.file))
                    let key = try XCTUnwrap(saved.keys.first { $0.hasPrefix("pair.") })
                    let raw = try XCTUnwrap(saved[key]?.first)
                    var pair = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                    pair.removeValue(forKey: "boundary")
                    pair.removeValue(forKey: "keys")
                    saved[key] = [String(decoding: try JSONSerialization.data(withJSONObject: pair), as: UTF8.self)]
                    try JSONEncoder().encode(saved).write(to: s.file)
                }
                let next = s.make()
                s.current = b
                next.receive([two, two], destination: "same-fixture")
                await next.drain()
                let calls = await s.stub.requests.count
                print("cycle \(first) \(change) calls=\(calls) sends=\(s.second.count)")
                XCTAssertEqual(calls, ["same", "oldSame", "missing", "boundary"].contains(change) ? 1 : 2)
                XCTAssertEqual(next.history.first?.trigger == "全量重置", change == "same" || change == "oldSame")
                XCTAssertEqual(s.second.count, calls)
            }
        }
    }

    func testManualResultReusedByRecheckStillAllowsIndependentEvent() async {
        for first in WakeupWindow.allCases {
            let other: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            for delay: Double in [60, 61] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model)
                let shared = reading(delay: delay)
                s.replies = [shared, reading(delay: delay + 2)]
                s.current = reading()
                model.receive([single(first, at: 0)], destination: "same-fixture")
                await model.drain()
                s.current = shared
                let later = single(other, at: delay, data: shared)
                model.receive([later, later], destination: "same-fixture")
                await model.drain()
                let calls = await s.stub.requests.count
                print("shared read \(first) +\(delay) calls=\(calls) sends=\(s.second.count)")
                XCTAssertEqual(calls, delay == 60 ? 1 : 2)
                XCTAssertEqual(s.second.count, calls)
                XCTAssertEqual(s.checks, calls)
            }
        }
    }

    func testAdjacentRealBoundaryCanReplacePreviousPeerAtItsOwnEnd() async {
        for first in WakeupWindow.allCases {
            let other: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            for delay: Double in [60, 61] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model, target: .miniMaxGeneral)
                let boundary = date.addingTimeInterval(delay)
                let duration: Double = other == .weekly ? 604_800 : 18_000
                var left = reading(), right = reading(delay: delay)
                left.samples[first]?.startsAt = date
                right.samples[first]?.startsAt = date
                left.samples[other] = .init(remaining: 0, resetAt: boundary, key: "peer",
                                             startsAt: boundary.addingTimeInterval(-duration))
                right.samples[other] = .init(remaining: 100, resetAt: boundary.addingTimeInterval(duration),
                                              key: "peer", startsAt: boundary)
                s.current = left
                model.receive([single(first, at: 0, target: .miniMaxGeneral, data: left)], destination: "same-fixture")
                await model.drain()
                s.current = right
                model.receive([single(other, at: delay, target: .miniMaxGeneral, data: right)], destination: "same-fixture")
                await model.drain()
                let count = await s.stub.requests.count
                print("real successor \(first) +\(delay) calls=\(count) sends=\(s.second.count)")
                XCTAssertEqual(count, delay == 60 ? 1 : 2)
                XCTAssertEqual(s.second.count, count)
            }
        }
    }

    func testReversedChannelCompletionPairsOnlyWithAlignedPeriodEvidence() async {
        for delay: Double in [60, 61] {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            s.current = reading(delay: delay)
            let first = model.bind(single(.fiveHour, at: 0))
            let second = model.bind(single(.weekly, at: delay))
            model.receive([second], destination: "same-fixture")
            await model.drain()
            model.receive([first], destination: "same-fixture")
            await model.drain()
            let calls = await s.stub.requests.count
            XCTAssertEqual(calls, delay == 60 ? 1 : 2)
            XCTAssertEqual(s.second.count, calls)
        }
    }

    func testMissingUnselectedUnrelatedPeerDoesNotAddAQuery() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        model.preferences[.openAICodex].windows = [.fiveHour]
        s.current = reading(week: false)
        s.replies = [reading(delay: 2, week: false)]
        model.receive([single(.fiveHour, at: 0, data: s.current)], destination: "same-fixture")
        await model.drain()
        XCTAssertEqual(s.checks, 1)
        XCTAssertEqual(s.second.count, 1)
    }

    func testOldWeekBecomingUsedOrFirstVisibleIsNotANewBoundary() {
        for wasVisible in [false, true] {
            var before = reading(), fresh = reading(delay: 5)
            let old = date.addingTimeInterval(3 * 86400)
            before.samples[.weekly] = .init(remaining: 100, resetAt: wasVisible ? old : nil, key: "7")
            fresh.samples[.weekly] = .init(remaining: 99, resetAt: old, key: "7")
            let event = single(.fiveHour, at: 0, data: before)
            XCTAssertFalse(event.summary(fresh).contains("周重置"))
            XCTAssertTrue(event.summary(reading(delay: 5)).contains("周重置"))
        }
    }

    func testCompatibleExternalSwitchIsUnobservableAndOnlyRelatedMissingWindowRevokes() async {
        for target in ResetAutoWakeupTarget.allCases {
            for interruption in ["indistinguishable", "other", "selected"] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make(), gate = TestClock()
                enable(model, target: target)
                s.current = reading()
                model.grants.observe(s.current, for: target, recheck: false)
                await gate.blockNextReading()
                await s.stub.suspendReply(gate)
                model.receive([single(.weekly, at: 0, target: target)], destination: "same-fixture")
                await gate.waitUntilReadingIsBlocked()
                var transient = reading(delay: 1)
                if interruption != "indistinguishable" {
                    transient.samples[interruption == "selected" ? .weekly : .fiveHour] = nil
                }
                model.grants.observe(transient, for: target, recheck: false)
                s.current = reading(delay: 2)
                model.grants.observe(s.current, for: target, recheck: false)
                s.replies = [reading(delay: 3)]
                await gate.resumeReading()
                await model.drain()
                model.receive([single(.weekly, at: 2, target: target)], destination: "same-fixture")
                await model.drain()
                let calls = await s.stub.requests.count, expected = interruption == "selected" ? 0 : 1
                print("continuity \(target) \(interruption) calls=\(calls) checks=\(s.checks) sends=\(s.second.count)")
                XCTAssertEqual(calls, 1)
                XCTAssertEqual(s.checks, expected)
                XCTAssertEqual(s.second.count, expected)
            }
        }
    }

    func testLossAndRestorationBeforeReplyRevokesOnlyTheOldWork() async {
        for target in ResetAutoWakeupTarget.allCases {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make(), gate = TestClock()
            enable(model, target: target)
            s.current = reading()
            model.grants.observe(s.current, for: target, recheck: false)
            await gate.blockNextReading()
            await s.stub.suspendReply(gate)
            model.receive([single(.weekly, at: 0, target: target)], destination: "same-fixture")
            await gate.waitUntilReadingIsBlocked()
            model.grants.observe(nil, for: target, recheck: false)
            s.current = reading(delay: 5)
            model.grants.observe(s.current, for: target, recheck: false)
            await gate.resumeReading()
            await model.drain()
            XCTAssertTrue(model.history.isEmpty)
            XCTAssertTrue(s.second.isEmpty)
            XCTAssertEqual(s.checks, 0)
            let later = single(.weekly, at: 5, cycle: "independent", target: target)
            model.receive([later], destination: "same-fixture")
            await model.drain()
            let calls = await s.stub.requests.count
            print("restoration \(target) calls=\(calls) checks=\(s.checks) sends=\(s.second.count)")
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(s.checks, 1)
            XCTAssertEqual(s.second.count, 1)
        }
    }

    func testUnconfirmedAccountChangeDoesNotUnlockTheSameWindowOnRestart() async {
        for target in [ResetAutoWakeupTarget.openAICodex, .miniMaxGeneral] {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model, target: target)
            s.current = reading()
            model.receive([single(.weekly, at: 0, target: target)], destination: "same-fixture")
            await model.drain()
            model.invalidate(target == .openAICodex ? .openAI : .miniMax)
            model.invalidate()
            let restarted = s.make()
            s.current = reading(delay: 5)
            restarted.receive([single(.weekly, at: 5, target: target)], destination: "same-fixture")
            await restarted.drain()
            let calls = await s.stub.requests.count
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(s.second.count, 1)
        }
    }

    func testCustomDirectoryProofAndNegativeOverrideAcrossEfforts() async {
        let target = ResetAutoWakeupTarget.openAICodex
        for level in WakeupCatalog.levels {
            let s = Setup()
            defer { s.cleanup() }
            let json = #"{"models":[{"slug":"custom-2","visibility":"list","supported_reasoning_levels":["\#(level)"]}]}"#
            let directory = WakeupCatalog(codex: Data(json.utf8))
            let model = s.make(catalog: { directory })
            enable(model)
            model.preferences[target].choose("custom-2", for: target, in: directory)
            model.preferences[target].effort = level
            s.current = reading()
            model.receive([single(.weekly, at: 0)], destination: nil)
            await model.drain()
            let calls = await s.stub.requests
            XCTAssertEqual(calls.map(\.effort), [level])
            let denied = s.make(catalog: {
                .init(codex: Data(#"{"models":[{"slug":"custom-2","visibility":"hide","supported_reasoning_levels":["low"]}]}"#.utf8))
            })
            denied.test(target)
            await denied.drain()
            let final = await s.stub.requests.count
            XCTAssertEqual(final, 1)
            XCTAssertFalse(denied.canInvokeAutomatically(target))
            XCTAssertEqual(denied.preferences[target].effort, level)
        }
    }

    func testMissingCatalogCannotRewriteSavedCustomEffort() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        model.preferences[.openAICodex].choose("custom-1", for: .openAICodex, in: .init())
        model.preferences[.openAICodex].effort = "xhigh"
        let original = model.preferences
        await model.refreshCatalog(force: true)
        XCTAssertEqual(model.preferences, original)
        XCTAssertEqual(s.make().preferences, original)
    }

    func testMissingCurrentOrRevokedThenRestoredGrantDoesNotSpend() async {
        for revoke in [false, true] {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            s.current = revoke ? reading() : nil
            model.receive([trigger(reading())], destination: "same-fixture")
            if revoke {
                model.preferences.enabled = false
                model.preferences.enabled = true
            }
            await model.drain()
            let calls = await s.stub.requests.count
            print("revocation=\(revoke) calls=\(calls) sends=\(s.second.count)")
            XCTAssertEqual(calls, 0)
            XCTAssertTrue(s.second.isEmpty)
        }
    }

    func testAdjacentOrdinaryResetsMergeAtInclusiveLimitAfterRestart() async {
        for first in WakeupWindow.allCases {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            s.current = reading()
            await s.stub.set(.failure(.timeout))
            model.receive([.init(target: .openAICodex, reading: reading(), cycles: [first: "a"])],
                          destination: "same-fixture")
            await model.drain()
            let other: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            let next = s.make()
            s.current = reading(delay: 60)
            next.receive([.init(target: .openAICodex, reading: reading(delay: 60), cycles: [other: "b"])],
                         destination: "same-fixture")
            await next.drain()
            let calls = await s.stub.requests.count
            print("adjacent \(first) timeout at +60: calls=\(calls) sends=\(s.second.count)")
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(s.second.count, 1)
            XCTAssertEqual(next.history.first?.trigger, "全量重置")
        }
    }

    private func single(_ window: WakeupWindow, at delay: Double, cycle: String = "new",
                        target: ResetAutoWakeupTarget = .openAICodex, data: WakeupReading? = nil) -> WakeupTrigger {
        var event = WakeupTrigger(target: target, reading: data ?? reading(delay: delay), cycles: [window: cycle])
        event.arrived = date.addingTimeInterval(delay)
        return event
    }

    func testTwoOrdinaryWindowsUseFixedFirstArrivalAndNeverSendTwice() async {
        for first in WakeupWindow.allCases {
            let second: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            for delay: Double in [0, 1, 59, 60, 61, 600] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model)
                s.current = reading()
                s.replies = [reading(delay: 2), reading(delay: delay + 2)]
                let a = single(first, at: 0)
                let b = single(second, at: delay)
                if delay == 59 { await s.stub.set(.failure(.nonzero)) }
                model.receive([a], destination: "same-fixture")
                if delay > 0 { await model.drain() }
                s.current = b.reading
                model.receive([b], destination: "same-fixture")
                await model.drain()
                let restored = s.make()
                s.current = reading(delay: 130)
                restored.receive([single(second, at: 130)], destination: "same-fixture")
                await restored.drain()
                let calls = await s.stub.requests.count
                print("pair \(first) +\(delay) calls=\(calls) second=\(s.second.count) checks=\(s.checks)")
                XCTAssertEqual(calls, delay > 60 ? 2 : 1)
                XCTAssertEqual(s.second.count, calls)
                XCTAssertEqual(s.checks, delay == 59 ? 0 : calls)
                XCTAssertEqual(restored.history.first?.trigger, delay > 60 ? second.title : "全量重置")
            }
        }
    }

    func testInFlightPairAndRevocationAcrossReply() async {
        enum Change: CaseIterable { case sibling, revoked, account, chat, missing, cache }
        for change in Change.allCases {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            s.current = reading()
            s.replies = [reading(delay: 5)]
            let gate = TestClock()
            await gate.blockNextReading()
            await s.stub.suspendReply(gate)
            model.receive([single(.weekly, at: 0)], destination: "same-fixture")
            await gate.waitUntilReadingIsBlocked()
            switch change {
            case .sibling:
                s.current = reading(delay: 1)
                model.receive([single(.fiveHour, at: 1)], destination: "same-fixture")
            case .revoked:
                model.preferences.enabled = false
                model.preferences.enabled = true
            case .account:
                model.invalidate(.openAI, newAccount: true)
                s.current = reading(delay: 1)
                model.receive([single(.weekly, at: 1)], destination: "same-fixture")
            case .chat:
                s.defaults.set("fixture-2", forKey: ProviderPreferenceKey.larkQuotaAlertChatID)
                s.defaults.removeObject(forKey: ProviderPreferenceKey.larkQuotaAlertChatID)
            case .missing: s.current = nil
            case .cache: model.invalidate()
            }
            await gate.resumeReading()
            await model.drain()
            let calls = await s.stub.requests.count
            print("reply gate \(change) calls=\(calls) second=\(s.second.count) checks=\(s.checks)")
            XCTAssertEqual(calls, change == .account ? 2 : 1)
            XCTAssertEqual(s.second.count, [.sibling, .account].contains(change) ? 1 : 0)
            XCTAssertEqual(s.checks, [.sibling, .account, .chat].contains(change) ? 1 : 0)
            if change == .sibling {
                XCTAssertEqual(model.history.first?.trigger, "全量重置")
                XCTAssertTrue(model.history.first?.anchor.contains("下次周重置") == true)
                XCTAssertTrue(model.history.first?.anchor.contains("5 小时刷新") == true)
            }
        }
    }

    func testAccountScopeChangeDuringRecheckRejectsOldResponseAndKeepsNewCycleEligible() async throws {
        func scoped(_ name: String, _ delay: Double) -> WakeupReading {
            .init(at: date.addingTimeInterval(delay), samples: reading().samples,
                  source: .init(providerID: .openAI, adapterID: "fixture", executableIdentity: "fake",
                                cliVersion: "1", schemaVersion: "1", contractVersion: "1", sessionScope: name))
        }
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = scoped("opaque-A", 0)
        s.replies = [scoped("opaque-B", 1)]
        model.receive([single(.weekly, at: 0, data: s.current)], destination: "same-fixture")
        await model.drain()
        XCTAssertTrue(s.second.isEmpty)
        XCTAssertTrue(model.history.isEmpty)
        s.current = scoped("opaque-B", 1)
        s.replies = [scoped("opaque-B", 3)]
        model.receive([single(.weekly, at: 1, data: s.current)], destination: "same-fixture")
        await model.drain()
        let calls = await s.stub.requests.count
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(s.second.count, 1)
        XCTAssertFalse(try String(contentsOf: s.file, encoding: .utf8).contains("opaque-"))
    }

    func testSkipDifferentTargetAndNewPeriodAreNotSpentAsOnePair() async {
        for scenario in ["skip", "target", "period"] {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            enable(model, target: .miniMaxGeneral)
            s.current = reading(left: scenario == "skip" ? 99 : 100)
            model.receive([single(.weekly, at: 0)], destination: "same-fixture")
            await model.drain()
            var next = reading(delay: 20)
            if scenario == "period" {
                next.samples[.weekly] = .init(remaining: 100, resetAt: date.addingTimeInterval(1_209_600), key: "7")
            }
            s.current = next
            let target: ResetAutoWakeupTarget = scenario == "target" ? .miniMaxGeneral : .openAICodex
            model.receive([single(.fiveHour, at: 20, target: target, data: next)], destination: "same-fixture")
            await model.drain()
            let calls = await s.stub.requests.count
            print("independent \(scenario) calls=\(calls) second=\(s.second.count)")
            XCTAssertEqual(calls, scenario == "skip" ? 1 : 2)
            XCTAssertEqual(s.second.count, calls)
            XCTAssertEqual(model.history.count, 2)
            XCTAssertEqual(model.history.last?.state, scenario == "skip" ? .skipped : .replied)
        }
    }

    func testCustomCodexRequiresProofForExactEffortBeforeAutomaticUse() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        model.preferences[.openAICodex].choose("custom-1", for: .openAICodex, in: .init())
        model.preferences[.openAICodex].effort = "xhigh"
        s.current = reading()
        model.receive([trigger(reading())], destination: nil)
        await model.drain()
        let blocked = await s.stub.requests.count
        XCTAssertEqual(blocked, 0)
        XCTAssertFalse(model.canInvokeAutomatically(.openAICodex))
        model.test(.openAICodex)
        await model.drain()
        XCTAssertTrue(model.canInvokeAutomatically(.openAICodex))
        model.receive([trigger(reading(), "next")], destination: nil)
        await model.drain()
        let calls = await s.stub.requests
        XCTAssertEqual(calls.map(\.model), ["custom-1", "custom-1"])
        XCTAssertEqual(calls.map(\.effort), ["xhigh", "xhigh"])
        XCTAssertTrue(s.second.isEmpty)
        model.preferences[.openAICodex].effort = "high"
        XCTAssertFalse(model.canInvokeAutomatically(.openAICodex))
    }

    func testDefaultsCorruptionPromptWindowAndTimeoutRoundTrip() throws {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        XCTAssertFalse(model.preferences.enabled)
        XCTAssertEqual(model.preferences.prompt, "不要思考直接回复 ok。")
        XCTAssertEqual(model.preferences.timeout.rawValue, 30)
        XCTAssertEqual(WakeupPreferences.Timeout.allCases.map(\.rawValue), [30, 45, 60])
        XCTAssertEqual(SettingsPage.allCases.map(\.title), ["通用与额度", "自动唤醒", "网络"])
        XCTAssertEqual(
            ResetAutoWakeupTarget.allCases.map(\.defaultModel),
            ["gpt-6-luna", "MiniMax-M3.1-Flash", "gemini-4-carbon", "claude-sonnet-5-5"])
        for target in ResetAutoWakeupTarget.allCases { XCTAssertTrue(model.preferences[target].windows.isEmpty) }
        model.preferences.enabled = true
        model.preferences.timeout = .sixty
        model.preferences.prompt = " \n "
        model.preferences[.miniMaxGeneral].windows = [.weekly]
        model.preferences[.antigravityGemini].windows = [.fiveHour]
        let read = WakeupPreferences.load(try XCTUnwrap(UserDefaults(suiteName: s.suite)))
        XCTAssertEqual(read.prompt, WakeupPreferences.defaultPrompt)
        XCTAssertEqual(read.timeout, .sixty)
        XCTAssertEqual(read[.miniMaxGeneral].windows, [.weekly])
        XCTAssertEqual(read[.antigravityGemini].windows, [.fiveHour])
        XCTAssertTrue(read[.antigravityClaudeGPT].windows.isEmpty)
        s.defaults.set(Data("corrupt".utf8), forKey: WakeupPreferences.key)
        XCTAssertEqual(WakeupPreferences.load(s.defaults), .init())
    }

    func testCodexPresetRecheckReadsOnlyLocalCacheAndRetainsAgyDirectory() async {
        let s = Setup()
        defer { s.cleanup() }
        let stub = s.stub
        let model = WakeupCoordinator(
            defaults: s.defaults, ledgerURL: s.file, runners: [.openAICodex: stub],
            load: { await stub.directory() }, codexOnly: { await stub.localCatalog() },
            current: { [self] _ in reading() },
            refresh: { _ in nil }, notify: { _, _ in .unsent }, now: { [date] in date }, pause: { _ in })
        await model.refreshCatalog()
        XCTAssertTrue(model.catalog.usesCodexPresets)
        enable(model)
        model.receive([trigger(reading())], destination: nil)
        await model.drain()
        XCTAssertEqual(model.preferences[.openAICodex].effort, "low")
        XCTAssertFalse(model.canInvokeAutomatically(.openAICodex))
        XCTAssertEqual(model.history.first?.state, .failed)
        model.preferences[.openAICodex].effort = "high"
        model.test(.openAICodex)
        await model.drain()
        let efforts = await stub.requests.map(\.effort)
        let local = await stub.localReads
        let full = await stub.directoryReads
        XCTAssertEqual(local, 2)
        XCTAssertEqual(full, 1)
        XCTAssertEqual(efforts, ["high"])
        XCTAssertFalse(model.catalog.usesCodexPresets)
        XCTAssertEqual(model.catalog.models(for: .antigravityGemini), ["gemini-4-carbon"])
        XCTAssertEqual(model.catalog.models(for: .antigravityClaudeGPT), ["claude-sonnet-5-5"])
        print("offline Codex preset recovery: localReads=\(local) fullReadsIncludingInitial=\(full)")
    }

    func testUnregisteredDefaultsKeepAlertsCodexAndMiniMaxOnButAgyOffAndRespectOptOut() async {
        let s = Setup()
        defer { s.cleanup() }
        s.defaults.removePersistentDomain(forName: s.suite)
        let model = s.make()
        s.current = reading()
        for target in ResetAutoWakeupTarget.allCases {
            enable(model, target: target)
            model.receive([.init(target: target, reading: reading(), cycles: [.weekly: "first"])], destination: nil)
            await model.drain()
        }
        s.defaults.set(false, forKey: ProviderPreferenceKey.openAIEnabled)
        model.receive([trigger(reading(), "disabled")], destination: nil)
        await model.drain()
        s.defaults.set(false, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
        model.receive([.init(target: .miniMaxGeneral, reading: reading(), cycles: [.weekly: "disabled"])], destination: nil)
        await model.drain()
        let calls = await s.stub.requests.map(\.target)
        XCTAssertEqual(calls, [.openAICodex, .miniMaxGeneral])
    }

    func testTransientEmptyOrInvalidModelCannotLoseWindowsOrEffortOnReload() {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        let target = ResetAutoWakeupTarget.openAICodex
        enable(model)
        model.preferences[target].choose("gpt-6-astra", for: target, in: model.catalog)
        model.preferences[target].effort = "xhigh"
        let saved = model.preferences[target]
        for value in ["", " ", "--flag", "model with spaces", "persistent"] {
            model.preferences[target].choose(value, for: target, in: model.catalog)
            XCTAssertEqual(model.preferences[target], saved)
            var interrupted = model.preferences
            interrupted[target].model = value
            interrupted.save(s.defaults)
            XCTAssertEqual(s.make().preferences[target], saved)
        }
        model.preferences[target].choose("gpt-6-luna", for: target, in: model.catalog)
        XCTAssertEqual(s.make().preferences[target].effort, "xhigh")
        XCTAssertEqual(s.make().preferences[target].windows, [.weekly, .fiveHour])
    }

    func testNativeSettingsTabsFitProductionWidthWithoutTriggeringCLI() async {
        let s = Setup()
        defer { s.cleanup() }
        let wakeup = s.make()
        await wakeup.refreshCatalog()
        let menu = MenuPanelViewModel(snapshot: Stage3FixtureCatalog.projection())
        for page in SettingsPage.allCases {
            menu.settingsPage = page
            let view = SettingsRootView(model: menu, wakeup: wakeup, onQuit: {}).defaultAppStorage(s.defaults)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 700)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 760, accuracy: 1)
            XCTAssertGreaterThanOrEqual(host.fittingSize.height, 700)
        }
        let calls = await s.stub.requests.count
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(wakeup.history.isEmpty)
    }

    func testCatalogFiltersHiddenAndPersistentAndReconcilesEfforts() {
        let data = Data(
            #"{"models":[{"slug":"visible","visibility":"list","supported_reasoning_levels":[{"effort":"high"},{"effort":"persistent"},{"effort":"medium"}]},{"slug":"hidden","visibility":"hide","supported_reasoning_levels":["low"]},{"slug":"only","visibility":"list","supported_reasoning_levels":["persistent"]}]}"#
                .utf8)
        let list = WakeupCatalog(codex: data)
        XCTAssertEqual(list.models(for: .openAICodex), ["visible"])
        XCTAssertEqual(list.efforts(for: "visible", target: .openAICodex), ["medium", "high"])
        var choice = WakeupSelection(.openAICodex)
        choice.choose("visible", for: .openAICodex, in: list)
        XCTAssertEqual(choice.effort, "medium")
        XCTAssertNil(WakeupCatalog().nativeID(choice, for: .antigravityGemini))
        let fallback = WakeupCatalog(codex: Data("bad".utf8))
        XCTAssertTrue(fallback.usesCodexPresets)
        XCTAssertEqual(fallback.models(for: .openAICodex).first, "gpt-6-luna")
        choice.choose("custom-text-1", for: .miniMaxGeneral, in: fallback)
        XCTAssertNil(choice.effort)
        XCTAssertEqual(fallback.nativeID(choice, for: .miniMaxGeneral), "custom-text-1")
        XCTAssertFalse(WakeupCatalog.isModelID("--service-tier"))
    }

    func testUnconfiguredGroupSuggestsWithoutChangingSavedOrExplicitChoice() {
        let directory = WakeupCatalog(antigravity: "gemini-alt-high\tfirst\ngemini-alt-low\tsecond\nclaude-alt-xhigh\tthird\nclaude-alt-medium\tfourth")
        let gemini = ResetAutoWakeupTarget.antigravityGemini
        var choices = WakeupPreferences()
        let suggestion = choices.suggestedSelection(for: gemini, in: directory)
        XCTAssertEqual(suggestion?.model, "gemini-alt")
        XCTAssertEqual(suggestion?.effort, "low")
        XCTAssertEqual(choices.suggestedSelection(for: .antigravityClaudeGPT, in: directory)?.effort, "medium")
        XCTAssertEqual(choices[gemini].model, gemini.defaultModel)
        choices[gemini].windows = [.weekly]
        XCTAssertNotNil(choices.suggestedSelection(for: gemini, in: directory))
        choices[gemini].choose("gemini-selected", for: gemini, in: directory)
        XCTAssertNil(choices.suggestedSelection(for: gemini, in: directory))
        XCTAssertEqual(choices[gemini].model, "gemini-selected")
    }

    func testAgyGroupingNativeLookupExplicitFallbackAndSavedChoiceRetention() {
        let list = WakeupCatalog(
            antigravity:
                "gemini-new-high\tfirst\ngemini-new-low\tsecond\nclaude-opus-xhigh\tthird\ngpt-6-medium\tfourth\nother-low\tother\ngemini-rejected-persistent\tfifth"
        )
        XCTAssertEqual(list.models(for: .antigravityGemini), ["gemini-new"])
        XCTAssertEqual(list.models(for: .antigravityClaudeGPT), ["claude-opus", "gpt-6"])
        var choice = WakeupSelection(.antigravityGemini)
        XCTAssertNil(list.nativeID(choice, for: .antigravityGemini))
        choice.choose("gemini-new", for: .antigravityGemini, in: list)
        XCTAssertEqual(list.nativeID(choice, for: .antigravityGemini), "gemini-new-low")
        choice.choose("gpt-6", for: .antigravityClaudeGPT, in: list)
        XCTAssertEqual(list.nativeID(choice, for: .antigravityClaudeGPT), "gpt-6-medium")
        choice.choose("claude-old", for: .antigravityClaudeGPT, in: list)
        XCTAssertEqual(choice.model, "claude-old")
        XCTAssertNil(list.nativeID(choice, for: .antigravityClaudeGPT))
    }

    func testFullResetBothChannelsPrecedeOnlyOneWakeAndTwoTimeFollowup() async throws {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        let service = await s.alerts(model)
        enable(model, target: .antigravityGemini)
        let formatter = ISO8601DateFormatter()
        func snapshot(_ after: Bool) throws -> AntigravityQuotaSnapshot {
            let short = formatter.string(from: date.addingTimeInterval(after ? 18000 : 0))
            let week = formatter.string(from: date.addingTimeInterval(after ? 604800 : 0))
            return try .parse(
                """
                {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
                {"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":\(after ? 1 : 0),"reset_time":"\(short)"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":\(after ? "1" : "0.4"),"reset_time":"\(week)"}]}]}}}
                """, importedAt: date.addingTimeInterval(after ? 15 : -15))
        }
        s.current = WakeupReading(try snapshot(true), for: .antigravityGemini)
        s.replies = [WakeupReading(try snapshot(true), for: .antigravityGemini)]
        s.replies[0] = .init(at: date.addingTimeInterval(20), samples: s.replies[0].samples)
        await service.receive(.snapshot(try snapshot(false)))
        await service.receive(.snapshot(try snapshot(true)))
        await service.receive(.snapshot(try snapshot(true)))
        await model.drain()
        let first = await s.stub.firstDelivered
        let reserved = await s.stub.reserved
        let requests = await s.stub.requests
        XCTAssertTrue(first)
        XCTAssertTrue(reserved)
        XCTAssertEqual(requests.map(\.model), ["gemini-4-carbon-low"])
        XCTAssertEqual(model.history.first?.trigger, "全量重置")
        XCTAssertEqual(model.history.first?.delivery, .accepted)
        XCTAssertEqual(s.checks, 1)
        XCTAssertEqual(s.second.count, 1)
        let lines = try XCTUnwrap(s.second.first?.bodyLines)
        XCTAssertEqual(lines.first, "模型 gemini-4-carbon（low）已回复：ok")
        XCTAssertTrue(lines.last!.contains("5 小时刷新"))
        XCTAssertTrue(lines.last!.contains("下次周重置"))
        let waits = await s.stub.pauses
        XCTAssertEqual(waits, [.seconds(2)])
        print(
            "offline replay system + lark -> reserved -> stub CLI x\(requests.count) -> fixture recheck x\(s.checks) -> lark x\(s.second.count)"
        )
    }

    func testCodexFiveHourInheritsExistingBoundaryEvenWhenPriorAllowanceRemains() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        let service = await s.alerts(model)
        enable(model)
        model.preferences[.openAICodex].windows = [.fiveHour]
        for after in [false, true] {
            let data = QuotaAlertFixture.openAIWeeklyQuotaData(
                remainingPercent: after ? 100 : 28,
                fetchedAt: date.addingTimeInterval(after ? 5 : -5), resetAt: date.addingTimeInterval(after ? 18000 : 0),
                windowKind: .shortCycle, duration: 18000)
            s.current = WakeupReading(data, for: .openAICodex)
            await service.receive(QuotaAlertFixture.projection(lastGood: data))
        }
        await model.drain()
        XCTAssertEqual(model.history.map(\.trigger), ["五小时重置"])
        let calls = await s.stub.requests.count
        XCTAssertEqual(calls, 1)
    }

    func testOffUnselectedDisabledAndSparkCannotSpend() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        let event = trigger(reading())
        model.receive([event], destination: nil)
        model.preferences.enabled = true
        model.receive([event], destination: nil)
        enable(model)
        s.defaults.set(false, forKey: ProviderPreferenceKey.openAIEnabled)
        model.receive([event], destination: nil)
        let data = QuotaAlertFixture.openAIWeeklyQuotaData(
            remainingPercent: 100, fetchedAt: date, resetAt: nil, productID: "codex-spark")
        XCTAssertTrue(WakeupReading(data, for: .openAICodex).samples.isEmpty)
        await model.drain()
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.file.path))
    }

    func testMixedFullResetOnlySelectedWindowCanSpendButBothTimesCanBeReported() async {
        for window in WakeupWindow.allCases {
            let s = Setup()
            defer { s.cleanup() }
            let model = s.make()
            enable(model)
            model.preferences[.openAICodex].windows = [window]
            var mixed = reading()
            mixed.samples[window] = reading(left: 98).samples[window]
            s.current = mixed
            model.receive([trigger(mixed)], destination: "same-fixture")
            await model.drain()
            let count = await s.stub.requests.count
            XCTAssertEqual(count, 0, window.rawValue)
            XCTAssertEqual(model.history.map(\.state), [.skipped])
            XCTAssertTrue(s.second.isEmpty)
            XCTAssertEqual(s.checks, 0)

            var reverse = reading(left: 99)
            reverse.samples[window] = reading().samples[window]
            s.replies = [reading(left: 98, delay: 4)]
            s.current = reverse
            model.receive([trigger(reverse, "B")], destination: "same-fixture")
            await model.drain()
            let total = await s.stub.requests.count
            XCTAssertEqual(total, 1)
            XCTAssertEqual(s.checks, 1)
            XCTAssertEqual(s.second.count, 1)
            XCTAssertEqual(model.history.first?.trigger, "全量重置")
            XCTAssertTrue(s.second.last?.bodyLines.last?.contains("5 小时刷新") == true)
            XCTAssertTrue(s.second.last?.bodyLines.last?.contains("下次周重置") == true)
        }
    }

    func testAllActuallyUsedSkipsNoFollowupAndDedupeSurvivesRestart() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        s.current = reading(left: Decimal(string: "99.999")!, delay: 1)
        let event = trigger(reading())
        model.receive([event, event], destination: "same-fixture")
        await model.drain()
        s.current = reading()
        let restarted = s.make()
        restarted.receive([event], destination: "same-fixture")
        await restarted.drain()
        XCTAssertEqual(restarted.history.map(\.state), [.skipped])
        XCTAssertTrue(s.second.isEmpty)
        let count = await s.stub.requests.count
        XCTAssertEqual(count, 0)
    }

    func testMissingTimeEvenWhenUsedRechecksAtMostTwiceAndNoStaleSubstitution() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        s.current = reading(left: 95, five: false)
        s.replies = [reading(left: 94, delay: 1, five: false), reading(left: 94, delay: 4, five: false)]
        model.receive([trigger(reading(left: 95, five: false))], destination: nil)
        await model.drain()
        XCTAssertEqual(s.checks, 2)
        XCTAssertEqual(model.history.first?.delivery, .unavailable)
        XCTAssertTrue(model.history.first!.anchor.contains("暂未返回时间"))
        let waits = await s.stub.pauses
        XCTAssertEqual(waits, [.seconds(2), .seconds(3)])
    }

    func testWeeklyResetAlsoReportsSiblingNewlyAnchoredAfterSecondCheck() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        let event = WakeupTrigger(target: .openAICodex, reading: reading(five: false), cycles: [.weekly: "wk"])
        s.replies = [reading(delay: 1, five: false), reading(left: 99, delay: 4)]
        model.receive([event], destination: "same-fixture")
        await model.drain()
        XCTAssertEqual(s.checks, 2)
        XCTAssertTrue(model.history.first!.anchor.contains("5 小时刷新"))
        XCTAssertTrue(model.history.first!.anchor.contains("下次周重置"))
    }

    func testTimeoutAndNonzeroAreDiagnosedWithoutRetryAndFirstNotificationSurvives() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        let service = await s.alerts(model)
        await s.stub.set(.failure(.timeout))
        for after in [false, true] {
            let data = QuotaAlertFixture.openAIWeeklyQuotaData(
                remainingPercent: after ? 100 : 32,
                fetchedAt: date.addingTimeInterval(after ? 5 : -5), resetAt: date.addingTimeInterval(after ? 604800 : 0)
            )
            s.current = WakeupReading(data, for: .openAICodex)
            await service.receive(QuotaAlertFixture.projection(lastGood: data))
        }
        await model.drain()
        let first = await s.stub.firstDelivered
        XCTAssertTrue(first)
        await s.stub.set(.failure(.nonzero))
        s.current = reading()
        let event = trigger(reading(), "second")
        model.receive([event, event], destination: "same-fixture")
        await model.drain()
        XCTAssertEqual(s.checks, 0)
        XCTAssertEqual(s.second.map(\.title), Array(repeating: "Codex 自动唤醒失败", count: 2))
        print("failure notices checks=\(s.checks) bodies=\(s.second.map(\.bodyLines))")
        XCTAssertTrue(s.second.allSatisfy { $0.bodyLines[0].contains("未能确认刷新时间")
            && $0.bodyLines[0].contains("可在设置中手动处理，测试唤醒实际调用模型才可能消耗额度") })
        XCTAssertEqual(model.diagnostics.map(\.failure), [.nonzero, .timeout])
        let count = await s.stub.requests.count
        XCTAssertEqual(count, 2)
    }

    func testFailuresRespectRevocationAndManualValidation() async {
        for failure in [WakeupFailure.timeout, .nonzero, .empty] {
            for revoke in [true, false] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model)
                s.current = reading()
                let gate = TestClock()
                await gate.blockNextReading()
                await s.stub.suspendReply(gate)
                await s.stub.set(.failure(failure))
                model.receive([single(.weekly, at: 0)], destination: "fixture")
                await gate.waitUntilReadingIsBlocked()
                if revoke { model.preferences.enabled = false }
                else { s.defaults.set("changed", forKey: ProviderPreferenceKey.larkQuotaAlertChatID) }
                await gate.resumeReading()
                await model.drain()
                model.preferences[.openAICodex].model = ""
                model.test(.openAICodex)
                await model.drain()
                let count = await s.stub.requests.count
                let message = model.feedback[.openAICodex] ?? ""
                print("failure gate \(failure) revoke=\(revoke) runs=\(count) checks=\(s.checks) sends=\(s.second.count) manual=\(message)")
                XCTAssertEqual(count, 1)
                XCTAssertEqual(s.checks, 0)
                XCTAssertTrue(s.second.isEmpty)
                XCTAssertTrue(message.contains(WakeupFailure.model.rawValue))
                XCTAssertFalse(message.contains("消耗"))
            }
        }
    }

    func testRecheckActivatingSiblingNeverStartsAnotherSpend() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        let event = WakeupTrigger(target: .openAICodex, reading: reading(), cycles: [.weekly: "wk"])
        let simultaneous = reading(delay: 2)
        s.replies = [simultaneous]
        let sibling = WakeupTrigger(target: .openAICodex, reading: simultaneous, cycles: [.fiveHour: "hours"])
        model.receive([event, sibling], destination: "same-fixture")
        await model.drain()
        let count = await s.stub.requests.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(s.checks, 1)
        XCTAssertTrue(model.history[0].anchor.contains("5 小时刷新"))
        XCTAssertEqual(s.second.count, 1)
    }

    func testSingleWeeklyResetDoesNotClaimAnUnrelatedExistingShortPeriod() {
        let active = WakeupReading(
            at: date.addingTimeInterval(3),
            samples: [
                .fiveHour: .init(remaining: 20, resetAt: date.addingTimeInterval(600), key: "5"),
                .weekly: .init(remaining: 99, resetAt: date.addingTimeInterval(604800), key: "7"),
            ])
        let event = WakeupTrigger(target: .openAICodex, reading: reading(left: 20), cycles: [.weekly: "wk"])
        XCTAssertFalse(event.summary(active).contains("5 小时"))
        XCTAssertTrue(event.summary(active).contains("下次周重置"))
    }

    func testCorruptLedgerIsFailClosed() async throws {
        let s = Setup()
        defer { s.cleanup() }
        try FileManager.default.createDirectory(at: s.directory, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: s.file)
        let model = s.make()
        enable(model)
        s.current = reading()
        model.receive([trigger(reading())], destination: nil)
        await model.drain()
        let count = await s.stub.requests.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(model.diagnostics.first?.failure, .storage)
    }

    func testManualIsExplicitSingleFlightNoAutomaticDeliveryAndBoundedHistory() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        model.test(.miniMaxGeneral)
        model.test(.miniMaxGeneral)
        await model.drain()
        let count = await s.stub.requests.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(model.history.first?.trigger, "手动测试")
        XCTAssertEqual(model.history.first?.delivery, .unsent)
        XCTAssertNotNil(model.feedback[.miniMaxGeneral])
        XCTAssertEqual(s.checks, 0)
        enable(model)
        s.current = reading()
        for cycle in 0..<23 { model.receive([trigger(reading(), String(cycle))], destination: nil) }
        await model.drain()
        XCTAssertEqual(s.make().history.count, 20)
        XCTAssertTrue(s.second.isEmpty)
    }

    func testReplyRedactionAndSeparateLocalAndLarkLengths() async {
        let s = Setup()
        defer { s.cleanup() }
        let model = s.make()
        enable(model)
        s.current = reading()
        model.preferences.prompt = "private question"
        await s.stub.set(.success("private question\nsk-privatekey " + String(repeating: "答", count: 80)))
        model.receive([trigger(reading())], destination: "same-fixture")
        await model.drain()
        let summary = model.history.first!.summary
        XCTAssertEqual(summary.count, 60)
        XCTAssertFalse(summary.contains("private"))
        XCTAssertFalse(summary.contains("\n"))
        XCTAssertTrue(s.second[0].bodyLines[0].hasSuffix(summary.prefix(40)))
    }

    private actor AlertProcess: ChildProcessClient {
        let gate: TestClock
        let stage: String
        var destinations: [String] = []
        init(_ stage: String, gate: TestClock) { self.gate = gate; self.stage = stage }
        func shutdown() async {}
        func run(_ request: ChildProcessRequest) async -> Result<ChildProcessOutput, ProviderFailure> {
            await run(request, authorizedBy: nil)
        }
        func run(_ request: ChildProcessRequest, authorizedBy check: (@Sendable () async -> Bool)?) async
            -> Result<ChildProcessOutput, ProviderFailure> {
            if stage == "launch" || stage == "retry" && !destinations.isEmpty { _ = await gate.reading() }
            if let check, !(await check()) {
                return .failure(.init(code: .cancelled, retryClass: .never, userMessageKey: "cancelled",
                                      diagnosticCode: "process.cancelled", recovery: nil))
            }
            destinations.append(request.arguments[request.arguments.firstIndex(of: "--chat-id")! + 1])
            if stage == "rejection", destinations.count == 1 { _ = await gate.reading() }
            let result = stage == "ambiguous" ? "" : destinations.count == 1 ? #"{"ok":false}"# : #"{"ok":true}"#
            return .success(.init(termination: .exited(code: 0), standardOutput: Data(result.utf8), redactedStandardError: Data()))
        }
    }

    func testFirstAlertBindsDestinationThroughLaunchAndRetryIndependentlyOfAutomaticChoice() async throws {
        for (stage, change, expected) in [
            ("reload", "switch", 0), ("launch", "switch", 0), ("launch", "restore", 0),
            ("launch", "alerts", 0), ("rejection", "restore", 1), ("retry", "alerts", 1),
            ("retry", "switch", 1), ("launch", "automatic", 2), ("launch", "none", 2),
            ("ambiguous", "none", 1), ("missing", "none", 0), ("queued", "late", 0),
            ("queued", "restore", 0), ("queued", "alerts", 0), ("queued", "automatic", 2)
        ] {
            let s = Setup(), gate = TestClock(), store = FakeQuotaAlertMarkerStore()
            defer { s.cleanup() }
            let key = ProviderPreferenceKey.larkQuotaAlertChatID, suite = s.suite
            if stage != "missing" && change != "late" { s.defaults.set("oc_first", forKey: key) }
            let client = AlertProcess(stage, gate: gate)
            let notifier = LarkCLIQuotaAlertNotifier(processClient: client, executableURL: URL(fileURLWithPath: "/fake"),
                baseEnvironment: [:], chatIDProvider: {
                    let defaults = UserDefaults(suiteName: suite)!
                    if stage == "reload" { defaults.set("oc_second", forKey: key) }
                    return defaults.string(forKey: key)
                })
            let service = QuotaAlertService(channels: [.init(id: "system", notifier: s.stub.system),
                .init(id: "lark", notifier: notifier)], markerStore: store,
                isAlertsEnabled: { UserDefaults(suiteName: suite)!.bool(forKey: ProviderPreferenceKey.quotaAlertsEnabled) })
            let model = WakeupCoordinator(defaults: s.defaults, ledgerURL: s.file, runners: [.openAICodex: s.stub],
                load: { Self.verified }, codexOnly: { Self.verified }, current: { _ in s.current },
                refresh: { _ in s.checks += 1; return s.current },
                notify: { p, destination in XCTAssertEqual(destination, "oc_first"); s.second.append(p); return .accepted },
                now: { Date(timeIntervalSince1970: 1_800_000_000) }, pause: { _ in })
            enable(model)
            await service.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                       destination: { UserDefaults(suiteName: suite)!.string(forKey: key) })
            var feed = await service.makeFeed()
            let seed = QuotaAlertFixture.openAIWeeklyQuotaData(remainingPercent: 37, fetchedAt: date.addingTimeInterval(-2), resetAt: date)
            let fresh = QuotaAlertFixture.openAIWeeklyQuotaData(remainingPercent: 100, fetchedAt: date, resetAt: date.addingTimeInterval(604800))
            s.current = .init(fresh, for: .openAICodex)
            _ = await feed.submit(.provider(QuotaAlertFixture.projection(lastGood: seed))).value
            let blocks = ["launch", "retry", "rejection", "queued"].contains(stage)
            if blocks { await gate.blockNextReading() }
            if stage == "queued" {
                feed.pending = Task { _ = await gate.reading(); return true }
            }
            let submitted = feed.submit(.provider(QuotaAlertFixture.projection(lastGood: fresh)))
            if blocks {
                await gate.waitUntilReadingIsBlocked()
                switch change {
                case "switch", "late": s.defaults.set("oc_second", forKey: key)
                case "restore": s.defaults.set("oc_second", forKey: key); s.defaults.set("oc_first", forKey: key)
                case "alerts":
                    s.defaults.set(false, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
                    s.defaults.set(true, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
                case "automatic": model.preferences.enabled = false; model.preferences.enabled = true
                default: break
                }
                await gate.resumeReading()
            }
            _ = await submitted.value
            await service.drainDeliveries()
            await model.drain()
            let targets = await client.destinations, system = await s.stub.system.payloads.count
            let calls = await s.stub.requests.count
            let receipt = QuotaAlertReceipt.history(in: await store.stored).first?.channels["lark"]
            let state = stage == "ambiguous" ? "结果未确认" : stage == "missing" || change == "late" ? "未配置"
                : expected == 0 ? "未发送" : expected == 1 ? "发送失败" : "已接受"
            print("alert \(stage) \(change) targets=\(targets) system=\(system) attempts=\(String(describing: receipt?.attempts)) state=\(receipt?.state.rawValue ?? "-") calls=\(calls) checks=\(s.checks) follow=\(s.second.count)")
            XCTAssertEqual(targets, Array(repeating: "oc_first", count: expected))
            XCTAssertEqual(system, 1)
            XCTAssertEqual(receipt?.attempts, expected)
            XCTAssertEqual(receipt?.state.rawValue, state)
            XCTAssertEqual(calls, change == "none" || stage == "missing" ? 1 : 0)
            XCTAssertEqual(s.checks, calls)
            XCTAssertEqual(s.second.count, stage == "missing" ? 0 : calls)
        }
    }

    func testRecheckBudgetUsesCurrentSiblingEvidenceInEitherDirection() async {
        for first in WakeupWindow.allCases {
            let peer: WakeupWindow = first == .weekly ? .fiveHour : .weekly
            for mode in ["unknown", "found", "old", "prior", "invalid", "absent", "firstFound", "unselected", "bothMissing"] {
                let s = Setup()
                defer { s.cleanup() }
                let model = s.make()
                enable(model)
                if mode == "unselected" { model.preferences[.openAICodex].windows = [first] }
                func value(_ dt: Double) -> WakeupReading {
                    var read = reading(delay: dt)
                    let old = mode == "old" || mode == "prior" && dt == 0
                    if mode != "firstFound" || dt == 0, mode != "found" || dt < 5 {
                        read.samples[peer] = .init(remaining: mode == "invalid" && dt > 0 ? nil : 100,
                            resetAt: nil, key: peer == .weekly ? "7" : "5", startsAt: old ? date.addingTimeInterval(-600) : nil)
                    }
                    if mode == "absent", dt > 0 { read.samples[peer] = nil }
                    if mode == "bothMissing" { read.samples[first] = .init(remaining: 100, resetAt: nil, key: "trigger") }
                    return read
                }
                s.current = value(0)
                s.replies = [value(2), value(5)]
                model.receive([single(first, at: 0, data: s.current)], destination: "same-fixture")
                await model.drain()
                let count = await s.stub.requests.count, waits = await s.stub.pauses
                let anchor = model.history.first?.anchor ?? ""
                let extra = ["found", "unknown", "bothMissing"].contains(mode)
                print("budget \(first) \(mode) calls=\(count) waits=\(waits) reads=\(s.checks) reports=\(s.second.count) \(anchor)")
                XCTAssertEqual(s.checks, extra ? 2 : 1)
                XCTAssertEqual(waits, extra ? [.seconds(2), .seconds(3)] : [.seconds(2)])
                XCTAssertEqual(count, 1)
                XCTAssertEqual(s.second.count, 1)
                XCTAssertEqual(anchor.contains("5 小时") && anchor.contains("周重置"), mode == "found" || mode == "firstFound")
            }
        }
    }

    func testMissingPeriodCannotProveFullResetOrFundAnExtraCall() async {
        for first in WakeupWindow.allCases {
            let s = Setup()
            defer { s.cleanup() }
            var sample = reading()
            sample.samples[first]?.startsAt = date
            s.current = sample
            s.replies = [.init(at: date.addingTimeInterval(2), samples: sample.samples)]
            let model = s.make()
            enable(model, target: .miniMaxGeneral)
            let event = WakeupTrigger(target: .miniMaxGeneral, reading: sample, cycles: [.weekly: "w", .fiveHour: "f"])
            model.receive([event], destination: "same-fixture")
            await model.drain()
            let next = s.make()
            next.receive([event], destination: "same-fixture")
            await next.drain()
            let calls = await s.stub.requests.count
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(s.checks, 1)
            XCTAssertEqual(s.second.count, 1)
            print("incomplete boundary known=\(first) calls=\(calls) reads=\(s.checks) sends=\(s.second.count) result=\(model.history.first?.anchor ?? "-")")
            XCTAssertNotEqual(model.history.first?.trigger, "全量重置")
            XCTAssertFalse(model.history.first?.anchor.contains(" · ") ?? true)
        }
    }

    func testWindowOnlySuggestionSurvivesRestartWithoutReplacingLegacyOrExplicitChoices() throws {
        let directory = WakeupCatalog(antigravity: "gemini-alt-high\tfirst\ngemini-alt-low\tsecond\nclaude-alt-medium\tthird")
        for target in [ResetAutoWakeupTarget.antigravityGemini, .antigravityClaudeGPT] {
            let s = Setup()
            defer { s.cleanup() }
            var preferences = WakeupPreferences()
            XCTAssertNotNil(preferences.suggestedSelection(for: target, in: directory))
            preferences[target].windows = [.weekly]
            preferences[target].windows = [.fiveHour]
            let data = try JSONEncoder().encode(preferences)
            s.defaults.set(data, forKey: WakeupPreferences.key)
            var loaded = WakeupPreferences.load(s.defaults)
            XCTAssertNil(directory.nativeID(loaded[target], for: target))
            XCTAssertNil(loaded.suggestedSelection(for: target, in: .init()))
            let restored = WakeupCatalog(antigravity: "gemini-4-carbon-low\tFirst\nclaude-sonnet-5-5-low\tSecond")
            XCTAssertNil(loaded.suggestedSelection(for: target, in: restored))
            XCTAssertNotNil(restored.nativeID(loaded[target], for: target))
            let proposed = loaded.suggestedSelection(for: target, in: directory)
            XCTAssertEqual(proposed?.effort, target == .antigravityGemini ? "low" : "medium")
            XCTAssertEqual(proposed?.windows, [.fiveHour])
            if let proposed { loaded[target] = proposed }
            loaded.save(s.defaults)
            let accepted = WakeupPreferences.load(s.defaults)[target]
            XCTAssertEqual(accepted.windows, [.fiveHour])
            XCTAssertEqual(accepted.model, proposed?.model)
            XCTAssertNotNil(directory.nativeID(accepted, for: target))
            preferences[target].choose(target.defaultModel, for: target, in: directory)
            XCTAssertNil(preferences.suggestedSelection(for: target, in: directory))
            let legacy = #"{"enabled":true,"prompt":"ok","timeout":30,"choices":{"\#(target.rawValue)":{"windows":["weekly"],"model":"\#(target.defaultModel)","effort":"low","selectedByUser":false}}}"#
            s.defaults.set(Data(legacy.utf8), forKey: WakeupPreferences.key)
            let original = WakeupPreferences.load(s.defaults)
            XCTAssertEqual(original[target].windows, [.weekly])
            XCTAssertNil(original.suggestedSelection(for: target, in: directory))
        }
    }
}
