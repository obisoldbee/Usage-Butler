import Combine
import Foundation
@testable import UsageButlerCore
import UsageButlerDomain
import XCTest
@testable import UsageButlerInfrastructure
@testable import UsageButlerProviders

final class OpenAIProviderAdapterTests: XCTestCase {
    func testAdapterSuccessUsesInjectedReaderAndKeepsDiagnosticsSafe() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_786_300_000)
        let secret = "TOP-SECRET-/Users/private/account@example.invalid"
        let source = ProviderSourceIdentity(
            providerID: .openAI,
            adapterID: secret,
            executableIdentity: secret,
            cliVersion: "0.147.0-\(secret)",
            schemaVersion: "schema-\(secret)",
            contractVersion: "contract-\(secret)"
        )
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: source,
            accountResponses: [.success(accountJSON())],
            rateLimitResponses: [.success(fullRateLimitsJSON(codexUsed: 40, sparkUsed: 1))]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { fetchedAt })

        let result = await adapter.read(scope: .provider)
        guard case let .success(data) = result else {
            return XCTFail("Expected complete success, got \(result)")
        }
        XCTAssertEqual(data.source, source)
        XCTAssertEqual(data.products.map(\.sourceProductID), ["codex", "codex_bengalfox"])
        XCTAssertEqual(data.products.first?.metrics.first?.provenance.providerSource, source)

        let calls = await reader.calls()
        XCTAssertEqual(calls.accountReads, 1)
        XCTAssertEqual(calls.rateLimitReads, 1)
        XCTAssertEqual(calls.shutdowns, 0)

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.providerID, .openAI)
        XCTAssertEqual(diagnostic.diagnosticCode, "openai.read.success")
        XCTAssertEqual(diagnostic.safeFields["transport"], "injected_reader")
        XCTAssertEqual(diagnostic.safeFields["valid_bucket_count"], "2")
        XCTAssertEqual(diagnostic.safeFields["invalid_bucket_count"], "0")
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "success")
        let renderedSafeFields = diagnostic.safeFields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        XCTAssertFalse(renderedSafeFields.contains(secret))
        XCTAssertFalse(renderedSafeFields.localizedCaseInsensitiveContains("account@example.invalid"))
        XCTAssertFalse(diagnostic.safeFields.keys.contains("executableIdentity"))
    }

    func testMalformedSparkReturnsPartialAndCoreRetainsLastGoodSparkStale() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 8_000)
        let source = providerSource()
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: source,
            accountResponses: [.success(accountJSON()), .success(accountJSON())],
            rateLimitResponses: [
                .success(fullRateLimitsJSON(codexUsed: 40, sparkUsed: 1)),
                .success(malformedSparkJSON(codexUsed: 55))
            ]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { fetchedAt })

        let first = await adapter.read(scope: .provider)
        guard case let .success(firstData) = first else {
            return XCTFail("Expected initial complete success")
        }
        let second = await adapter.read(scope: .provider)
        guard case let .partial(patch, failure) = second else {
            return XCTFail("Expected malformed Spark to be partial, got \(second)")
        }

        XCTAssertEqual(failure.code, .schemaMismatch)
        XCTAssertEqual(failure.retryClass, .backoff)
        XCTAssertEqual(failure.recovery, .retry)
        guard case .patch = patch.productCollectionMutation else {
            return XCTFail("Malformed bucket/window data must retain failed product siblings")
        }
        XCTAssertEqual(patch.updatedProducts.map(\.sourceProductID), ["codex"])
        XCTAssertNil(patch.balances)
        XCTAssertFalse(patch.updatedProducts.contains { $0.sourceProductID == "codex_bengalfox" })

        var state = ProviderBootstrap.initialState(
            id: .openAI,
            capabilities: adapter.capabilities,
            now: fetchedAt
        )
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshSucceeded(firstData),
            now: fetchedAt
        )
        let partialAt = fetchedAt.addingTimeInterval(60)
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshPartiallySucceeded(patch, failure),
            now: partialAt
        )

        let retained = try XCTUnwrap(state.lastGood)
        XCTAssertEqual(retained.products.map(\.sourceProductID), ["codex", "codex_bengalfox"])
        XCTAssertEqual(try usedPercent(in: retained, productID: "codex"), Decimal(55))
        XCTAssertEqual(try usedPercent(in: retained, productID: "codex_bengalfox"), Decimal(1))
        XCTAssertEqual(state.presence, .unknown)
        XCTAssertEqual(state.failure, failure)
        XCTAssertEqual(state.freshness, .stale(asOf: fetchedAt, evaluatedAt: partialAt))

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "partial")
        XCTAssertEqual(diagnostic.safeFields["invalid_bucket_count"], "1")
    }

    func testRateLimitFailureRemainsTypedFailureAndDoesNotBecomeNotEntitled() async {
        let failure = ProviderFailure(
            code: .networkUnavailable,
            retryClass: .backoff,
            userMessageKey: "requires login is untrusted display text",
            diagnosticCode: "fixture.network",
            recovery: .retry
        )
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON())],
            rateLimitResponses: [.failure(failure)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { Date(timeIntervalSince1970: 1) })

        let result = await adapter.read(scope: .provider)
        XCTAssertEqual(result, .failure(failure))

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "failure_networkUnavailable")
        XCTAssertEqual(diagnostic.diagnosticCode, "openai.read.networkUnavailable")
    }

    func testRateLimitTimeoutKeepsTransportPhaseDiagnostic() async {
        let failure = ProviderFailure(
            code: .timedOut,
            retryClass: .backoff,
            userMessageKey: "provider.failure.timed_out",
            diagnosticCode: "openai.transport.rate_limits.timeout",
            recovery: .retry
        )
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON())],
            rateLimitResponses: [.failure(failure)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        let result = await adapter.read(scope: .provider)
        XCTAssertEqual(result, .failure(failure))

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "failure_timedOut")
        XCTAssertEqual(
            diagnostic.diagnosticCode,
            "openai.transport.rate_limits.timeout"
        )
    }

    func testAccountTimeoutPartialKeepsTransportPhaseDiagnostic() async {
        let failure = ProviderFailure(
            code: .timedOut,
            retryClass: .backoff,
            userMessageKey: "provider.failure.timed_out",
            diagnosticCode: "openai.transport.account.timeout",
            recovery: .retry
        )
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.failure(failure)],
            rateLimitResponses: [
                .success(fullRateLimitsJSON(codexUsed: 40, sparkUsed: 1))
            ]
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        guard case let .partial(_, returnedFailure) = await adapter.read(scope: .provider) else {
            return XCTFail("Expected successful quota with account timeout to remain partial")
        }
        XCTAssertEqual(returnedFailure, failure)

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "partial")
        XCTAssertEqual(diagnostic.diagnosticCode, "openai.transport.account.timeout")
    }

    func testMalformedAccountMetadataReturnsPartialWhileKeepingValidQuotaPatch() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(Data(#"{"account":"malformed"}"#.utf8))],
            rateLimitResponses: [.success(fullRateLimitsJSON(codexUsed: 40, sparkUsed: 1))]
        )
        let adapter = OpenAIProviderAdapter(
            reader: reader,
            now: { Date(timeIntervalSince1970: 100) }
        )

        let result = await adapter.read(scope: .provider)
        guard case let .partial(patch, failure) = result else {
            return XCTFail("Expected account metadata failure to remain partial")
        }
        XCTAssertEqual(failure.code, .schemaMismatch)
        XCTAssertEqual(failure.retryClass, .backoff)
        XCTAssertEqual(failure.recovery, .retry)
        guard case let .replaceAll(products) = patch.productCollectionMutation else {
            return XCTFail("Account-only failure must not make the quota product set partial")
        }
        XCTAssertEqual(products.map(\.sourceProductID), ["codex", "codex_bengalfox"])
        XCTAssertEqual(patch.updatedProducts.map(\.sourceProductID), ["codex", "codex_bengalfox"])
        XCTAssertTrue(patch.updatedProducts.allSatisfy { $0.state.presence == .unknown })
    }

    func testMissingOrNullResetContainerReturnsSuccessfulPatchWithoutFabricatedEntitlement() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 8_000)
        let source = providerSource()
        let missingPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 30, "windowDurationMins": 10080 }
            }
          }
        }
        """#.utf8)
        let nullPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 40, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": null
        }
        """#.utf8)
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: source,
            accountResponses: [.success(accountJSON()), .success(accountJSON())],
            rateLimitResponses: [.success(missingPayload), .success(nullPayload)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { fetchedAt })
        var state = ProviderBootstrap.initialState(
            id: .openAI,
            capabilities: adapter.capabilities,
            now: fetchedAt.addingTimeInterval(-1)
        )

        for expectedUsed in [Decimal(30), Decimal(40)] {
            guard case let .successPatch(patch) = await adapter.read(scope: .provider) else {
                return XCTFail("A missing/null reset field must be a failure-free success patch")
            }
            XCTAssertNil(patch.resetEntitlements)
            state = ProviderReducer.reduce(
                state: state,
                event: .refreshPatchSucceeded(patch),
                now: fetchedAt
            )
            let committed = try XCTUnwrap(state.lastGood)
            XCTAssertTrue(committed.resetEntitlements.isEmpty)
            XCTAssertEqual(try usedPercent(in: committed, productID: "codex"), expectedUsed)
            XCTAssertEqual(state.freshness, .fresh(asOf: fetchedAt))
            XCTAssertNil(state.failure)
        }

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "success")
        XCTAssertEqual(diagnostic.safeFields["invalid_reset_summary_count"], "0")
    }

    private final class ReadDates: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        func read() -> Date { lock.withLock { date } }
        func set(_ value: Date) { lock.withLock { date = value } }
        func next() -> Date { lock.withLock { date.addTimeInterval(30); return date } }
    }

    private actor Blocked: QuotaAlertNotifier, QuotaResetWakeupRunner {
        let gate = TestClock()
        var calls = 0
        var titles: [String] = []
        let blockReply: Bool
        let blockLaunch: Bool
        init(blockReply: Bool = false, blockLaunch: Bool = false) {
            self.blockReply = blockReply
            self.blockLaunch = blockLaunch
        }
        func prepare() async {}
        func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
            titles.append(payload.title)
            if titles.count == 1 { _ = await gate.reading() }
            return .success(())
        }
        func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure> {
            if blockLaunch { _ = await gate.reading() }
            guard await request.authorize() else { return .failure(.cancelled) }
            calls += 1
            if blockReply { _ = await gate.reading() }
            return .success("ok")
        }
    }

    private func readController(_ clock: TestClock, conflicting: Bool, quotaGate: TestClock? = nil) throws -> ProviderController {
        let dates = ReadDates()
        let account = accountJSON(requiresAuth: true)
        // The explicit account break does not issue a quota request.
        let samples = conflicting ? ["null", "null", "null"] : ["null", #"{"availableCount":0}"#, "null", #"{"availableCount":1}"#]
        let reader = FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
            accountResponses: [.success(account), .success(account),
                .success(conflicting ? accountJSON(requiresAuth: true, accountType: nil) : account),
                .success(account), .success(account), .success(account)],
            rateLimitResponses: samples.enumerated().map { index, credits in
                let used = conflicting ? 0 : 100
                let end = conflicting && index == samples.count - 1 ? 1801209600 : 1800604800
                return .success(Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":\#(used),"windowDurationMins":10080,"resetsAt":\#(end)}}},"rateLimitResetCredits":\#(credits)}"#.utf8))
            }, quotaGate: quotaGate)
        let adapter = OpenAIProviderAdapter(reader: reader, now: { dates.next() })
        return try ProviderController(initialState: ProviderBootstrap.initialState(
            id: .openAI, capabilities: adapter.capabilities, now: dates.next()), initiallyEnabled: true,
            adapter: adapter, cache: FakeProviderQuotaCache(), clock: clock, scheduler: RefreshScheduler(clock: clock),
            policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20), retryBackoff: [.seconds(30)], shutdownGrace: .seconds(2)))
    }

    @MainActor
    func testBackloggedProviderPreservesExplicitZeroThroughOmission() async throws {
        let clock = TestClock(wallTime: Date(timeIntervalSince1970: 1_800_000_000))
        let controller = try readController(clock, conflicting: false)
        let sink = Blocked(), store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "test", notifier: sink)], markerStore: store, isAlertsEnabled: { true })
        await sink.gate.blockNextReading()
        await controller.send(.start)
        await controller.monitorAlerts(service.makeFeed())
        for i in 0..<4 {
            await clock.advance(by: .seconds(30))
            let result = await controller.send(.refresh(.manual(scope: .provider)))
            XCTAssertEqual(result, .completed)
            if i == 0 { await sink.gate.waitUntilReadingIsBlocked() }
        }
        await sink.gate.resumeReading()
        await controller.send(.shutdown)
        await controller.drainAlerts()
        await service.drainDeliveries()
        let titles = await sink.titles
        print("blocked provider alerts=\(titles)")
        XCTAssertEqual(titles.filter { $0.contains("权益已恢复") }.count, 1)
    }

    @MainActor
    func testLiveLoginBreakCancelsOldWorkAcrossRecoveryAndAllowsNewPeriod() async throws {
        try await exerciseLoginBreak(holdQuota: false)
    }

    @MainActor
    func testMissingAccountStopsAllOldWorkBeforeQuotaReturns() async throws {
        try await exerciseLoginBreak(holdQuota: true)
    }

    @MainActor
    private func exerciseLoginBreak(holdQuota: Bool) async throws {
        for stage in ["directory", "launch", "reply", "delivery"] {
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = TestClock(wallTime: at)
            let controller = try readController(clock, conflicting: true, quotaGate: holdQuota ? clock : nil)
            let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: path) }
            let runner = Blocked(blockReply: stage == "reply", blockLaunch: stage == "launch")
            let target = ResetAutoWakeupTarget.openAICodex
            let beforeLaunch = stage == "directory" || stage == "launch"
            await runner.gate.blockNextReading()
            var checks = 0, sends = 0
            let coordinator = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: runner],
                load: { .init() }, codexOnly: {
                    if stage == "directory" { _ = await runner.gate.reading() }
                    return WakeupCatalog(codex: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))
                }, current: { t in await controller.currentWakeupData().map { WakeupReading($0, for: t) } },
                refresh: { t in
                    checks += 1
                    guard let active = await controller.currentWakeupData() else { return nil }
                    let value = WakeupReading(active, for: t)
                    return .init(at: value.at.addingTimeInterval(2), samples: value.samples, source: value.source)
                }, notify: { _, _ in XCTFail(); return .unsent },
                guardedNotify: { _, _, allow in
                    if stage == "delivery" {
                        guard await allow.preflight() else { return .unsent }
                        _ = await runner.gate.reading()
                    }
                    guard await allow() else { return .unsent }
                    sends += 1
                    return .accepted
                }, now: { at }, pause: { _ in })
            coordinator.preferences.enabled = true
            coordinator.preferences[target].windows = [.weekly]
            await controller.monitorWakeup(coordinator)
            await controller.send(.start)
            for index in 0...3 {
                await clock.advance(by: .seconds(60))
                if index == 1, holdQuota {
                    let conflict = Task { await controller.send(.refresh(.manual(scope: .provider))) }
                    await clock.waitUntilReadingIsBlocked()
                    let live = await controller.currentWakeupData()
                    await runner.gate.resumeReading()
                    await coordinator.drain()
                    let calls = await runner.calls
                    print("pending RPC \(stage) live=\(live != nil) calls=\(calls) checks=\(checks) sends=\(sends)")
                    XCTAssertNil(live?.fetchedAt)
                    XCTAssertEqual(calls, beforeLaunch ? 0 : 1)
                    XCTAssertEqual(checks, stage == "delivery" ? 1 : 0)
                    XCTAssertEqual(sends, 0)
                    await clock.resumeReading()
                    let outcome = await conflict.value
                    XCTAssertEqual(outcome, .completed)
                    continue
                }
                let result = await controller.send(.refresh(.manual(scope: .provider)))
                XCTAssertEqual(result, .completed)
                let data = await controller.currentWakeupData()
                if index == 1 { XCTAssertNil(data?.fetchedAt); continue }
                let reading = WakeupReading(try XCTUnwrap(data), for: target)
                if index == 2 {
                    await runner.gate.resumeReading()
                    await coordinator.drain()
                    let count = await runner.calls
                    print("login break \(stage) calls=\(count) checks=\(checks) sends=\(sends)")
                    XCTAssertEqual(count, beforeLaunch ? 0 : 1)
                    XCTAssertEqual(checks, stage == "delivery" ? 1 : 0)
                    XCTAssertEqual(sends, 0)
                    continue
                }
                let end = try XCTUnwrap(reading.samples[.weekly]?.resetAt)
                coordinator.receive([.init(target: target, reading: reading, cycles: [.weekly: "reset:\(end.timeIntervalSince1970)"])], destination: "oc_test")
                if index == 0 { await runner.gate.waitUntilReadingIsBlocked() }
            }
            await coordinator.drain()
            let count = await runner.calls
            print("after new period \(stage) calls=\(count) checks=\(checks) sends=\(sends)")
            XCTAssertEqual(count, beforeLaunch ? 1 : 2)
            XCTAssertEqual(checks, stage == "delivery" ? 2 : 1)
            XCTAssertEqual(sends, 1)
            await controller.send(.shutdown)
        }
    }

    @MainActor
    func testRevokedRecheckCannotHideAccountBreakOrEraseValidZeroOnReopen() async throws {
        for mode in ["automatic", "window", "chatgpt", "apiKey", "noAuth", "obsolete"] {
            let conflict = mode == "automatic" || mode == "window"
            let obsolete = mode == "obsolete"
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = TestClock(wallTime: at), dates = ReadDates()
            let gate = obsolete ? TestClock() : clock
            let normal = accountJSON(requiresAuth: true)
            let interrupted = accountJSON(requiresAuth: mode != "noAuth",
                accountType: mode == "chatgpt" || mode == "apiKey" ? mode : nil)
            func sample(_ count: Int, used: Int = 0, newWeek: Bool = false) -> Result<Data, ProviderFailure> {
                .success(Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":\#(used),"windowDurationMins":10080,"resetsAt":\#(newWeek ? 1801209600 : 1800604800)}}},"rateLimitResetCredits":{"availableCount":\#(count)}}"#.utf8))
            }
            func controller(_ reader: FakeOpenAIAppServerReader) throws -> ProviderController {
                let adapter = OpenAIProviderAdapter(reader: reader, now: { dates.next() })
                return try ProviderController(initialState: ProviderBootstrap.initialState(
                    id: .openAI, capabilities: adapter.capabilities, now: at), initiallyEnabled: true,
                    adapter: adapter, cache: FakeProviderQuotaCache(), clock: clock, scheduler: RefreshScheduler(clock: clock),
                    policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20), retryBackoff: [.seconds(30)], shutdownGrace: .seconds(2)))
            }
            let reader = FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
                accountResponses: [.success(normal), .success(normal), .success(interrupted), .success(normal), .success(normal)],
                rateLimitResponses: [sample(0), sample(obsolete ? 0 : 1), sample(1)],
                quotaGate: obsolete ? nil : gate, accountGate: obsolete ? gate : nil)
            let owner = try controller(reader)
            let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: path) }
            let runner = Blocked(), target = ResetAutoWakeupTarget.openAICodex
            let sink = FakeQuotaAlertNotifier(id: "test"), store = FakeQuotaAlertMarkerStore()
            func service() -> QuotaAlertService {
                QuotaAlertService(channels: [.init(id: "test", notifier: sink)], markerStore: store, isAlertsEnabled: { true })
            }
            let alerts = service()
            var checks = 0, sends = 0, accepted = false
            func coordinator(_ owner: ProviderController) -> WakeupCoordinator {
                WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: runner],
                    load: { .init() }, codexOnly: {
                        WakeupCatalog(codex: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))
                    }, current: { t in await owner.currentWakeupData().map { WakeupReading($0, for: t) } },
                    notify: { _, _ in sends += 1; return .accepted },
                    guardedRefresh: { t, permit in
                        checks += 1
                        let fresh = await owner.recheckAfterWakeup { permit($0.map { WakeupReading($0, for: t) }) }
                        accepted = fresh != nil
                        return fresh.map { WakeupReading($0, for: t) }
                    }, now: { dates.read() }, pause: { _ in })
            }
            let model = coordinator(owner)
            model.preferences.enabled = true
            model.preferences[target].windows = [.weekly]
            await owner.monitorWakeup(model)
            await owner.monitorAlerts(alerts.makeFeed())
            await owner.send(.start)
            await owner.send(.refresh(.manual(scope: .provider)))
            await owner.drainAlerts()
            let original = await owner.currentWakeupData()
            let reading = WakeupReading(try XCTUnwrap(original), for: target)
            let account = model.grants.snapshot(target).account
            if obsolete { await gate.blockNextReading() }
            model.receive([.init(target: target, reading: reading, cycles: [.weekly: "reset:1800000000.0"])], destination: "oc_test")
            await gate.waitUntilReadingIsBlocked()
            if obsolete {
                // The account response itself belongs to the retired read.
                await owner.send(.setEnabled(false))
                await owner.send(.setEnabled(true))
                // Manual-only mode requires an explicit read for the new generation.
                await clock.advance(by: .seconds(30))
                let current = await owner.send(.refresh(.manual(scope: .provider)))
                XCTAssertEqual(current, .completed)
            } else if mode == "window" {
                model.preferences[target].windows = []
                model.preferences[target].windows = [.weekly]
            } else {
                model.preferences.enabled = false
                model.preferences.enabled = true
            }
            await owner.drainAlerts()
            let pendingReads = await reader.calls()
            print("account barrier \(mode) quotaReads=\(pendingReads.rateLimitReads)")
            XCTAssertEqual(pendingReads.rateLimitReads, conflict ? 1 : 2)
            let pending = await store.stored.values.contains { $0.hasPrefix("zero:") }
            let pendingAccount = model.grants.snapshot(target).account
            let pendingChange = pendingAccount != account
            await gate.resumeReading()
            await model.drain()
            await owner.drainAlerts()
            await alerts.drainDeliveries()
            let live = await owner.currentWakeupData()
            let calls = await runner.calls
            let changed = model.grants.snapshot(target).account != account
            print("abandoned RPC \(mode) pendingZero=\(pending) immediateBreak=\(pendingChange) changed=\(changed) live=\(live != nil) calls=\(calls) checks=\(checks) accepted=\(accepted) sends=\(sends)")
            XCTAssertEqual(pending, !conflict)
            XCTAssertEqual(pendingChange, conflict)
            XCTAssertEqual(changed, conflict)
            XCTAssertEqual(model.grants.snapshot(target).account, pendingAccount)
            XCTAssertEqual(live == nil, conflict)
            if !obsolete && !conflict { XCTAssertEqual(live?.fetchedAt, original?.fetchedAt) }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(checks, 1)
            XCTAssertFalse(accepted)
            XCTAssertEqual(sends, 0)
            await owner.send(.shutdown)
            await owner.drainAlerts()
            await alerts.shutdown()
            await model.shutdown()
            let next = try controller(FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
                accountResponses: Array(repeating: .success(normal), count: 6),
                rateLimitResponses: [sample(1), sample(0), sample(1, used: 72),
                                     sample(1, newWeek: true), sample(1, newWeek: true)]))
            let reopened = service(), freshModel = coordinator(next)
            await next.monitorWakeup(freshModel)
            await reopened.attachWakeup(freshModel, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                        destination: { "oc_test" })
            await next.monitorAlerts(reopened.makeFeed())
            await next.send(.start)
            var recoveries = [Int]()
            // Keep the baseline continuous through the next real weekly boundary.
            dates.set(at.addingTimeInterval(604800 - 120))
            for _ in 0..<4 {
                await clock.advance(by: .seconds(30))
                let result = await next.send(.refresh(.manual(scope: .provider)))
                XCTAssertEqual(result, .completed)
                await next.drainAlerts()
                await reopened.drainDeliveries()
                recoveries.append(await sink.payloads.filter { $0.title.contains("权益已恢复") }.count)
            }
            print("reopened RPC \(mode) recoveries=\(recoveries)")
            XCTAssertEqual(recoveries, conflict ? [0, 0, 1, 1] : [1, 1, 2, 2])
            await freshModel.drain()
            await next.drainAlerts()
            await reopened.drainDeliveries()
            let first = await sink.payloads.filter { $0.title.contains("已重置") }.count
            let newCalls = await runner.calls - calls
            print("independent RPC \(mode) first=\(first) calls=\(newCalls) checks=\(checks - 1) accepted=\(accepted) sends=\(sends)")
            XCTAssertEqual(first, 1)
            XCTAssertEqual(newCalls, 1)
            XCTAssertEqual(checks, 2)
            XCTAssertTrue(accepted)
            XCTAssertEqual(sends, 1)
            await freshModel.shutdown()
            await next.send(.shutdown)
            await reopened.shutdown()
        }
    }

    private actor CodexProcess: ChildProcessClient {
        let ledger: URL
        let outcome: WakeupFailure?
        var launches: [[String]] = []
        struct Batch: Decodable, Sendable {
            let arrived, observed: Date
            let boundary: Date?
        }
        var batches: [Batch] = []

        let beforeReply: (@Sendable () async -> Void)?

        init(_ ledger: URL, _ outcome: WakeupFailure?, beforeReply: (@Sendable () async -> Void)? = nil) {
            self.beforeReply = beforeReply
            self.ledger = ledger
            self.outcome = outcome
        }

        func run(_ request: ChildProcessRequest) async -> Result<ChildProcessOutput, ProviderFailure> {
            XCTAssertEqual(request.arguments.first, "exec")
            let data = (try? Data(contentsOf: ledger)) ?? Data()
            let saved = (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
            let keys = saved.filter { !$0.key.hasPrefix("pair.") }.values.flatMap { $0 }.sorted()
            XCTAssertFalse(keys.isEmpty)
            launches.append(keys)
            if let raw = saved.first(where: { $0.key.hasPrefix("pair.") })?.value.first,
               let pair = try? JSONDecoder().decode(Batch.self, from: Data(raw.utf8)) {
                batches.append(pair)
            }
            await beforeReply?()
            if outcome == .timeout {
                return .failure(.init(code: .timedOut, retryClass: .never, userMessageKey: "fixture",
                                      diagnosticCode: "fixture", recovery: nil))
            }
            return .success(.init(termination: .exited(code: outcome == nil ? 0 : 2),
                                  standardOutput: Data("ok".utf8), redactedStandardError: Data()))
        }
        func shutdown() async {}
    }

    @MainActor
    func testCodexConfirmedResetCannotReenterAsActivation() async throws {
        for first in WakeupWindow.allCases {
            for (observed, arrived) in [(61, 61), (60, 60), (60, 61), (61, 60)] {
                try await checkResetReport(first, observed: observed, arrived: arrived)
            }
            try await checkResetReport(first, observed: 61, arrived: 61, confirmedEarly: true)
        }
    }

    private enum PeerState { case anchored, valueOnly, full, activation, olderReset }

    private actor AddressedChannel: AddressedQuotaAlertNotifier {
        private(set) var payloads: [QuotaAlertPayload] = []
        func prepare() async {}
        func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
            XCTFail("Missing bound route")
            return .success(())
        }
        func deliver(_ payload: QuotaAlertPayload, destination: String?,
                     beforeLaunch: (@Sendable () async -> Bool)?, rejected: (@Sendable () async -> Void)?,
                     retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt {
            XCTAssertEqual(destination, "oc_test")
            let allowed = await beforeLaunch?()
            XCTAssertEqual(allowed, true)
            payloads.append(payload)
            QuotaAlertAttempt.didStart?()
            return .init(.success(()))
        }
    }

    @MainActor
    func testCodexReportSeparatesUnanchoredResetFromActivation() async throws {
        for (observed, arrived) in [(60, 60), (60, 61), (61, 60), (61, 61)] {
            try await checkResetReport(.fiveHour, observed: observed, arrived: arrived, peerState: .valueOnly)
        }
        for gate in [WriteGate.own, .previous] {
            try await checkResetReport(.fiveHour, observed: 61, arrived: 61, peerState: .valueOnly, gate: gate)
        }
    }

    @MainActor
    func testCodexLocalHistoryUsesTheSameFactsWithoutChat() async throws {
        for chat in [true, false] {
            for state in [PeerState.anchored, .valueOnly, .full, .activation, .olderReset] {
                let gap = state == .full ? 60 : 61
                try await checkResetReport(.fiveHour, observed: gap, arrived: gap, peerState: state, chat: chat)
            }
        }
    }

    @MainActor
    func testCodexLocalHistorySurvivesChatRoundTrip() async throws {
        try await checkResetReport(.fiveHour, observed: 61, arrived: 61, peerState: .valueOnly, restoreChat: true)
        try await checkResetReport(.fiveHour, observed: 60, arrived: 60, peerState: .full, restoreChat: true)
    }

    @MainActor
    private final class ChatRoundTrip {
        let defaults: UserDefaults
        weak var model: WakeupCoordinator?
        var published: [WakeupReceipt] = []
        var subscription: AnyCancellable?

        init(_ defaults: UserDefaults) { self.defaults = defaults }

        func observe(_ model: WakeupCoordinator) {
            self.model = model
            subscription = model.$history.sink { [weak self] in
                if let item = $0.first { self?.published.append(item) }
            }
        }

        func restore() {
            guard let model else { return XCTFail("Missing running coordinator") }
            let key = ProviderPreferenceKey.larkQuotaAlertChatID
            let initial = model.grants.snapshot(.openAICodex)
            XCTAssertEqual(defaults.string(forKey: key), "oc_test")
            for (step, chat) in ["oc_temporary", "oc_test"].enumerated() {
                defaults.set(chat, forKey: key)
                let grant = model.grants.snapshot(.openAICodex)
                XCTAssertEqual(defaults.string(forKey: key), chat)
                XCTAssertEqual(grant.delivery, initial.delivery + UInt64(step + 1))
                XCTAssertTrue(grant.covers(initial, windows: [.fiveHour, .weekly]))
                XCTAssertEqual(model.preferences[.openAICodex].windows, [.fiveHour])
                print("chat change", chat, initial.delivery, grant.delivery, "same revision",
                      grant.revision == initial.revision, "same account", grant.account == initial.account,
                      "continuity", initial.continuity, grant.continuity, "windows", initial.windows == grant.windows)
            }
        }

        func check(_ phase: String, in model: WakeupCoordinator, expected: String, full: Bool) throws {
            let data = try XCTUnwrap(defaults.data(forKey: "usageButler.resetWakeup.history.v1"))
            let saved = try JSONDecoder().decode([WakeupReceipt].self, from: data)
            let publishedID = try XCTUnwrap(published.first?.id)
            for (stage, rows) in [("published", published), ("diskValue", saved), (phase, model.history)] {
                let item = try XCTUnwrap(rows.first)
                print("chat receipt", phase, stage, rows.count, item.state.rawValue, item.delivery.rawValue,
                      item.trigger, item.anchor)
                XCTAssertEqual(rows.count, 1)
                XCTAssertEqual(item.id, publishedID)
                XCTAssertEqual(item.state, .replied)
                XCTAssertEqual(item.delivery, .unsent)
                XCTAssertEqual(item.trigger, full ? "全量重置" : "五小时重置")
                XCTAssertEqual(item.anchor, expected)
            }
        }
    }

    @MainActor
    func testCodexRecheckAfterAnInterveningWeeklyGap() async throws {
        // The paired reads differ only in secondary at +25.
        for gate: WriteGate? in [nil, .own, .previous] {
            for present in [true, false] {
                try await checkResetReport(.fiveHour, observed: 61, arrived: 61, peerState: .valueOnly,
                                           gate: gate, interimWeek: present)
            }
        }
        for gate: WriteGate? in [nil, .previous] {
            try await checkResetReport(.fiveHour, observed: 61, arrived: 61, peerState: .valueOnly,
                                       chat: false, gate: gate, interimWeek: false)
            try await checkResetReport(.fiveHour, observed: 61, arrived: 61, peerState: .valueOnly,
                                       restoreChat: true, gate: gate, interimWeek: false)
        }
        for state in [PeerState.valueOnly, .anchored, .full, .activation, .olderReset] {
            try await checkResetReport(.fiveHour, observed: 60, arrived: 60, peerState: state, interimWeek: false)
        }
        for (observed, arrived) in [(60, 61), (61, 60), (61, 61)] {
            try await checkResetReport(.fiveHour, observed: observed, arrived: arrived, interimWeek: false)
        }
    }

    @MainActor
    private final class WeeklyTrace {
        weak var model: WakeupCoordinator?
        var initial: WakeupGrant?
        var original: WakeupReading?
        let present: Bool

        init(_ present: Bool) { self.present = present }

        func sample(_ stage: String, _ data: ProviderQuotaData?) {
            guard let data, let model else { return XCTFail("Missing active short window") }
            let reading = WakeupReading(data, for: .openAICodex)
            let grant = model.grants.snapshot(.openAICodex)
            if initial == nil { initial = grant; original = reading }
            let short = reading.samples[.fiveHour], week = reading.samples[.weekly]
            XCTAssertEqual(model.preferences[.openAICodex].windows, [.fiveHour])
            XCTAssertEqual(short?.remaining, 100)
            XCTAssertEqual(short?.resetAt, Date(timeIntervalSince1970: 1_800_018_000))
            XCTAssertEqual(week != nil, stage != "manual" || present)
            XCTAssertEqual(reading.source, original?.source)
            XCTAssertTrue(grant.covers(initial, windows: [.fiveHour]))
            XCTAssertEqual(grant.windows[.weekly, default: 0], present || stage == "launch" ? 0 : 1)
            print("weekly sample", stage, reading.at.timeIntervalSince1970, "short", short?.remaining as Any,
                  short?.resetAt?.timeIntervalSince1970 as Any, "week", week?.remaining as Any,
                  week?.resetAt?.timeIntervalSince1970 as Any, "source", reading.source == original?.source,
                  "revision", grant.revision == initial?.revision, "account", grant.account == initial?.account,
                  "continuity", grant.continuity, "delivery", grant.delivery, "windows",
                  grant.windows[.fiveHour, default: 0], grant.windows[.weekly, default: 0])
        }
    }

    @MainActor
    private func checkResetReport(_ first: WakeupWindow, observed: Int, arrived: Int,
                                  confirmedEarly: Bool = false, peerState: PeerState = .anchored,
                                  chat: Bool = true, restoreChat: Bool = false, gate: WriteGate? = nil,
                                  interimWeek: Bool? = nil) async throws {
        let activation = peerState == .activation || peerState == .olderReset
        let originalCount = peerState == .activation ? 1 : 2
        let lead = peerState == .olderReset ? [-604_950, -604_920] : []
        print("report input", first, observed, arrived, peerState, chat, gate as Any, confirmedEarly)
        let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: path) }
        let base = 1_800_000_000
        func instant(_ offset: Int) -> Date { Date(timeIntervalSince1970: Double(base + offset)) }
        let dates = ReadDates(), clock = TestClock(wallTime: instant(lead.first ?? -30))
        let target = ResetAutoWakeupTarget.openAICodex
        let peer: WakeupWindow = first == .weekly ? .fiveHour : .weekly
        // Shift the first delivery for 61/60. Neither read arrives before its sample.
        let initialDelay = max(0, observed - arrived)
        let arrival = ReadDates()
        let peerRead = confirmedEarly ? 30 : observed
        let peerArrival = confirmedEarly ? 30 : initialDelay + arrived
        let modelDuration = observed - 2 - initialDelay
        func read(_ offset: Int) -> Data {
            func window(_ kind: WakeupWindow, _ minutes: Int) -> String {
                let start = kind == first ? 0 : 20
                let renewed = offset >= start && !(kind == peer && offset == 25)
                if kind == peer, !renewed, activation || peerState == .valueOnly {
                    let used = activation && offset >= -604_920 ? 0 : 72
                    return #"{"usedPercent":\#(used),"windowDurationMins":\#(minutes)}"#
                }
                let used = !renewed ? 72 : kind == first || peerState == .full ? 0 : 1
                let end = base + start + (renewed ? minutes * 60 : 0)
                return #"{"usedPercent":\#(used),"windowDurationMins":\#(minutes),"resetsAt":\#(end)}"#
            }
            if offset == 25, interimWeek == false {
                return Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":\#(window(.fiveHour, 300))}}}"#.utf8)
            }
            return Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":\#(window(.fiveHour, 300)),"secondary":\#(window(.weekly, 10080))}}}"#.utf8)
        }
        let initial = lead + [-30, 0]
        let intermediate = confirmedEarly ? [30] : (gate == .previous || interimWeek != nil) ? [25] : []
        let payloads = (initial + intermediate + [observed]).map(read)
        let trace = interimWeek.map(WeeklyTrace.init)
        if let interimWeek {
            print("weekly input", interimWeek, payloads.map { String(decoding: $0, as: UTF8.self) })
        }
        let reader = FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
            accountResponses: Array(repeating: .success(accountJSON()), count: payloads.count),
            rateLimitResponses: payloads.map { .success($0) })
        let adapter = OpenAIProviderAdapter(reader: reader, now: { dates.read() })
        let controller = try ProviderController(initialState: ProviderBootstrap.initialState(id: .openAI,
            capabilities: adapter.capabilities, now: instant(-30)), initiallyEnabled: true, adapter: adapter,
            cache: FakeProviderQuotaCache(), clock: clock, scheduler: RefreshScheduler(clock: clock),
            policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20), retryBackoff: [.seconds(30)], shutdownGrace: .seconds(2)))
        let early = instant(intermediate.first ?? 30), reply = instant(observed - 2)
        let blocker = PeerMarkerStore(previous: gate == .previous)
        let change = restoreChat ? ChatRoundTrip(defaults) : nil
        let process = CodexProcess(path, nil) {
            if let trace { await trace.sample("launch", controller.currentWakeupData()) }
            await change?.restore()
            if let elapsed = intermediate.first {
                dates.set(early)
                arrival.set(early)
                await clock.advance(by: .seconds(UInt64(elapsed)))
                let result = await controller.send(.refresh(.manual(scope: .provider)))
                XCTAssertEqual(result, .completed)
                if let trace { await trace.sample("manual", controller.currentWakeupData()) }
                if gate == .previous { await blocker.gate.waitUntilReadingIsBlocked() }
            }
            await clock.advance(by: .seconds(UInt64(modelDuration - (intermediate.first ?? 0))))
            arrival.set(reply)
        }
        let cli = WakeupCLI(codex: URL(fileURLWithPath: "/fixture/codex"), miniMax: nil,
            environment: try MinimalChildEnvironmentBuilder().build(pathEntries: ["/fixture"], homeDirectoryURL: path,
                explicitProxyEnvironment: [:]),
            agy: AntigravityQuotaQuery(processClient: process, locate: { URL(fileURLWithPath: "/fixture/agy") }, validateSignature: { _ in false },
                homeDirectoryURL: path), process: process)
        let sink = AddressedChannel(), system = FirstChannel(.normal)
        let store: any QuotaAlertMarkerStore = gate == nil ? FakeQuotaAlertMarkerStore() : blocker
        let alerts = QuotaAlertService(channels: [.init(id: "lark", notifier: sink),
            .init(id: "system", notifier: system)], markerStore: store, isAlertsEnabled: { true })
        let chatKey = ProviderPreferenceKey.larkQuotaAlertChatID
        defaults.set(true, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
        if chat { defaults.set("oc_test", forKey: chatKey) }
        var reports: [QuotaAlertPayload] = [], checks = 0
        let checkAt = instant(observed), receivedAt = instant(initialDelay + arrived)
        let model = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: cli],
            load: { .init() }, codexOnly: {
                WakeupCatalog(codex: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))
            }, current: { t in
                await controller.currentWakeupData().map { WakeupReading($0, for: t) }
            }, notify: { payload, destination in
                XCTAssertEqual(destination, "oc_test")
                reports.append(payload)
                let counts = [await sink.payloads.count, await system.payloads.count]
                print("reset report handoff", first, observed, arrived, confirmedEarly, counts, payload.bodyLines)
                if !activation && payload.bodyLines.last?.contains(" · ") == true { XCTAssertEqual(counts, [2, 2]) }
                return .accepted
            }, guardedRefresh: { t, permit in
                checks += 1
                let prior = await store.loadMarkers()
                let result = await controller.recheckAfterWakeup { permit($0.map { WakeupReading($0, for: t) }) }
                XCTAssertEqual(result?.fetchedAt, checkAt)
                trace?.sample("recheck", result)
                if let result, !confirmedEarly {
                    // Replay against a copy solely to inspect the tracker decision, never feed it back.
                    var copy = prior
                    let resets = OpenAIWeeklyResetTracker.consume(data: result, into: &copy)
                        + QuotaWindowObservation.consume(result, statuses: QuotaWindowObservation.actionable(result), into: &copy)
                    let fact = WakeupTrigger.provider(result, resets: resets, prior: prior).first
                    if activation {
                        XCTAssertNil(fact)
                    } else if peerState == .valueOnly {
                        XCTAssertNil(fact?.boundary(for: peer))
                        XCTAssertEqual(fact?.cycles[peer], "observed:\(checkAt.timeIntervalSince1970)")
                    } else {
                        XCTAssertEqual(fact?.boundary(for: peer), instant(20))
                    }
                    print("reset report tracker", first, observed, arrived, fact?.cycles[peer] as Any)
                }
                if let gate {
                    await blocker.gate.waitUntilReadingIsBlocked()
                    print("value-only marker blocked", gate, "checks", checks, "reports", reports.count)
                    // Release independently of current(), the notifier and the feed.
                    Task { @MainActor in
                        if gate == .own {
                            let limit = ContinuousClock.now.advanced(by: .seconds(1))
                            while reports.isEmpty && ContinuousClock.now < limit { await Task.yield() }
                        }
                        print("value-only external release", gate, "reports", reports.count)
                        await blocker.gate.resumeReading()
                    }
                }
                return result.map { WakeupReading($0, for: t) }
            }, now: { arrival.read() }, pause: { delay in
                XCTAssertEqual(arrival.read(), reply)
                XCTAssertEqual(delay, .seconds(2))
                dates.set(checkAt)
                arrival.set(receivedAt)
                await clock.advance(by: .seconds(2))
            })
        // Capture each published receipt before persist() and compare with
        // the same suite reopened after delivery or an unavailable route.
        var published: [WakeupReceipt] = []
        let subscription = model.$history.sink { if let receipt = $0.first { published.append(receipt) } }
        defer { subscription.cancel() }
        model.preferences.timeout = .sixty
        model.preferences.enabled = true
        model.preferences[target].windows = [first]
        trace?.model = model
        change?.observe(model)
        await controller.monitorWakeup(model)
        await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                  destination: { UserDefaults(suiteName: suite)!.string(forKey: chatKey) })
        await controller.monitorAlerts(alerts.makeFeed())
        await controller.send(.start)
        var previous = initial[0]
        for offset in initial {
            dates.set(instant(offset))
            arrival.set(instant(offset < 0 ? offset : initialDelay))
            if offset > previous {
                await clock.advance(by: .seconds(UInt64(offset - previous + (offset == 0 ? initialDelay : 0))))
            }
            previous = offset
            let result = await controller.send(.refresh(.manual(scope: .provider)))
            XCTAssertEqual(result, .completed)
            await controller.drainAlerts()
            await alerts.drainDeliveries()
            await model.drain()
        }
        await controller.drainAlerts()
        await alerts.drainDeliveries()
        await model.drain()
        let originals = await sink.payloads
        let local = await system.payloads
        let launches = await process.launches
        let batch = await process.batches.first
        let saved = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: path))
        let keys = saved.filter { !$0.key.hasPrefix("pair.") }.values.flatMap { $0 }
        let lines = reports.first?.bodyLines.last ?? ""
        print("reset report settled", first, "observed", [0, peerRead, observed], "arrived",
              [initialDelay, peerArrival, initialDelay + arrived], "reply", modelDuration,
              "originals", originals.map(\.bodyLines), "system", local.count, "launches", launches,
              "keys", keys, "checks", checks, "sent", reports.count, "summary", lines)
        XCTAssertEqual(local.map(\.bodyLines.count), Array(repeating: 1, count: originalCount))
        XCTAssertEqual(originals.map(\.bodyLines), chat ? local.map(\.bodyLines) : [])
        let receipts = QuotaAlertReceipt.history(in: await store.loadMarkers())
        XCTAssertEqual(receipts.count, originalCount)
        for item in receipts {
            XCTAssertTrue(item.title.contains("已重置"))
            XCTAssertEqual(item.channels["system"]?.state, .accepted)
            XCTAssertEqual(item.channels["system"]?.attempts, 1)
            XCTAssertEqual(item.channels["lark"]?.state, chat ? .accepted : .unavailable)
            XCTAssertEqual(item.channels["lark"]?.attempts, chat ? 1 : 0)
        }
        XCTAssertEqual(batch?.observed, instant(0))
        XCTAssertEqual(batch?.arrived, instant(initialDelay))
        XCTAssertEqual(batch?.boundary, instant(0))
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(launches, [keys])
        XCTAssertEqual(checks, 1)
        let joined = interimWeek != false && !activation && peerState != .valueOnly && peerRead <= 60 && peerArrival - initialDelay <= 60
        let both = joined || activation
        let item = try XCTUnwrap(model.history.first)
        XCTAssertEqual(model.history.count, 1)
        let deliveries: [WakeupReceipt.Delivery] = restoreChat ? [.unsent] :
            chat ? [.unsent, .uncertain, .accepted] : [.unsent, .unavailable]
        XCTAssertEqual(published.map(\.delivery), deliveries)
        XCTAssertTrue(published.allSatisfy { $0.id == item.id && $0.trigger == item.trigger && $0.anchor == item.anchor })
        let time = DateFormatter()
        time.locale = Locale(identifier: "zh_CN")
        time.dateFormat = "M 月 d 日 HH:mm"
        let short = time.string(from: instant(18_000 + (first == .fiveHour ? 0 : 20)))
        let week = time.string(from: instant(604_800 + (first == .weekly ? 0 : 20)))
        let expected = both ? "5 小时刷新 \(short) · 下次周重置 \(week)" :
            first == .fiveHour ? "5 小时下次刷新 \(short)" : "下次周重置 \(week)"
        func verifyWeek(_ stage: String, _ history: [WakeupReceipt]) throws {
            let data = try XCTUnwrap(defaults.data(forKey: "usageButler.resetWakeup.history.v1"))
            let saved = try JSONDecoder().decode([WakeupReceipt].self, from: data)
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(history.count, 1)
            for rows in [saved, history] {
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row.id, item.id)
                XCTAssertEqual(row.delivery, deliveries.last)
                XCTAssertEqual(row.state, .replied)
                XCTAssertEqual(row.trigger, first.title)
                XCTAssertEqual(row.anchor, expected)
            }
            print("weekly history", stage, saved.count, saved[0].state.rawValue, saved[0].delivery.rawValue,
                  saved[0].trigger, saved[0].anchor)
        }
        if trace != nil {
            let markers = await store.loadMarkers()
            let week = try XCTUnwrap(markers.first { $0.key.hasPrefix("openai-weekly-reset-observation|") }?.value)
            print("weekly committed", week, "system", local.map(\.bodyLines), "reports", reports.map(\.bodyLines))
            XCTAssertEqual(week.split(separator: "|")[1], Substring(checkAt.timeIntervalSince1970.description))
            if !activation {
                XCTAssertEqual(receipts.first?.timestamp, checkAt)
                XCTAssertTrue(local.last?.bodyLines.first?.contains(peerState == .full ? "100%" : "99%") == true)
                if peerState == .valueOnly { XCTAssertTrue(week.hasSuffix("|\(checkAt.timeIntervalSince1970)")) }
            }
            try verifyWeek("stored", model.history)
        }
        try change?.check("stored", in: model, expected: expected, full: joined)
        XCTAssertEqual(item.anchor, expected)
        XCTAssertEqual(item.state, .replied)
        XCTAssertEqual(item.delivery, deliveries.last)
        XCTAssertEqual(item.trigger, joined ? "全量重置" : first.title)
        XCTAssertTrue(item.anchor.contains(first == .weekly ? "下次周重置" : "5 小时"))
        XCTAssertEqual(item.anchor.contains(" · "), both)
        XCTAssertEqual(reports.count, chat && !restoreChat ? 1 : 0)
        if chat && !restoreChat {
            XCTAssertEqual(lines, item.anchor)
            XCTAssertEqual(lines.contains(" · "), both)
        }
        print("report published", published.map(\.delivery.rawValue), item.trigger, item.anchor)
        print("report persisted", peerState, chat, item.trigger, item.anchor, item.delivery.rawValue,
              "system", local.map(\.bodyLines), "lark", originals.count,
              "attempts", receipts.map { $0.channels["lark"]?.attempts ?? -1 })
        await model.shutdown()
        await alerts.shutdown()
        let reopened = WakeupCoordinator(defaults: UserDefaults(suiteName: suite)!, ledgerURL: path,
            runners: [target: cli], load: { .init() }, notify: { payload, _ in reports.append(payload); return .accepted })
        let savedItem = try XCTUnwrap(reopened.history.first)
        XCTAssertEqual(savedItem.id, item.id)
        XCTAssertEqual(savedItem.timestamp, item.timestamp)
        XCTAssertEqual(savedItem.trigger, item.trigger)
        XCTAssertEqual(savedItem.delivery, item.delivery)
        XCTAssertEqual(savedItem.anchor, item.anchor)
        if !chat { defaults.set("oc_later", forKey: chatKey) }
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: sink),
            .init(id: "system", notifier: system)], markerStore: store, isAlertsEnabled: { true })
        await service.attachWakeup(reopened, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                   destination: { UserDefaults(suiteName: suite)!.string(forKey: chatKey) })
        await controller.monitorWakeup(reopened)
        await controller.monitorAlerts(service.makeFeed())
        await controller.drainAlerts()
        await service.drainDeliveries()
        await reopened.drain()
        let repeated = QuotaAlertReceipt.history(in: await store.loadMarkers())
        let replayedSystem = await system.payloads, replayedChat = await sink.payloads
        XCTAssertEqual(repeated.map(\.id), receipts.map(\.id))
        XCTAssertEqual(replayedSystem, local)
        XCTAssertEqual(replayedChat, originals)
        XCTAssertEqual(reopened.history.first?.delivery, item.delivery)
        XCTAssertEqual(reports.count, chat && !restoreChat ? 1 : 0)
        let after = await process.launches
        XCTAssertEqual(after, launches)
        if trace != nil { try verifyWeek("reopened", reopened.history) }
        try change?.check("reopened", in: reopened, expected: expected, full: joined)
        print("report reopened", peerState, chat, savedItem.trigger, savedItem.anchor, savedItem.delivery.rawValue,
              "launches", after.count, "reports", reports.count, "system", replayedSystem.count, "lark", replayedChat.count)
        await reopened.shutdown()
        await controller.send(.shutdown)
        await service.shutdown()
    }

    @MainActor
    func testCodexCrossedBoundariesSurviveMissingNextTargets() async throws {
        for first in WakeupWindow.allCases {
            for gap in [0, 60, 61, 600] {
                try await exerciseRounds(first, gap, .batch)
                try await exerciseRounds(first, gap, .separate)
            }
            try await exerciseRounds(first, 20, .activated)
            try await exerciseRounds(first, 20, .unchanged)
            try await exerciseRounds(first, 61, .unanchored)
            try await exerciseRounds(first, 600, .delayed)
            for mode in [RoundCase.separate, .restart, .reread, .unanchored, .check, .rolling, .timeout, .single, .used, .changed, .shift] {
                try await exerciseRounds(first, [.single, .used, .changed].contains(mode) ? 600 : 20, mode)
            }
        }
    }

    @MainActor
    func testEarlyWeeklyReplacementSeparatesTheHandledSignatureFromTheActualStart() async throws {
        for first in WakeupWindow.allCases {
            for gap in [20, 60, 61, 600] {
                for mode in [RoundCase.batchFailure, .separate, .restart, .batch] {
                    try await exerciseRounds(first, gap, mode, replacement: true)
                }
            }
            for mode in [RoundCase.single, .used, .changed] {
                try await exerciseRounds(first, 600, mode, replacement: true)
            }
        }
    }

    @MainActor
    func testRecheckReportsConfirmedSiblingBeforeSlowOriginalCompletes() async throws {
        for first in WakeupWindow.allCases {
            for gap in [20, 60, 61] {
                try await exerciseRounds(first, gap, .check)
                try await exerciseRounds(first, gap, .checkKnown)
            }
            try await exerciseRounds(first, 20, .rolling)
            try await exerciseRounds(first, 20, .unchanged)
        }
    }

    @MainActor
    func testConfirmedWeekIsReportedWhileItsReceiptWriteIsSuspended() async throws {
        try await exerciseRounds(.fiveHour, 20, .check, holdReceipt: true)
    }

    // Stop at the real persistence boundary, after tracking and route binding
    // but before the second reminder can start either channel.
    private actor PeerMarkerStore: QuotaAlertMarkerStore {
        let gate = TestClock()
        private var stored: [String: String] = [:]
        private var held = false
        let previous: Bool
        init(previous: Bool = false) { self.previous = previous }

        func loadMarkers() async -> [String: String] { stored }

        func saveMarkers(_ markers: [String: String]) async {
            let history = QuotaAlertReceipt.history(in: markers)
            let priorWrite = markers["quota-last-read|" + ProviderID.openAI.rawValue] == "1800000025.0"
            if !held, previous ? priorWrite : history.count == 2 {
                if previous {
                    held = true
                    await gate.blockNextReading()
                    print("prior marker held", history.count)
                    _ = await gate.reading()
                    print("prior marker resumed")
                    stored = markers
                    return
                }
                held = true
                XCTAssertTrue(history.allSatisfy { $0.title.contains("已重置") })
                XCTAssertEqual(history.last?.timestamp.timeIntervalSince1970, 1_800_000_000)
                let attempts = history[0].channels.values.map(\.attempts)
                XCTAssertEqual(attempts, [0, 0])
                await gate.blockNextReading()
                print("receipt held", history.map(\.timestamp.timeIntervalSince1970), attempts)
                _ = await gate.reading()
                print("receipt resumed")
            }
            stored = markers
        }
    }

    // Hold the second system callback, leaving the original Lark channel free.
    private actor SystemChannel: QuotaAlertNotifier {
        let gate = TestClock()
        let outcome: Outcome
        init(_ outcome: Outcome) { self.outcome = outcome }
        private(set) var order: [String] = []
        private(set) var waits: [Duration] = []
        func prepare() async {}
        func pause(_ delay: Duration) { waits.append(delay) }
        func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
            order.append("original")
            if order.count == 2 {
                if outcome == .unavailable {
                    order.append("unavailable")
                    return .failure(ProviderFailure(code: .permissionDenied, retryClass: .afterRecovery,
                        userMessageKey: "fixture", diagnosticCode: "quotaAlert.systemNotification.authorization_denied",
                        recovery: nil))
                }
                if outcome.closed { return .success(()) }
                await gate.blockNextReading()
                order.append("held")
                QuotaAlertAttempt.didStart?()
                _ = await gate.reading()
                order.append("released")
            }
            return .success(())
        }
        func received() async {
            let held = order.last == "held"
            order.append("followup")
            if held { await gate.resumeReading() }
        }
    }

    private enum Outcome: CaseIterable, Sendable {
        case normal, unavailable, rejected, slowRetry, closedAlerts, revoke, restoreChat, shutdown
        var closed: Bool { [.closedAlerts, .revoke, .restoreChat, .shutdown].contains(self) }
    }

    private actor FirstChannel: QuotaAlertNotifier {
        let outcome: Outcome
        init(_ outcome: Outcome) { self.outcome = outcome }
        private(set) var payloads: [QuotaAlertPayload] = []
        private let release = AsyncStream<Void>.makeStream()
        func finishRetry() { release.continuation.finish() }
        func prepare() async {}
        func deliver(_ payload: QuotaAlertPayload, retryAllowed: @escaping @Sendable () async -> Bool) async -> QuotaAlertAttempt {
            let first = await send(payload)
            if outcome == .slowRetry, case .failure = first, await retryAllowed() {
                let retry = await send(payload)
                QuotaAlertAttempt.didStart?()
                for await _ in release.stream {}
                print("retry completed after handoff", payloads.count)
                return .init(retry, count: payloads.count - 1)
            }
            return .init(first)
        }
        func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
            payloads.append(payload)
            if (outcome == .rejected || outcome == .slowRetry) && payloads.count == 2 {
                print("peer original rejected")
                return .failure(.init(code: .processFailed, retryClass: .backoff, userMessageKey: "fixture",
                    diagnosticCode: "quotaAlert.lark.ok_false", recovery: nil))
            }
            return .success(())
        }
    }

    private enum WriteGate { case own, previous }
    private enum Selection { case first, second, both }

    @MainActor
    func testSingleSelectionReportsOnlyConfirmedSameRoundWithoutBuyingPeer() async throws {
        for first in WakeupWindow.allCases {
            for gap in [20, 60, 61, 600] {
                for mode in [RoundCase.check, .checkKnown] {
                    for selection in [Selection.first, .second] {
                        try await exerciseRounds(first, gap, mode, selection: selection)
                        try await exerciseRounds(first, gap, .batch, replacement: mode == .checkKnown, selection: selection)
                    }
                }
            }
        }
    }

    @MainActor
    func testRegisteredRecheckOrdersBothFirstAttemptsBeforeSummary() async throws {
        for first in WakeupWindow.allCases {
            for gate in [WriteGate.own, .previous] {
                for selection in [Selection.first, .both] {
                    try await exerciseRounds(first, gate == .own ? 20 : 60, .check, selection: selection, gate: gate)
                }
            }
        }
    }

    @MainActor
    func testPeerAttemptTerminalsAndInterruptionsDuringBothWrites() async throws {
        for gate in [WriteGate.own, .previous] {
            for outcome in Outcome.allCases where outcome != .normal {
                try await exerciseRounds(.fiveHour, gate == .own ? 20 : 60, .checkKnown,
                                         selection: .first, gate: gate, outcome: outcome)
            }
        }
    }

    private enum RoundCase {
        case batch, separate, delayed, restart, reread, unanchored, check, rolling, timeout
        case single, used, changed, shift, activated, unchanged, batchFailure, checkKnown
    }

    @MainActor
    private func exerciseRounds(_ first: WakeupWindow, _ gap: Int, _ mode: RoundCase,
                                replacement: Bool = false, holdReceipt: Bool = false,
                                selection: Selection? = nil, gate: WriteGate? = nil,
                                outcome: Outcome = .normal) async throws {
        let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: path) }
        let base = 1_800_000_000
        func instant(_ offset: Int) -> Date { Date(timeIntervalSince1970: Double(base + offset)) }
        let dates = ReadDates(), clock = TestClock(wallTime: instant(-30))
        let batch = [.batch, .single, .used, .changed, .shift, .batchFailure].contains(mode)
        let slow = [.check, .checkKnown, .rolling].contains(mode)
        let later = replacement ? gap : max(gap, 30)
        let passive = mode == .activated || mode == .unchanged
        let success = (batch && mode != .batchFailure) || slow || passive
        let start = batch ? gap + 1 : (mode == .delayed || replacement) ? max(0, gap - 30) : 0
        let target = ResetAutoWakeupTarget.openAICodex
        let peer: WakeupWindow = first == .weekly ? .fiveHour : .weekly
        func read(_ offset: Int, second: Bool, recheck: Bool = false) -> Data {
            func window(_ kind: WakeupWindow, _ minutes: Int) -> String {
                if kind == peer && passive {
                    let next = mode == .activated && !recheck ? "" :
                        #","resetsAt":\#(base + minutes * 60 + (mode == .activated ? offset : 0))"#
                    return #"{"usedPercent":\#(recheck ? 1 : 0),"windowDurationMins":\#(minutes)\#(next)}"#
                }
                let boundary = kind == first ? 0 : gap
                let renewed = offset >= 0 && (kind == first || second)
                let used = !renewed ? 72 : (mode == .used && kind == first || mode == .changed && kind == peer && recheck ? 3 : 0)
                let missing = !replacement && mode != .checkKnown && kind == .weekly && (mode == .rolling ? !recheck :
                    mode == .unanchored || renewed && ![.used, .changed, .reread, .shift, .activated, .unchanged].contains(mode))
                    || mode == .reread && second && kind == first
                let drift = mode == .rolling && kind == .weekly ? offset - boundary :
                    mode == .shift && renewed && kind == .fiveHour ? 180 : 0
                let end = replacement && !renewed && kind == .weekly
                    ? base + 172_800 : base + boundary + (renewed ? minutes * 60 : 0) + drift
                let next = missing ? "" : #","resetsAt":\#(end)"#
                return #"{"usedPercent":\#(used),"windowDurationMins":\#(minutes)\#(next)}"#
            }
            return Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":\#(window(.fiveHour, 300)),"secondary":\#(window(.weekly, 10080))}}}"#.utf8)
        }
        var payloads = [read(-30, second: false), read(start, second: batch)]
        if !batch && !success { payloads.append(read(later, second: true)) }
        if replacement && mode == .restart { payloads.append(read(later + 30, second: true)) }
        if gate == .previous { payloads.append(read(25, second: false)) }
        if !batch && selection == .second { payloads.append(read(later, second: true)) }
        let checkStart = batch ? start + 2 : selection == .second ? later + 2 : later
        if success {
            for delta in [0, 3, 5, 8] { payloads.append(read(checkStart + delta, second: true, recheck: true)) }
        }
        let reader = FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
            accountResponses: Array(repeating: .success(accountJSON()), count: payloads.count),
            rateLimitResponses: payloads.map { .success($0) })
        let adapter = OpenAIProviderAdapter(reader: reader, now: { dates.read() })
        let controller = try ProviderController(initialState: ProviderBootstrap.initialState(id: .openAI,
            capabilities: adapter.capabilities, now: instant(-30)), initiallyEnabled: true, adapter: adapter,
            cache: FakeProviderQuotaCache(), clock: clock, scheduler: RefreshScheduler(clock: clock),
            policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20), retryBackoff: [.seconds(30)], shutdownGrace: .seconds(2)))
        let process = CodexProcess(path, success ? nil : mode == .timeout ? .timeout : .nonzero)
        let cli = WakeupCLI(codex: URL(fileURLWithPath: "/fixture/codex"), miniMax: nil,
            environment: try MinimalChildEnvironmentBuilder().build(pathEntries: ["/fixture"], homeDirectoryURL: path,
                explicitProxyEnvironment: [:]),
            agy: AntigravityQuotaQuery(processClient: process, locate: { URL(fileURLWithPath: "/fixture/agy") }, validateSignature: { _ in false },
                homeDirectoryURL: path), process: process)
        let sink = FirstChannel(outcome), system = SystemChannel(outcome)
        let alertsKey = ProviderPreferenceKey.quotaAlertsEnabled
        let chatKey = ProviderPreferenceKey.larkQuotaAlertChatID
        defaults.set(true, forKey: alertsKey)
        defaults.set("oc_test", forKey: chatKey)
        var channels = [QuotaAlertChannel(id: "lark", notifier: sink)]
        if slow && selection != .second { channels.append(.init(id: "system", notifier: system)) }
        let peerStore = PeerMarkerStore(previous: gate == .previous)
        let store: any QuotaAlertMarkerStore = holdReceipt || gate != nil ? peerStore : FakeQuotaAlertMarkerStore()
        let alerts = QuotaAlertService(channels: channels, markerStore: store, isAlertsEnabled: {
            UserDefaults(suiteName: suite)!.bool(forKey: alertsKey)
        })
        let change = outcome == .restoreChat ? ChatRoundTrip(defaults) : nil
        var resumeAtCurrent = false
        weak var running: WakeupCoordinator?
        var release: Task<Void, Never>?
        var reports: [QuotaAlertPayload] = [], checks = 0
        var samples: [Date] = [], arrivals: [Date] = []
        @MainActor func coordinator() async -> WakeupCoordinator {
            let model = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [target: cli],
                load: { .init() }, codexOnly: {
                    WakeupCatalog(codex: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))
                }, current: { t in
                    if resumeAtCurrent {
                        resumeAtCurrent = false
                        let before = await system.order
                        XCTAssertEqual(before, ["original"])
                        print("receipt current before release", before, "reports", reports.count)
                        await peerStore.gate.resumeReading()
                        await system.gate.waitUntilReadingIsBlocked()
                        let during = await system.order
                        XCTAssertEqual(during, ["original", "original", "held"])
                        XCTAssertTrue(reports.isEmpty)
                        print("receipt current returning", during, "reports", reports.count)
                    }
                    return await controller.currentWakeupData().map { WakeupReading($0, for: t) }
                },
                notify: { payload, destination in
                    XCTAssertEqual(destination, "oc_test")
                    reports.append(payload)
                    if holdReceipt {
                        print("receipt handoff", destination, payload.bodyLines, await system.order,
                              "calls", await process.launches.count, "checks", checks, "reports", reports.count)
                    }
                    if let gate {
                        let order = await system.order
                        let originals = await sink.payloads
                        print("handoff", gate, outcome, order, originals.count, payload.bodyLines)
                        XCTAssertTrue(order.contains(outcome == .unavailable ? "unavailable" : "held"))
                        XCTAssertEqual(originals.count, outcome == .slowRetry ? 3 : 2)
                    }
                    if outcome == .slowRetry { await sink.finishRetry() }
                    if slow { await system.received() }
                    return .accepted
                },
                guardedRefresh: { t, permit in
                    checks += 1
                    if checks == 1 && gate == .previous {
                        dates.set(instant(25))
                        await clock.advance(by: .seconds(25))
                        let result = await controller.send(.refresh(.manual(scope: .provider)))
                        XCTAssertEqual(result, .completed)
                        await peerStore.gate.waitUntilReadingIsBlocked()
                    }
                    let delta = checks == 1 ? (batch || selection == .second ? 2 : later - (gate == .previous ? 25 : 0)) : 3
                    dates.set(dates.read().addingTimeInterval(Double(delta)))
                    await clock.advance(by: .seconds(UInt64(delta)))
                    let result = await controller.recheckAfterWakeup { permit($0.map { WakeupReading($0, for: t) }) }
                    if let result {
                        arrivals.append(dates.read())
                        samples.append(result.fetchedAt)
                    }
                    if let gate, checks == 1 {
                        await peerStore.gate.waitUntilReadingIsBlocked()
                        print("recheck submitted", gate, result?.fetchedAt.timeIntervalSince1970 as Any, "current unmodified")
                        release = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(80))
                            switch outcome {
                            case .closedAlerts: defaults.set(false, forKey: alertsKey)
                            case .restoreChat: change?.restore()
                            case .revoke:
                                running?.preferences.enabled = false
                                running?.preferences.enabled = true
                            case .shutdown:
                                let start = ContinuousClock.now
                                await running?.shutdown()
                                let duration = start.duration(to: .now)
                                print("quit before release", duration)
                                XCTAssertLessThan(duration, .seconds(2))
                            default: break
                            }
                            print("external marker release", gate, outcome, "sent", reports.count)
                            XCTAssertTrue(reports.isEmpty)
                            await peerStore.gate.resumeReading()
                        }
                    } else if holdReceipt && checks == 1 {
                        await peerStore.gate.waitUntilReadingIsBlocked()
                        resumeAtCurrent = true
                        print("receipt recheck returning", await system.order, "checks", checks)
                    } else if slow && selection != .second && checks == 1 {
                        await system.gate.waitUntilReadingIsBlocked()
                    }
                    return result.map { WakeupReading($0, for: t) }
                }, now: { dates.read() }, pause: { await system.pause($0) })
            model.preferences.enabled = true
            model.preferences[target].windows = selection == .first ? [first] : selection == .second || mode == .single ? [peer] : [.fiveHour, .weekly]
            await controller.monitorWakeup(model)
            await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                                      destination: { UserDefaults(suiteName: suite)!.string(forKey: chatKey) })
            running = model
            await controller.monitorAlerts(alerts.makeFeed())
            return model
        }
        var model = await coordinator()
        change?.observe(model)
        dates.set(instant(-30))
        await controller.send(.start)
        var previous = -30
        var steps = !batch && !success ? [-30, start, later] : [-30, start]
        if !batch && selection == .second { steps.append(later) }
        if replacement && mode == .restart { steps.append(later + 30) }
        for offset in steps {
            dates.set(instant(offset))
            await clock.advance(by: .seconds(UInt64(offset - previous)))
            previous = offset
            let result = await controller.send(.refresh(.manual(scope: .provider)))
            XCTAssertEqual(result, .completed)
            if offset >= 0, let live = await controller.currentWakeupData() {
                samples.append(live.fetchedAt)
                arrivals.append(dates.read())
            }
            await controller.drainAlerts()
            await alerts.drainDeliveries()
            await model.drain()
            if gate != nil {
                await release?.value
                await controller.drainAlerts()
            }
            if slow {
                await alerts.drainDeliveries()
                await model.drain()
            }
            if mode == .restart && offset == start {
                await model.shutdown()
                model = await coordinator()
            }
        }
        let originals = await sink.payloads.filter { $0.title.contains("已重置") }
        let starts = await process.launches
        let saved = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: path))
        let signatures = saved.filter { !$0.key.hasPrefix("pair.") }.values.flatMap { $0 }.sorted()
        let reads = await reader.calls()
        let labels = model.history.map(\.trigger)
        let events = reports.map { $0.bodyLines.last ?? "" }
        let batches = await process.batches
        let boundaries = batches.map { $0.boundary.map { Int($0.timeIntervalSince1970) - base } }
        let rows = originals.map { $0.bodyLines.count }
        if let selection {
            let selected = selection == .second ? peer : first
            let missing = !replacement && mode != .checkKnown
            let wait = await system.waits
            print("selection", first, gap, mode, selection, "known", !missing, "rows", rows,
                  "launch", starts, "signatures", signatures, "checks", checks, "waits", wait, "result", events)
            if let gate {
                let order = await system.order
                let history = QuotaAlertReceipt.history(in: await store.loadMarkers())
                print("peer settled", gate, outcome, order, "lark", originals.count, "summaries", events.count,
                      "history", history.map { $0.channels.mapValues { $0.state.rawValue } })
                if outcome == .unavailable { XCTAssertEqual(history.first?.channels["system"]?.state, .denied) }
                if outcome == .rejected { XCTAssertEqual(history.first?.channels["lark"]?.state, .failed) }
                if outcome == .slowRetry { XCTAssertEqual(history.first?.channels["lark"]?.attempts, 2) }
                if outcome.closed {
                    XCTAssertTrue(events.isEmpty)
                    XCTAssertEqual(starts.count, 1)
                    XCTAssertEqual(checks, 1)
                    XCTAssertEqual(signatures.count, 1)
                    let time = DateFormatter()
                    time.locale = Locale(identifier: "zh_CN")
                    time.dateFormat = "M 月 d 日 HH:mm"
                    let expected = "5 小时刷新 \(time.string(from: instant(18_000))) · 下次周重置 \(time.string(from: instant(gap + 604_800)))"
                    if let change {
                        XCTAssertEqual(order, ["original", "original"])
                        XCTAssertEqual(originals.count, 1)
                        XCTAssertEqual(history.count, 2)
                        XCTAssertEqual(history.first?.channels["lark"]?.attempts, 0)
                        XCTAssertEqual(history.last?.channels["lark"]?.attempts, 1)
                        XCTAssertEqual(history.map { $0.channels["system"]?.attempts }, [1, 1])
                        try change.check("stored", in: model, expected: expected, full: true)
                    }
                    await model.shutdown()
                    let reopened = await coordinator()
                    await controller.drainAlerts()
                    await alerts.drainDeliveries()
                    await reopened.drain()
                    let count = await process.launches.count
                    XCTAssertEqual(count, 1)
                    XCTAssertTrue(reports.isEmpty)
                    if let change {
                        try change.check("reopened", in: reopened, expected: expected, full: true)
                        let replay = QuotaAlertReceipt.history(in: await store.loadMarkers())
                        let systemOrder = await system.order
                        let lark = await sink.payloads
                        XCTAssertEqual(replay.map(\.id), history.map(\.id))
                        XCTAssertEqual(systemOrder, order)
                        XCTAssertEqual(lark, originals)
                        XCTAssertEqual(checks, 1)
                        print("chat replay", gate, "system", systemOrder.count, "lark", lark.count,
                              "attempts", replay.map { $0.channels["lark"]?.attempts ?? -1 })
                    }
                    print("reopened", gate, outcome, "launches", count, "reports", reports.count)
                    await reopened.shutdown()
                    await alerts.shutdown()
                    return
                }
            }
            XCTAssertEqual(rows, batch ? [2] : outcome == .slowRetry ? [1, 1, 1] : [1, 1])
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(signatures.count, selection == .both ? 2 : 1)
            XCTAssertEqual(checks, missing && selected == .weekly ? 2 : 1)
            XCTAssertEqual(events.count, 1)
            let body = events.first ?? ""
            XCTAssertEqual(body.contains(" · "), gap <= 60)
            XCTAssertEqual(body.contains("下次周重置"), selected == .weekly || gap <= 60)
            XCTAssertEqual(body.contains("5 小时"), selected == .fiveHour || gap <= 60)
            XCTAssertEqual(body.contains("暂未返回时间"), missing && (selected == .weekly || gap <= 60))
            if !batch && selection == .second { XCTAssertEqual(batches.first?.observed, instant(later)) }
            await model.shutdown()
            await alerts.shutdown()
            return
        }
        let count = batch || passive ? 1 : 2
        XCTAssertEqual(rows, batch ? [2] : Array(repeating: 1, count: count))
        XCTAssertGreaterThanOrEqual(samples.count, count)
        let elapsed = arrivals.prefix(count).map { Int($0.timeIntervalSince(instant(start))) }.last
        let observed = samples.prefix(count).map { Int($0.timeIntervalSince(instant(start))) }.last
        XCTAssertEqual(elapsed, count == 1 ? 0 : later - start)
        XCTAssertEqual(observed, elapsed)
        if holdReceipt {
            let remaining = model.grants.announcements(for: target, destination: "oc_test")
            XCTAssertTrue(remaining.isEmpty)
            print("receipt settled", await system.order, "calls", starts.count, "checks", checks,
                  "reports", reports.count, "first", originals.map(\.bodyLines), "bodies", events,
                  "announcements", remaining.count)
        }
        let prefix = replacement ? "replacement" : "mapped"
        print("\(prefix) \(first) \(mode) gap=\(gap) elapsed=\(elapsed ?? -1) observed=\(observed ?? -1)",
              "persisted=\(boundaries) firstRows=\(rows) first=\(originals.count) reads=\(reads.rateLimitReads)",
              "launches=\(starts) signatures=\(signatures) checks=\(checks) labels=\(labels) reports=\(events)")
        XCTAssertEqual(originals.count, count)
        XCTAssertEqual(signatures.count, mode == .single || passive ? 1 : 2)
        if !batch {
            let initial = try XCTUnwrap(batches.first)
            XCTAssertEqual(initial.arrived, instant(start))
            XCTAssertEqual(initial.observed, instant(start))
            XCTAssertEqual(initial.boundary, [.rolling, .unanchored].contains(mode) && first == .weekly ? nil : instant(0))
        }
        let calls = gap > 60 && ![.single, .used, .changed].contains(mode) ? 2 : 1
        XCTAssertEqual(starts.count, calls)
        XCTAssertEqual(reports.count, calls)
        XCTAssertEqual(labels.contains("全量重置"), gap <= 60 && !passive && ![.rolling, .unanchored].contains(mode))
        XCTAssertEqual(reads.rateLimitReads, steps.count + checks)
        if replacement {
            let oldWeek = "reset:\(Double(base + 172_800))"
            let short = "reset:\(Double(base + 18_000 + (first == .fiveHour ? 0 : gap)))"
            let initial = first == .weekly ? oldWeek : short
            let next = first == .weekly ? short : oldWeek
            XCTAssertEqual(signatures, mode == .single ? [next] : [initial, next].sorted())
            if mode == .batchFailure || mode == .batch || !batch {
                XCTAssertEqual(starts.first, gap <= 60 && batch ? [initial, next].sorted() : [initial])
                if gap > 60 { XCTAssertEqual(starts.last, [initial, next].sorted()) }
            }
            if mode == .single || mode == .used { XCTAssertEqual(boundaries, [gap]) }
            if mode == .changed { XCTAssertEqual(boundaries, [0]) }
        }
        let waits = await system.waits
        if slow {
            let order = await system.order
            print("slow \(first) \(mode) gap=\(gap) order=\(order) waits=\(waits) bodies=\(events)")
            XCTAssertEqual(order, ["original", "original", "held", "followup", "released"] + (calls == 2 ? ["followup"] : []))
            let expected: [Duration] = mode == .check && first == .weekly ? [.seconds(2), .seconds(3)] : [.seconds(2)]
            let second: [Duration] = calls == 2 ? (mode == .check && peer == .weekly ? [.seconds(2), .seconds(3)] : [.seconds(2)]) : []
            XCTAssertEqual(waits, expected + second)
            if mode != .rolling {
                let format = DateFormatter()
                format.locale = Locale(identifier: "zh_CN")
                format.dateFormat = "M 月 d 日 HH:mm"
                let short = format.string(from: instant(18_000 + (first == .fiveHour ? 0 : gap)))
                let weekly = mode == .check ? "暂未返回时间" :
                    format.string(from: instant(604_800 + (first == .weekly ? 0 : gap)))
                if gap <= 60 {
                    XCTAssertEqual(events, ["5 小时刷新 \(short) · 下次周重置 \(weekly)"])
                } else {
                    let separate = ["5 小时下次刷新 \(short)", "下次周重置 \(weekly)"]
                    XCTAssertEqual(events, first == .fiveHour ? separate : Array(separate.reversed()))
                }
            }
        }
        if success {
            XCTAssertTrue(reports.allSatisfy { $0.title.contains("已回复") })
            XCTAssertEqual(events.contains { $0.contains(" · ") }, gap <= 60 && mode != .rolling && mode != .unchanged)
            if replacement || mode == .checkKnown {
                XCTAssertEqual(checks, calls)
                XCTAssertFalse(events.contains { $0.contains("暂未返回时间") })
            } else if mode == .batch || mode == .check {
                XCTAssertTrue(events.contains { $0.contains("下次周重置 暂未返回时间") })
                XCTAssertEqual(checks, mode == .check && first == .fiveHour && calls == 1 ? 1 : calls + 1)
            } else {
                XCTAssertEqual(checks, mode == .single && peer == .weekly ? 2 : 1)
            }
        } else {
            XCTAssertEqual(checks, 0)
            XCTAssertTrue(reports.allSatisfy { $0.title.contains("失败") })
            XCTAssertTrue(events.allSatisfy { $0.contains(mode == .timeout ? "超时" : "非零退出") })
        }
        await model.shutdown()
        await controller.send(.shutdown)
        await alerts.shutdown()
    }

    @MainActor
    func testCodexDedicatedReadCommitsBothOrderingsWithRemainingAllowance() async throws {
        for first in WakeupWindow.allCases {
            for delay in [60, 61] {
                let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
                let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
                defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: path) }
                let base = 1_800_000_000
                func instant(_ offset: Int) -> Date { Date(timeIntervalSince1970: Double(base + offset)) }
                let dates = ReadDates()
                let clock = TestClock(wallTime: instant(-30))
                let payloads = [-30, 0, delay, delay + 2].map { offset in
                    func window(_ kind: WakeupWindow, minutes: Int) -> String {
                        let start = first == kind ? 0 : delay
                        let end = base + start + (offset < start ? 0 : minutes * 60)
                        return #"{"usedPercent":\#(offset < start ? 72 : 0),"windowDurationMins":\#(minutes),"resetsAt":\#(end)}"#
                    }
                    return Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":\#(window(.fiveHour, minutes: 300)),"secondary":\#(window(.weekly, minutes: 10080))}}}"#.utf8)
                }
                let reader = FakeOpenAIAppServerReader(sourceIdentity: providerSource(),
                    accountResponses: Array(repeating: .success(accountJSON()), count: 5), rateLimitResponses: payloads.map { .success($0) })
                let adapter = OpenAIProviderAdapter(reader: reader, now: { dates.read() })
                let controller = try ProviderController(initialState: ProviderBootstrap.initialState(id: .openAI,
                    capabilities: adapter.capabilities, now: instant(-30)), initiallyEnabled: true, adapter: adapter,
                    cache: FakeProviderQuotaCache(), clock: clock, scheduler: RefreshScheduler(clock: clock),
                    policy: .init(cadence: .manualOnly, manualCooldown: .seconds(20), retryBackoff: [.seconds(30)], shutdownGrace: .seconds(2)))
                let runner = Blocked(), sink = FakeQuotaAlertNotifier(id: "lark")
                let alerts = QuotaAlertService(channels: [.init(id: "lark", notifier: sink)], markerStore: FakeQuotaAlertMarkerStore(),
                    isAlertsEnabled: { true })
                var sends = 0, checks = 0
                let model = WakeupCoordinator(defaults: defaults, ledgerURL: path, runners: [.openAICodex: runner],
                    load: { .init() }, codexOnly: {
                        WakeupCatalog(codex: Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list","supported_reasoning_levels":["low"]}]}"#.utf8))
                    }, current: { t in await controller.currentWakeupData().map { WakeupReading($0, for: t) } },
                    notify: { _, _ in sends += 1; return .accepted },
                    guardedRefresh: { t, permit in
                        checks += 1
                        dates.set(instant(checks == 1 ? delay : delay + 2))
                        await clock.advance(by: .seconds(UInt64(checks == 1 ? delay : 2)))
                        let result = await controller.recheckAfterWakeup { permit($0.map { WakeupReading($0, for: t) }) }
                        return result.map { WakeupReading($0, for: t) }
                    }, now: { dates.read() }, pause: { _ in })
                model.preferences.enabled = true
                model.preferences[.openAICodex].windows = [.weekly, .fiveHour]
                await controller.monitorWakeup(model)
                await alerts.attachWakeup(model, preferences: { WakeupPreferences.load(UserDefaults(suiteName: suite)!) },
                    destination: { "oc_test" })
                await controller.monitorAlerts(alerts.makeFeed())
                dates.set(instant(-30))
                await controller.send(.start)
                await controller.send(.refresh(.manual(scope: .provider)))
                dates.set(instant(0))
                await clock.advance(by: .seconds(30))
                await controller.send(.refresh(.manual(scope: .provider)))
                await controller.drainAlerts()
                await alerts.drainDeliveries()
                await model.drain()
                await controller.drainAlerts()
                await alerts.drainDeliveries()
                await model.drain()
                let calls = await runner.calls, originals = await sink.payloads.count, reads = await reader.calls()
                print("codex dedicated \(first) +\(delay) first=\(originals) reads=\(reads.rateLimitReads) calls=\(calls) checks=\(checks) sends=\(sends)")
                XCTAssertEqual(originals, 2)
                XCTAssertEqual(calls, delay == 60 ? 1 : 2)
                XCTAssertEqual(checks, calls)
                XCTAssertEqual(sends, calls)
                XCTAssertEqual(reads.rateLimitReads, 2 + calls)
                await controller.send(.shutdown)
            }
        }
    }

    func testOrdinaryReadRequiresLoginIsAComparisonBreakEvenWhenQuotaSucceeds() async throws {
        for mode in ["missing", "missingZero", "chatgpt", "apiKey", "noAuth"] {
            let sink = FakeQuotaAlertNotifier(id: "test")
            let store = FakeQuotaAlertMarkerStore(), source = providerSource()
            let prior = mode.hasPrefix("missing")
            var state = ProviderBootstrap.initialState(id: .openAI, capabilities: ControllerFixture.capabilities,
                                                       now: Date(timeIntervalSince1970: 8000))
            var conflicts = 0
            for index in 0...2 {
                let at = Date(timeIntervalSince1970: Double(8000 + index))
                let account = index == 1 ? accountJSON(requiresAuth: mode != "noAuth",
                    accountType: mode == "chatgpt" || mode == "apiKey" ? mode : nil) : accountJSON()
                let raw = index == 0 ? (mode == "missingZero" ? "null" : #"{"availableCount":0}"#)
                    : index == 2 ? #"{"availableCount":1}"# : (mode == "missingZero" ? #"{"availableCount":0}"# : "null")
                let limits = Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":20,"windowDurationMins":10080}}},"rateLimitResetCredits":\#(raw)}"#.utf8)
                let reader = FakeOpenAIAppServerReader(sourceIdentity: source, accountResponses: [.success(account)],
                                                       rateLimitResponses: [.success(limits)])
                let adapter = OpenAIProviderAdapter(reader: reader, now: { at })
                let event: ProviderEvent
                switch await adapter.read(scope: .provider) {
                case .success(let data): event = .refreshSucceeded(data)
                case .successPatch(let patch): event = .refreshPatchSucceeded(patch)
                case .failure(let error):
                    XCTAssertEqual(error.code, .authenticationRequired)
                    conflicts += 1
                    event = .refreshFailed(error)
                case .partial: return XCTFail("Unexpected partial fixture")
                }
                state = ProviderReducer.reduce(state: state, event: event, now: at)
                let service = QuotaAlertService(channels: [.init(id: "test", notifier: sink)], markerStore: store, isAlertsEnabled: { true })
                await service.receive(.init(revision: UInt64(index), isEnabled: true, phase: .running, state: state))
            }
            let alerts = await sink.payloads.count
            print("ordinary read \(mode) interrupted=\(conflicts) recovered=\(alerts)")
            XCTAssertEqual(conflicts, prior ? 1 : 0)
            XCTAssertEqual(alerts, prior ? 0 : 1)
        }
    }

    func testExplicitZeroViaAdapterAndReducerRecoversOnceAfterOmissionAndReopen() async throws {
        let store = FakeQuotaAlertMarkerStore(), sink = FakeQuotaAlertNotifier(id: "lark")
        let source = providerSource()
        var previous: ProviderState?
        for (index, raw) in [#"{"availableCount":0}"#, "null",
                             #"{"availableCount":1,"details":[{"id":"live","expiresAt":9000,"status":"available"}]}"#,
                             #"{"availableCount":1}"#].enumerated() {
            let at = Date(timeIntervalSince1970: Double(8000 + index))
            let value = Data(#"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":20,"windowDurationMins":10080}}},"rateLimitResetCredits":\#(raw)}"#.utf8)
            let reader = FakeOpenAIAppServerReader(sourceIdentity: source, accountResponses: [.success(accountJSON())],
                                                   rateLimitResponses: [.success(value)])
            let adapter = OpenAIProviderAdapter(reader: reader, now: { at })
            let event: ProviderEvent
            switch await adapter.read(scope: .provider) {
            case .success(let data): event = .refreshSucceeded(data)
            case .successPatch(let patch): event = .refreshPatchSucceeded(patch)
            default: return XCTFail("Expected usable response")
            }
            let state = ProviderReducer.reduce(state: previous ?? ProviderBootstrap.initialState(
                id: .openAI, capabilities: adapter.capabilities, now: at), event: event, now: at)
            previous = state
            XCTAssertEqual(state.lastGood?.resetEntitlements.count, index < 2 ? 0 : 1)
            XCTAssertEqual(state.lastGood?.observedZeroResetCredits, index == 0)
            let alerts = QuotaAlertService(channels: [.init(id: "lark", notifier: sink)], markerStore: store, isAlertsEnabled: { true })
            await alerts.receive(.init(revision: UInt64(index), isEnabled: true, phase: .running, state: state))
        }
        let messages = await sink.payloads
        XCTAssertEqual(messages.map(\.title), ["OpenAI 重置权益已恢复"])
        let history = QuotaAlertReceipt.history(in: try JSONEncoder().encode(await store.stored))
        XCTAssertEqual(history.first?.events?.first?.at, Date(timeIntervalSince1970: 9_000))
    }

    func testResetOmissionReplacesCompleteProductsButRetainsPriorResetStale() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 8_000)
        let source = providerSource()
        let firstPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 20, "windowDurationMins": 10080 }
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-5.3-Codex-Spark",
              "primary": { "usedPercent": 1, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": { "availableCount": 1, "details": null }
        }
        """#.utf8)
        let secondPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 30, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": null
        }
        """#.utf8)
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: source,
            accountResponses: [.success(accountJSON()), .success(accountJSON())],
            rateLimitResponses: [.success(firstPayload), .success(secondPayload)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { fetchedAt })

        guard case let .success(first) = await adapter.read(scope: .provider) else {
            return XCTFail("Explicit reset summary should be a complete success")
        }
        guard case let .successPatch(patch) = await adapter.read(scope: .provider) else {
            return XCTFail("Legal reset omission should be a success patch")
        }
        guard case let .replaceAll(replacements) = patch.productCollectionMutation else {
            return XCTFail("A complete quota surface must replace the product set")
        }
        XCTAssertEqual(replacements.map(\.sourceProductID), ["codex"])

        var state = ProviderBootstrap.initialState(
            id: .openAI,
            capabilities: adapter.capabilities,
            now: fetchedAt.addingTimeInterval(-1)
        )
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshSucceeded(first),
            now: fetchedAt
        )
        let patchAt = fetchedAt.addingTimeInterval(60)
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshPatchSucceeded(patch),
            now: patchAt
        )

        let committed = try XCTUnwrap(state.lastGood)
        XCTAssertEqual(committed.products.map(\.sourceProductID), ["codex"])
        XCTAssertEqual(try usedPercent(in: committed, productID: "codex"), Decimal(30))
        XCTAssertEqual(committed.resetEntitlements.first?.availableCount, Decimal(1))
        guard case let .stale(asOf, evaluatedAt) = try XCTUnwrap(
            committed.resetEntitlements.first
        ).state.freshness else {
            return XCTFail("The retained reset row must be stale")
        }
        XCTAssertEqual(asOf, fetchedAt)
        XCTAssertEqual(evaluatedAt, patchAt)
        XCTAssertEqual(state.freshness, .stale(asOf: fetchedAt, evaluatedAt: patchAt))
        XCTAssertNil(state.failure)

        let projection = LiveProviderProjectionMapper.map(state, now: patchAt)
        XCTAssertEqual(
            projection.partialDataState,
            Stage3PartialDataState(freshAsOf: fetchedAt, retainedStaleAsOf: fetchedAt)
        )
        let projectedMetrics = projection.products.flatMap(\.metrics)
        XCTAssertEqual(
            projectedMetrics.first { $0.title == "Codex" }?.dataState,
            .fresh(asOf: fetchedAt)
        )
        XCTAssertEqual(
            projectedMetrics.first { $0.value == .entitlement(availableCount: 1) }?.dataState,
            .stale(asOf: fetchedAt)
        )
    }

    func testValidResetCountWithMalformedDetailSucceedsAsCountOnly() async throws {
        let payload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 35, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": {
            "availableCount": 2,
            "details": [
              { "id": "broken", "status": "available", "expiresAt": "not-a-timestamp" }
            ]
          }
        }
        """#.utf8)
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON())],
            rateLimitResponses: [.success(payload)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        guard case let .success(data) = await adapter.read(scope: .provider) else {
            return XCTFail("Malformed optional detail must not downgrade a valid count")
        }
        let summary = try XCTUnwrap(data.resetEntitlements.first)
        XCTAssertEqual(summary.availableCount, Decimal(2))
        XCTAssertEqual(summary.details, [])

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "success")
        XCTAssertEqual(diagnostic.safeFields["invalid_reset_detail_count"], "1")
        XCTAssertEqual(diagnostic.safeFields["invalid_reset_summary_count"], "0")
    }

    func testMalformedResetSummaryReturnsValidBucketPatchWithoutClearingEntitlement() async {
        let payload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 35, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": { "availableCount": "opaque", "details": [] }
        }
        """#.utf8)
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON())],
            rateLimitResponses: [.success(payload)]
        )
        let adapter = OpenAIProviderAdapter(
            reader: reader,
            now: { Date(timeIntervalSince1970: 100) }
        )

        guard case let .partial(patch, failure) = await adapter.read(scope: .provider) else {
            return XCTFail("A malformed optional reset summary must not fail valid buckets")
        }
        XCTAssertEqual(failure.code, .schemaMismatch)
        XCTAssertEqual(failure.retryClass, .backoff)
        XCTAssertEqual(failure.recovery, .retry)
        XCTAssertEqual(patch.updatedProducts.map(\.sourceProductID), ["codex"])
        XCTAssertNil(patch.resetEntitlements)
        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.safeFields["invalid_reset_summary_count"], "1")
    }

    func testMalformedResetSummaryStillReplacesCompleteProductSurface() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 8_000)
        let initialPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 20, "windowDurationMins": 10080 }
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-5.3-Codex-Spark",
              "primary": { "usedPercent": 1, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": { "availableCount": 1, "details": null }
        }
        """#.utf8)
        let malformedResetPayload = Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 35, "windowDurationMins": 10080 }
            }
          },
          "rateLimitResetCredits": { "availableCount": "opaque", "details": [] }
        }
        """#.utf8)
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON()), .success(accountJSON())],
            rateLimitResponses: [.success(initialPayload), .success(malformedResetPayload)]
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { fetchedAt })

        guard case let .success(initial) = await adapter.read(scope: .provider) else {
            return XCTFail("Expected complete initial quota")
        }
        guard case let .partial(patch, failure) = await adapter.read(scope: .provider) else {
            return XCTFail("Malformed reset summary must remain a retryable partial")
        }
        guard case let .replaceAll(replacements) = patch.productCollectionMutation else {
            return XCTFail("A complete quota surface must replace stale products")
        }
        XCTAssertEqual(replacements.map(\.sourceProductID), ["codex"])
        XCTAssertNil(patch.resetEntitlements)
        XCTAssertEqual(failure.retryClass, .backoff)

        var state = ProviderBootstrap.initialState(
            id: .openAI,
            capabilities: adapter.capabilities,
            now: fetchedAt.addingTimeInterval(-1)
        )
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshSucceeded(initial),
            now: fetchedAt
        )
        let partialAt = fetchedAt.addingTimeInterval(60)
        state = ProviderReducer.reduce(
            state: state,
            event: .refreshPartiallySucceeded(patch, failure),
            now: partialAt
        )

        let committed = try XCTUnwrap(state.lastGood)
        XCTAssertEqual(committed.products.map(\.sourceProductID), ["codex"])
        XCTAssertEqual(try usedPercent(in: committed, productID: "codex"), Decimal(35))
        XCTAssertEqual(committed.resetEntitlements.first?.availableCount, Decimal(1))
        guard case .fresh = try XCTUnwrap(committed.products.first).state.freshness else {
            return XCTFail("Current Codex data must remain fresh")
        }
        guard case .stale = try XCTUnwrap(committed.resetEntitlements.first).state.freshness else {
            return XCTFail("Only the retained reset row should be stale")
        }
        XCTAssertEqual(state.freshness, .stale(asOf: fetchedAt, evaluatedAt: partialAt))
    }

    func testDiscoverUsesTypedAccountFieldForAuthenticationWithoutNotEntitled() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON(requiresAuth: true, accountType: nil))],
            rateLimitResponses: []
        )
        let adapter = OpenAIProviderAdapter(reader: reader, now: { Date(timeIntervalSince1970: 42) })

        let result = await adapter.discover()
        guard case let .success(discovery) = result else {
            return XCTFail("Expected typed requires-login discovery")
        }
        guard case .requiresLogin = discovery.connection else {
            return XCTFail("Expected requiresLogin connection")
        }
        guard case .warning = discovery.authentication else {
            return XCTFail("Expected warning authentication evidence")
        }
        XCTAssertNil(discovery.presence)
        XCTAssertNil(discovery.resolvedPresence)

        let calls = await reader.calls()
        XCTAssertEqual(calls.accountReads, 1)
        XCTAssertEqual(calls.rateLimitReads, 0)
    }

    func testDiscoverTreatsHealthyChatGPTAccountAsConnectedWhenProviderRequiresOpenAIAuth() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [
                .success(accountJSON(requiresAuth: true, accountType: "chatgpt"))
            ],
            rateLimitResponses: []
        )
        let adapter = OpenAIProviderAdapter(
            reader: reader,
            now: { Date(timeIntervalSince1970: 43) }
        )

        let result = await adapter.discover()
        guard case let .success(discovery) = result else {
            return XCTFail("Expected healthy ChatGPT discovery")
        }
        XCTAssertEqual(discovery.connection, .connected)
        guard case .healthy = discovery.authentication else {
            return XCTFail("Expected healthy authentication")
        }
        XCTAssertEqual(discovery.presence, .entitled)
        guard case .some(.entitled) = discovery.resolvedPresence else {
            return XCTFail("Expected authoritative entitlement from the account payload")
        }

        let diagnostic = await adapter.diagnosticSnapshot()
        XCTAssertEqual(diagnostic.diagnosticCode, "openai.discover.success")
        XCTAssertEqual(diagnostic.safeFields["last_outcome"], "success")
    }

    func testDiscoverTreatsHealthyAPIKeyAccountAsConnectedWhenProviderRequiresOpenAIAuth() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [
                .success(accountJSON(requiresAuth: true, accountType: "apiKey"))
            ],
            rateLimitResponses: []
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        let result = await adapter.discover()
        guard case let .success(discovery) = result else {
            return XCTFail("Expected healthy API-key discovery")
        }
        XCTAssertEqual(discovery.connection, .connected)
        guard case .healthy = discovery.authentication else {
            return XCTFail("Expected healthy authentication")
        }
        XCTAssertEqual(discovery.presence, .entitled)
        guard case .some(.entitled) = discovery.resolvedPresence else {
            return XCTFail("Expected authoritative entitlement from the account payload")
        }
    }

    func testDiscoverWithoutAccountDoesNotRequestLoginWhenActiveProviderNeedsNoOpenAIAuth() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.success(accountJSON(requiresAuth: false, accountType: nil))],
            rateLimitResponses: []
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        let result = await adapter.discover()
        guard case let .success(discovery) = result else {
            return XCTFail("Expected successful provider-neutral discovery")
        }
        XCTAssertEqual(discovery.connection, .connected)
        guard case .healthy = discovery.authentication else {
            return XCTFail("An active provider that needs no OpenAI auth is not a login failure")
        }
        XCTAssertNil(discovery.presence)
        XCTAssertNil(discovery.resolvedPresence)
    }

    func testDiscoverDoesNotClassifyFailureFromErrorText() async {
        let failure = ProviderFailure(
            code: .serviceUnavailable,
            retryClass: .backoff,
            userMessageKey: "requires login expired auth",
            diagnosticCode: "fixture.requires-login-looking-text",
            recovery: .retry
        )
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [.failure(failure)],
            rateLimitResponses: []
        )
        let adapter = OpenAIProviderAdapter(reader: reader)

        let result = await adapter.discover()
        XCTAssertEqual(result, .failure(failure))
    }

    func testLoginHonorsCapabilityButNeverInvokesReaderOrLoginTransport() async {
        let reader = FakeOpenAIAppServerReader(
            sourceIdentity: providerSource(),
            accountResponses: [],
            rateLimitResponses: []
        )
        let capabilities = ProviderCapabilities(
            contractVersion: "usage-butler-provider-contract-v0.8",
            loginMethod: .oauth,
            hasOfficialDocumentation: true,
            allowsExecutableSelection: true
        )
        let adapter = OpenAIProviderAdapter(reader: reader, capabilities: capabilities)

        guard case let .failure(unwired) = await adapter.login(method: .oauth) else {
            return XCTFail("Expected explicitly unwired login")
        }
        XCTAssertEqual(unwired.diagnosticCode, "openai.login.not_wired")
        XCTAssertEqual(unwired.recovery, .openOfficialDocumentation)

        guard case let .failure(unsupported) = await adapter.login(method: .sso) else {
            return XCTFail("Expected capability mismatch")
        }
        XCTAssertEqual(unsupported.diagnosticCode, "openai.login.unsupported_method")

        let calls = await reader.calls()
        XCTAssertEqual(calls.accountReads, 0)
        XCTAssertEqual(calls.rateLimitReads, 0)
        XCTAssertEqual(calls.shutdowns, 0)
    }

    private func usedPercent(in data: ProviderQuotaData, productID: String) throws -> Decimal {
        let product = try XCTUnwrap(data.products.first { $0.sourceProductID == productID })
        let metric = try XCTUnwrap(product.metrics.first)
        guard case let .percent(percent) = metric.value else {
            XCTFail("Expected percent metric")
            return 0
        }
        return percent.sourceValue
    }

    private func providerSource() -> ProviderSourceIdentity {
        ProviderSourceIdentity(
            providerID: .openAI,
            adapterID: "openai.codex-app-server",
            executableIdentity: "selected-codex-v1",
            cliVersion: "0.147.0",
            schemaVersion: "account-rate-limits-v1",
            contractVersion: "usage-butler-provider-contract-v0.8"
        )
    }

    private func accountJSON(
        requiresAuth: Bool = false,
        accountType: String? = "chatgpt"
    ) -> Data {
        let account: String
        switch accountType {
        case .none:
            account = "null"
        case .some("chatgpt"):
            account = #"{"type":"chatgpt","planType":"pro"}"#
        case let .some(type):
            account = #"{"type":"\#(type)"}"#
        }
        return Data(
            #"{"account":\#(account),"requiresOpenaiAuth":\#(requiresAuth)}"#.utf8
        )
    }

    private func fullRateLimitsJSON(codexUsed: Int, sparkUsed: Int) -> Data {
        Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": {
                "usedPercent": \#(codexUsed),
                "windowDurationMins": 10080,
                "resetsAt": 1786846755
              },
              "planType": "pro",
              "credits": { "hasCredits": true, "unlimited": false, "balance": "12.5" }
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-5.3-Codex-Spark",
              "primary": {
                "usedPercent": \#(sparkUsed),
                "windowDurationMins": 10080,
                "resetsAt": 1786880818
              },
              "planType": "pro"
            }
          },
          "rateLimitResetCredits": { "availableCount": 0, "details": [] }
        }
        """#.utf8)
    }

    private func malformedSparkJSON(codexUsed: Int) -> Data {
        Data(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": {
                "usedPercent": \#(codexUsed),
                "windowDurationMins": 10080,
                "resetsAt": 1786846755
              },
              "planType": "pro"
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-5.3-Codex-Spark",
              "primary": {
                "usedPercent": "malformed",
                "windowDurationMins": 10080,
                "resetsAt": 1786880818
              },
              "planType": "pro"
            }
          }
        }
        """#.utf8)
    }
}

