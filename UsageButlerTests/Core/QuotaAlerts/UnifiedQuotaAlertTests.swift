import XCTest
@testable import UsageButlerCore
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

    func testArkCodingRequiresReplenishmentEvenWithExplicitStartAndMixedPlans() async {
        for explicit in [false, true] {
            let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
            let service = QuotaAlertService(channels: [.init(id: "lark", notifier: channel)],
                markerStore: store, isAlertsEnabled: { true })
            let source = ProviderSourceIdentity(providerID: .ark, adapterID: "fixture", executableIdentity: "", cliVersion: "", schemaVersion: "", contractVersion: "")
            for (index, used) in [70, 70, 15].enumerated() {
                let begin = start.addingTimeInterval(Double(index) * week), end = begin.addingTimeInterval(week)
                let at = begin.addingTimeInterval(10), state = QuotaNodeState.authoritativeData(asOf: at)
                let products = ["coding-plan", "agent-plan"].map { product -> QuotaProductData in
                    let key = MetricSourceIdentity(providerID: .ark, sourceProductID: product, sourceBucketID: "weekly", sourceMetricID: "percent")
                    let metric = QuotaMetric(id: .init(sourceIdentity: key), sourceMetricID: "percent", sourceLabel: "weekly",
                        window: .init(kind: .weekly, duration: week, startsAt: explicit ? begin : nil, endsAt: end,
                                      timeEvent: .init(kind: product == "coding-plan" ? .refresh : .reset, occursAt: end)),
                        value: .percent(.init(sourceValue: Decimal(used), sourceDirection: .used)), sourceStatus: nil,
                        provenance: .init(sourceIdentity: key, providerSource: source, fetchedAt: at), state: state)
                    return .init(id: .init(providerID: .ark, sourceProductID: product), sourceProductID: product, titleKey: "",
                                 canonicalOrder: 0, planLevel: nil, state: state, metrics: [metric])
                }
                let data = ProviderQuotaData(providerID: .ark, source: source, fetchedAt: at, products: products, balances: [], resetEntitlements: [])
                await service.receive(QuotaAlertFixture.projection(lastGood: data))
            }
            let messages = await channel.payloads
            let receipts = QuotaAlertReceipt.history(in: await store.stored)
            print("ark start=\(explicit) messages=\(messages.map(\.title)) actions=\(receipts.map { $0.events?.map(\.action.rawValue) ?? [] })")
            XCTAssertEqual(messages.map(\.bodyLines.count), [1, 2])
            XCTAssertTrue(messages.allSatisfy { $0.title.hasSuffix("已重置") })
            XCTAssertEqual(receipts.last?.events?.map(\.action), [.reset])
            XCTAssertEqual(receipts.first?.events?.map(\.action), [.refresh, .reset])
            XCTAssertTrue(messages.last?.bodyLines.first?.contains("下次刷新") == true)
        }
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

    func testAntigravityGroupsShareDeliveryAndDoNotReplayAcrossRelaunch() async throws {
        let notifier = FakeQuotaAlertNotifier(id: "lark")
        let store = FakeQuotaAlertMarkerStore()
        let boundary: TimeInterval = week
        func service() -> QuotaAlertService {
            .init(channels: [.init(id: "lark", notifier: notifier)], markerStore: store, isAlertsEnabled: { true })
        }
        await service().receive(.snapshot(try antigravity(at: boundary - 60, reset: boundary, fraction: "0.37")))
        let next = service()
        await next.receive(.snapshot(try antigravity(at: boundary + 30, reset: boundary + week, fraction: "0.96")))
        await service().receive(.snapshot(try antigravity(at: boundary + 60, reset: boundary + week, fraction: "0.94")))
        let payloads = await notifier.payloads
        XCTAssertEqual(payloads.map(\.title), ["Antigravity 2 项额度已重置"])
        let receipts = QuotaAlertReceipt.history(in: try JSONEncoder().encode(await store.stored))
        XCTAssertEqual(receipts.first?.events?.map(\.metric), ["Gemini 周额度", "Claude 和 GPT 周额度"])
        XCTAssertEqual(receipts.first?.events?.map(\.at), Array(repeating: start.addingTimeInterval(boundary + week), count: 2))
        XCTAssertEqual(payloads.first?.bodyLines.count, 2)
        XCTAssertTrue(payloads.first?.bodyLines.first?.hasPrefix("Antigravity Gemini 周额度 · 剩余 96%") == true)
        XCTAssertTrue(payloads.first?.bodyLines.last?.hasPrefix("Antigravity Claude 和 GPT 周额度 · 剩余 96%") == true)
    }

    func testAntigravityIgnoresChangedFutureBoundaryUnknownAndClearedBaseline() async throws {
        let notifier = FakeQuotaAlertNotifier(id: "lark")
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: notifier)],
                                       markerStore: FakeQuotaAlertMarkerStore(), isAlertsEnabled: { true })
        await service.receive(.snapshot(try antigravity(at: 60, reset: week, fraction: "0.2")))
        await service.receive(.snapshot(try antigravity(at: 90, reset: 2 * week, fraction: "0.99")))
        await service.receive(.snapshot(try antigravity(at: week + 60, reset: 2 * week, fraction: "null")))
        await service.receive(.snapshot(try antigravity(at: week + 120, reset: nil, fraction: "1")))
        await service.receive(.invalidate)
        await service.receive(.snapshot(try antigravity(at: 2 * week + 60, reset: 3 * week, fraction: "1")))
        let payloads = await notifier.payloads
        XCTAssertTrue(payloads.isEmpty)
    }

    func testAntigravityReachedZeroBeforeRefillAndNextWindowOpensAtZero() throws {
        for offset: Double in [-61, -60, 0, 60, 61] {
            var markers = [String: String]()
            for (at, end, value, expected) in [(10.0, 100.0, "0", 0), (40, 100, "0.2", 0),
                (101, 18_100 + offset, "0", 0), (102, 18_100 + offset, "0.7", abs(offset) <= 60 ? 1 : 0),
                (103, 18_100 + offset, "0.8", 0)] {
                let sample = try antigravity(at: at, reset: end, fraction: value, window: .fiveHour, claudeFraction: "0.9")
                XCTAssertEqual(QuotaWindowObservation.antigravityResets(sample, into: &markers).count, expected)
            }
        }
    }

    func testAntigravityFiveHourRolloverWithRemainingQuotaIsSilent() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark"), system = FakeQuotaAlertNotifier(id: "system")
        let store = FakeQuotaAlertMarkerStore()
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark), .init(id: "system", notifier: system)],
                                       markerStore: store, isAlertsEnabled: { true })
        let fiveHours: TimeInterval = 5 * 3600
        for (at, reset, fraction) in [(fiveHours - 60, fiveHours, "0.000001"),
                                      (fiveHours + 30, 2 * fiveHours, "0.997"),
                                      (2 * fiveHours + 30, 3 * fiveHours, "1"),
                                      (3 * fiveHours + 30, 4 * fiveHours, "1")] {
            await service.receive(.snapshot(try antigravity(at: at, reset: reset, fraction: fraction, window: .fiveHour)))
        }
        let larkPayloads = await lark.payloads, systemPayloads = await system.payloads
        let saved = await store.stored
        XCTAssertTrue(larkPayloads.isEmpty)
        XCTAssertTrue(systemPayloads.isEmpty)
        XCTAssertTrue(QuotaAlertReceipt.history(in: try JSONEncoder().encode(saved)).isEmpty)
    }

    func testAntigravityFiveHourResetsOnlyExhaustedGroupOnceAfterRelaunch() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark"), system = FakeQuotaAlertNotifier(id: "system")
        let store = FakeQuotaAlertMarkerStore()
        func service() -> QuotaAlertService {
            .init(channels: [.init(id: "lark", notifier: lark), .init(id: "system", notifier: system)],
                  markerStore: store, isAlertsEnabled: { true })
        }
        let fiveHours: TimeInterval = 5 * 3600
        let first = service()
        await first.receive(.snapshot(try antigravity(at: fiveHours - 120, reset: fiveHours, fraction: "1", window: .fiveHour, claudeFraction: "0")))
        await first.receive(.snapshot(try antigravity(at: fiveHours - 60, reset: fiveHours, fraction: "1", window: .fiveHour)))
        await service().receive(.snapshot(try antigravity(at: fiveHours + 30, reset: 2 * fiveHours, fraction: "1", window: .fiveHour, claudeFraction: "0")))
        await service().receive(.snapshot(try antigravity(at: fiveHours + 60, reset: 2 * fiveHours, fraction: "1", window: .fiveHour)))
        await service().receive(.snapshot(try antigravity(at: fiveHours + 120, reset: 2 * fiveHours, fraction: "1", window: .fiveHour)))
        let larkPayloads = await lark.payloads, systemPayloads = await system.payloads
        let title = "Antigravity Claude 和 GPT 5 小时额度已重置"
        XCTAssertEqual(larkPayloads.map(\.title), [title])
        XCTAssertEqual(systemPayloads.map(\.title), [title])
        let saved = await store.stored
        let receipts = QuotaAlertReceipt.history(in: try JSONEncoder().encode(saved))
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts.first?.channels["lark"]?.state, .accepted)
        XCTAssertEqual(receipts.first?.channels["system"]?.state, .accepted)
    }

    func testAntigravityFiveHourExhaustionDoesNotReplayAcrossSkippedWindow() async throws {
        let lark = FakeQuotaAlertNotifier(id: "lark")
        let service = QuotaAlertService(channels: [.init(id: "lark", notifier: lark)],
                                       markerStore: FakeQuotaAlertMarkerStore(), isAlertsEnabled: { true })
        let fiveHours: TimeInterval = 5 * 3600
        await service.receive(.snapshot(try antigravity(at: fiveHours - 60, reset: fiveHours, fraction: "0", window: .fiveHour)))
        await service.receive(.snapshot(try antigravity(at: 2 * fiveHours + 30, reset: 3 * fiveHours, fraction: "1", window: .fiveHour)))
        let payloads = await lark.payloads
        XCTAssertTrue(payloads.isEmpty)
    }

    private func antigravity(at: TimeInterval, reset: TimeInterval?, fraction: String,
                             window: AntigravityQuotaSnapshot.Window = .weekly,
                             claudeFraction: String? = nil) throws -> AntigravityQuotaSnapshot {
        let formatter = ISO8601DateFormatter()
        let resetField = reset.map { "\"\(formatter.string(from: start.addingTimeInterval($0)))\"" } ?? "null"
        return try AntigravityQuotaSnapshot.parse("""
        {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[{"id":"gemini-\(window.rawValue)","window":"\(window.rawValue)","remaining_fraction":\(fraction),"reset_time":\(resetField)}]},
          {"name":"Claude and GPT models","buckets":[{"id":"3p-\(window.rawValue)","window":"\(window.rawValue)","remaining_fraction":\(claudeFraction ?? fraction),"reset_time":\(resetField)}]}
        ]}}}
        """, importedAt: start.addingTimeInterval(at))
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
        for product in ["token-plan", "coding-plan", "agent-plan"] {
            let provider: ProviderID = product == "token-plan" ? .miniMax : .ark
            let channel = FakeQuotaAlertNotifier(id: "lark"), store = FakeQuotaAlertMarkerStore()
            let service = QuotaAlertService(channels: [.init(id: "lark", notifier: channel)], markerStore: store, isAlertsEnabled: { true })
            let agent = provider == .ark
            let coding = product == "coding-plan"
            let source = ProviderSourceIdentity(providerID: provider, adapterID: "fixture", executableIdentity: "", cliVersion: "", schemaVersion: "", contractVersion: "")
            let identity = MetricSourceIdentity(providerID: provider, sourceProductID: product, sourceBucketID: agent ? "weekly" : "general.weekly", sourceMetricID: "percent")
            for (dt, period, used) in [(week - 30, 0, 70), (week + 10, 1, agent ? 70 : 10), (2 * week + 10, 2, 5)] {
                let at = start.addingTimeInterval(dt), begin = start.addingTimeInterval(Double(period) * week), end = begin.addingTimeInterval(week)
                let state = QuotaNodeState.authoritativeData(asOf: at)
                let metric = QuotaMetric(id: .init(sourceIdentity: identity), sourceMetricID: "percent", sourceLabel: "general",
                    window: .init(kind: .weekly, duration: week, startsAt: agent ? nil : begin, endsAt: end,
                                  timeEvent: .init(kind: coding ? .refresh : .reset, occursAt: end)),
                    value: .percent(.init(sourceValue: Decimal(used), sourceDirection: .used)), sourceStatus: nil,
                    provenance: .init(sourceIdentity: identity, providerSource: source, fetchedAt: at), state: state)
                let data = ProviderQuotaData(providerID: provider, source: source, fetchedAt: at, products: [
                    .init(id: .init(providerID: provider, sourceProductID: product), sourceProductID: product, titleKey: "", canonicalOrder: 0, planLevel: nil, state: state, metrics: [metric])
                ], balances: [], resetEntitlements: [])
                await service.receive(QuotaAlertFixture.projection(lastGood: data))
            }
            let messages = await channel.payloads
            XCTAssertEqual(messages.count, !agent ? 0 : coding ? 1 : 2)
            XCTAssertTrue(messages.allSatisfy { $0.title.hasSuffix("周额度已重置") })
            if agent {
                let history = await store.stored
                let receipts = QuotaAlertReceipt.history(in: history)
                XCTAssertEqual(receipts.count, messages.count)
                XCTAssertTrue(receipts.allSatisfy { $0.events?.first?.action == (coding ? .refresh : .reset) })
                XCTAssertTrue(messages.last?.bodyLines.first?.contains(coding ? "下次刷新" : "下次重置") == true)
            }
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

    func testCombinedHistoryIdentifiesUnnamedItemsWithoutRecordingRawText() throws {
        let payload = QuotaAlertMessage.make(.reset, rows: [1, 2].map { index in
            .init(name: "private \(index)", detail: "unknown",
                  event: .init(action: .reset, at: Date(timeIntervalSince1970: Double(index)), metric: nil))
        }, provider: "group")
        XCTAssertEqual(payload.events.compactMap(\.metric), ["第 1 项", "第 2 项"])
    }

    func testMergedRecoveryIdentifiesOnlySafeKnownCreditExpiry() throws {
        let expiry = start.addingTimeInterval(300)
        let identity = MetricSourceIdentity(providerID: .openAI, sourceProductID: "account",
                                            sourceBucketID: "rateLimitResetCredits", sourceMetricID: "availableCount")
        let base = QuotaAlertFixture.openAIWeeklyQuotaData(remainingPercent: 50, fetchedAt: start, resetAt: nil)
        let credit = ResetEntitlementSummary(availableCount: 1, details: [
            .init(sourceID: "early", status: "used", grantedAt: nil, expiresAt: start.addingTimeInterval(1), title: "fixture-private"),
            .init(sourceID: "dated", status: "available", grantedAt: nil, expiresAt: expiry, title: "fixture-private")
        ], provenance: .init(sourceIdentity: identity, providerSource: base.source, fetchedAt: start))
        let data = ProviderQuotaData(providerID: .openAI, source: base.source, fetchedAt: start, products: base.products,
                                     balances: [], resetEntitlements: [credit])
        let payload = QuotaAlertMessage.make(.recovered, QuotaWindowObservation.actionable(data), data: data)
        XCTAssertEqual(payload.title, "OpenAI 2 项额度已恢复")
        XCTAssertEqual(payload.events.map(\.metric), ["OpenAI 重置权益"])
        XCTAssertEqual(payload.events.map(\.at), [expiry])
        XCTAssertFalse(payload.bodyLines.joined().contains("fixture-private"))
    }

    func testLegacyHistoryKeepsRetryWithoutBackfillAndTruncatesAtTwenty() async throws {
        let legacy: [[String: Any]] = (0..<20).map { index in
            ["timestamp": 1000 - index, "id": UUID().uuidString, "title": "旧提醒 \(index)",
             "channels": ["lark": ["state": "已接受", "attempts": 2]]]
        }
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: legacy), as: UTF8.self)
        let store = FakeQuotaAlertMarkerStore(stored: ["quota-delivery-history|v1": raw])
        let service = QuotaAlertService(channels: [.init(id: "system", notifier: FakeQuotaAlertNotifier(id: "system"))],
                                      markerStore: store, isAlertsEnabled: { true })
        await service.receive(try grok(60, 0, used: 1000))
        let records = QuotaAlertReceipt.history(in: try JSONEncoder().encode(await store.stored))
        XCTAssertEqual(records.count, 20)
        XCTAssertNotEqual(records.first?.timestamp, records.first?.events?.first?.at)
        XCTAssertEqual(records.first?.events?.first?.at, start.addingTimeInterval(week))
        XCTAssertTrue(records.dropFirst().allSatisfy { $0.events == nil && $0.channels["lark"]?.attempts == 2 })
        XCTAssertEqual(records.last?.title, "旧提醒 18")
        let encoded = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for forbidden in ["fixture-A", "bodyLines", "剩余", "sessionScope"] {
            XCTAssertFalse(encoded.contains(forbidden))
        }
        print("history decoded=\(records.count) legacy=\(records.dropFirst().count) attempts=\(records.last?.channels["lark"]?.attempts ?? 0)")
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
        let encoded = try JSONEncoder().encode(receipts)
        let row = try XCTUnwrap((try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])?.first)
        let events = try XCTUnwrap(row["events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["action"] as? String, "下次重置")
        XCTAssertEqual(events.first?["at"] as? Double, start.addingTimeInterval(week).timeIntervalSinceReferenceDate)
        XCTAssertNil(row["bodyLines"])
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
