import XCTest
import UsageButlerCore
import UsageButlerDomain
import UsageButlerProviders

final class UnifiedQuotaAlertTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_787_000_000)
    let week: TimeInterval = 604_800

    func grok(_ offset: TimeInterval, _ cycle: Int, used: Int, account: String = "fixture-A") throws -> ProviderProjection {
        let iso = ISO8601DateFormatter()
        let begin = start.addingTimeInterval(Double(cycle) * week)
        let body = """
        {"availability":"available","weeklyIncludedStatus":{"status":"metered"},"weeklyIncludedUsage":{"usedCents":\(used),"budgetCents":1000,"periodStart":"\(iso.string(from: begin))","resetsAt":"\(iso.string(from: begin.addingTimeInterval(week)))"}}
        """
        return QuotaAlertFixture.projection(lastGood: try GrokSharedQuotaMapper.map(
            Data(body.utf8), fetchedAt: start.addingTimeInterval(offset), sessionScope: account))
    }

    func testGrokHealthyWeekRolloverSurvivesRelaunchAndAlertsOnce() async throws {
        let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        func service() -> QuotaAlertService {
            QuotaAlertService(channels: [.init(id: "lark", notifier: channel)], markerStore: store, isAlertsEnabled: { true })
        }
        await service().receive(try grok(week - 60, 0, used: 370))
        let next = service()
        await next.receive(try grok(week + 60, 1, used: 40))
        await next.receive(try grok(week + 300, 1, used: 60))
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["Grok 周额度已重置"])
        XCTAssertTrue(messages.first?.bodyLines.first?.hasPrefix("剩余 96% · 下次重置 ") == true)
    }

    func testAccountSwitchOutOfOrderAndUnknownWindowDoNotReset() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark)], markerStore: store, isAlertsEnabled: { true })
        await service.receive(try grok(week - 60, 0, used: 990))
        await service.receive(try grok(week + 20, 1, used: 0, account: "fixture-B"))
        await service.receive(try grok(week + 30, 1, used: 10, account: "fixture-B"))
        await service.receive(try grok(week - 30, 0, used: 1000))
        let messages = await lark.payloads
        XCTAssertTrue(messages.isEmpty)
    }

    func testGrokExhaustionAndSameWindowRefillAreDistinctFromReset() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark)], markerStore: store,
                                       unavailableChannels: ["system"], isAlertsEnabled: { true })
        for (t, used) in [(60, 1000), (120, 1000), (180, 450)] {
            await service.receive(try grok(Double(t), 0, used: used))
        }
        let messages = await lark.payloads
        XCTAssertEqual(messages.map(\.title), ["Grok 周额度已用完", "Grok 周额度已恢复"])
        let saved = await store.stored
        let receipts = QuotaAlertReceipt.history(in: try JSONEncoder().encode(saved))
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.allSatisfy { $0.channels["lark"]?.state == .accepted && $0.channels["system"]?.state == .unavailable })
        XCTAssertFalse(messages.flatMap(\.bodyLines).contains { $0.contains("source-cents") })
    }

    func testCodexRefillBeforeSameBoundaryIsRecovery() async {
        let channel = FakeQuotaAlertNotifier(id: "lark")
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: channel)], markerStore: FakeQuotaAlertMarkerStore(), isAlertsEnabled: { true })
        for (dt, left) in [(0, 0), (300, 100)] {
            let data = QuotaAlertFixture.openAIWeeklyQuotaData(remainingPercent: Decimal(left), fetchedAt: start.addingTimeInterval(Double(dt)), resetAt: start.addingTimeInterval(week))
            await service.receive(QuotaAlertFixture.projection(lastGood: data))
        }
        let messages = await channel.payloads
        XCTAssertEqual(messages.map(\.title), ["Codex 周额度已用完", "Codex 周额度已恢复"])
    }

    func testMiniMaxAndArkReadTheirOwnWindowSemantics() async {
        for provider in [ProviderID.miniMax, .ark] {
            let channel = FakeQuotaAlertNotifier(id: "lark")
            let service = QuotaAlertService(channels: [.init(id: "lark", notifier: channel)], markerStore: FakeQuotaAlertMarkerStore(), isAlertsEnabled: { true })
            let agent = provider == .ark
            let product = agent ? "coding-plan" : "token-plan"
            let source = ProviderSourceIdentity(providerID: provider, adapterID: "fixture", executableIdentity: "", cliVersion: "", schemaVersion: "", contractVersion: "")
            let identity = MetricSourceIdentity(providerID: provider, sourceProductID: product, sourceBucketID: agent ? "weekly" : "general.weekly", sourceMetricID: "percent")
            for (dt, period, used) in [(week - 30, 0, 70), (week + 10, 1, agent ? 70 : 10), (2 * week + 10, 2, 5)] {
                let at = start.addingTimeInterval(dt), begin = start.addingTimeInterval(Double(period) * week), end = begin.addingTimeInterval(week)
                let state = QuotaNodeState.authoritativeData(asOf: at)
                let metric = QuotaMetric(id: .init(sourceIdentity: identity), sourceMetricID: "percent", sourceLabel: "general",
                    window: .init(kind: .weekly, duration: week, startsAt: agent ? nil : begin, endsAt: end,
                                  timeEvent: .init(kind: agent ? .refresh : .reset, occursAt: end)),
                    value: .percent(.init(sourceValue: Decimal(used), sourceDirection: .used)), sourceStatus: nil,
                    provenance: .init(sourceIdentity: identity, providerSource: source, fetchedAt: at), state: state)
                let data = ProviderQuotaData(providerID: provider, source: source, fetchedAt: at, products: [
                    .init(id: .init(providerID: provider, sourceProductID: product), sourceProductID: product, titleKey: "", canonicalOrder: 0, planLevel: nil, state: state, metrics: [metric])
                ], balances: [], resetEntitlements: [])
                await service.receive(QuotaAlertFixture.projection(lastGood: data))
            }
            let messages = await channel.payloads
            XCTAssertEqual(messages.count, agent ? 1 : 0)
            XCTAssertTrue(messages.allSatisfy { $0.title.hasSuffix("周额度已重置") })
            if agent { XCTAssertTrue(messages.last?.bodyLines.first?.contains("下次刷新") == true) }
        }
    }

    func testDisabledGrokEstablishesNewBaselineAndMissingStartIsSilent() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark)], markerStore: store, isAlertsEnabled: { true })
        let before = try grok(week - 60, 0, used: 200)
        await service.receive(before)
        await service.receive(QuotaAlertFixture.projection(lastGood: before.state.lastGood, isEnabled: false))
        await service.receive(try grok(week + 40, 1, used: 10))
        let bytes = Data(#"{"availability":"available","weeklyIncludedStatus":{"status":"metered"},"weeklyIncludedUsage":{"usedCents":5,"budgetCents":1000,"resetsAt":"2030-01-01T00:00:00Z"}}"#.utf8)
        let incomplete = try GrokSharedQuotaMapper.map(bytes, fetchedAt: start.addingTimeInterval(2 * week + 60), sessionScope: "fixture-A")
        await service.receive(QuotaAlertFixture.projection(lastGood: incomplete))
        let messages = await lark.payloads
        XCTAssertTrue(messages.isEmpty)
    }

    func testAmbiguousLarkAndAcceptedSystemSurviveRelaunchWithoutReplay() async throws {
        let system = FakeQuotaAlertNotifier(id: "system"), lark = AmbiguousChannel(), store = FakeQuotaAlertMarkerStore()
        func service() -> QuotaAlertService {
            .init(channels: [.init(id: "system", notifier: system), .init(id: "lark", notifier: lark)], markerStore: store, isAlertsEnabled: { true })
        }
        let zero = try grok(60, 0, used: 1000)
        await service().receive(zero)
        let next = service()
        await next.receive(zero)
        await next.receive(try grok(30, 0, used: 0))
        await next.receive(try grok(120, 0, used: 1000))
        let saved = await store.stored, requests = await lark.calls
        let receipts = QuotaAlertReceipt.history(in: try JSONEncoder().encode(saved))
        XCTAssertEqual(requests, 1); XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts.first?.channels["system"]?.state, .accepted)
        XCTAssertEqual(receipts.first?.channels["lark"]?.state, .unconfirmed)
        XCTAssertEqual(receipts.first?.channels["lark"]?.attempts, 1)
    }

    func testCodexDiagnosticsKeepOnlyPhaseAndInteger() throws {
        let rpc = try XCTUnwrap(ProviderDiagnosticEvent.RPC("openai.transport.rate_limits.rpc_error.-32603"))
        XCTAssertEqual(rpc.code, -32603); XCTAssertEqual(rpc.phase, .rate_limits)
        XCTAssertNil(ProviderDiagnosticEvent.RPC("openai.transport.account.rpc_error.-1.raw-message"))
        XCTAssertNil(ProviderDiagnosticEvent.RPC("openai.transport.user.rpc_error.-1"))
    }
}

private actor AmbiguousChannel: QuotaAlertNotifier {
    var calls = 0
    func prepare() async {}
    func send(_ payload: QuotaAlertPayload) async -> Result<Void, ProviderFailure> {
        calls += 1
        return .failure(.init(code: .timedOut, retryClass: .backoff, userMessageKey: "fixture", diagnosticCode: "fixture.timeout", recovery: .retry))
    }
}