private struct FakeOpenAIReaderCalls: Equatable, Sendable {
    let accountReads: Int
    let rateLimitReads: Int
    let shutdowns: Int
}

private actor FakeOpenAIAppServerReader: OpenAIAppServerReader {
    nonisolated let sourceIdentity: ProviderSourceIdentity

    private var accountResponses: [Result<Data, ProviderFailure>]
    private var rateLimitResponses: [Result<Data, ProviderFailure>]
    private let quotaGate: TestClock?
    private let accountGate: TestClock?
    private var accountReadCount = 0
    private var rateLimitReadCount = 0
    private var shutdownCount = 0

    init(
        sourceIdentity: ProviderSourceIdentity,
        accountResponses: [Result<Data, ProviderFailure>],
        rateLimitResponses: [Result<Data, ProviderFailure>],
        quotaGate: TestClock? = nil,
        accountGate: TestClock? = nil
    ) {
        self.quotaGate = quotaGate
        self.accountGate = accountGate
        self.sourceIdentity = sourceIdentity
        self.accountResponses = accountResponses
        self.rateLimitResponses = rateLimitResponses
    }

    func readAccount() async -> Result<Data, ProviderFailure> {
        accountReadCount += 1
        guard !accountResponses.isEmpty else {
            return .failure(Self.exhaustedFailure(operation: "account"))
        }
        let result = accountResponses.removeFirst()
        // Arm only after the account transport has a response. The old code
        // stops in the quota RPC. If skipped, stop in the controller's next
        // clock read, before normal completion and recheck permission checks.
        if accountReadCount == 3, let quotaGate { await quotaGate.blockNextReading() }
        if let accountGate { _ = await accountGate.reading() }
        return result
    }

    func readRateLimits() async -> Result<Data, ProviderFailure> {
        rateLimitReadCount += 1
        guard !rateLimitResponses.isEmpty else {
            return .failure(Self.exhaustedFailure(operation: "rate_limits"))
        }
        let result = rateLimitResponses.removeFirst()
        if let quotaGate { _ = await quotaGate.reading() }
        return result
    }

    func shutdown() async {
        shutdownCount += 1
    }

    func calls() -> FakeOpenAIReaderCalls {
        FakeOpenAIReaderCalls(
            accountReads: accountReadCount,
            rateLimitReads: rateLimitReadCount,
            shutdowns: shutdownCount
        )
    }

    private static func exhaustedFailure(operation: String) -> ProviderFailure {
        ProviderFailure(
            code: .protocolViolation,
            retryClass: .never,
            userMessageKey: "fixture.exhausted",
            diagnosticCode: "fixture.\(operation).exhausted",
            recovery: nil
        )
    }
}
