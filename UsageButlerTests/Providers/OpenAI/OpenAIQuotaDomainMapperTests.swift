import Foundation
import UsageButlerDomain
import XCTest
@testable import UsageButlerCore
@testable import UsageButlerProviders

final class OpenAIQuotaDomainMapperTests: XCTestCase {
    @MainActor
    func testDelayedZeroIsScopedAtSubmissionEvenWhenAnotherAccountIsVisibleBeforeWriting() async throws {
        for interrupted in [false, true] {
            let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = ControlledQuotaAlertMarkerStore(holdsLoads: true)
            let channel = FakeQuotaAlertNotifier(id: "system")
            func make() async -> (QuotaAlertService, WakeupCoordinator) {
                let coordinator = WakeupCoordinator(defaults: defaults, ledgerURL: FileManager.default.temporaryDirectory.appendingPathComponent(suite),
                    runners: [:], load: { .init() }, current: { _ in nil }, refresh: { _ in XCTFail(); return nil },
                    notify: { _, _ in XCTFail(); return .unsent })
                let service = QuotaAlertService(channels: [.init(id: "system", notifier: channel)],
                                                 markerStore: store, isAlertsEnabled: { true })
                await service.attachWakeup(coordinator, destination: { nil })
                return (service, coordinator)
            }
            func sample(_ count: Int, _ t: Int) throws -> ProviderProjection {
                let value = #"{"rateLimitsByLimitId":{},"rateLimitResetCredits":{"availableCount":\#(count)}}"#
                let data = try OpenAIQuotaDomainMapper.map(account: nil, rateLimits: parsedRateLimits(value),
                    source: providerSource(), fetchedAt: Date(timeIntervalSince1970: Double(t))).data
                return QuotaAlertFixture.projection(lastGood: data, revision: UInt64(t))
            }
            let (old, model) = await make()
            var feed = await old.makeFeed()
            let pending = feed.submit(.provider(try sample(0, 1)))
            await store.waitUntilLoadIsBlocked()
            model.invalidate(.openAI, newAccount: interrupted)
            await store.releaseRemainingLoads()
            _ = await pending.value
            await old.shutdown()
            let (next, _) = await make()
            var counts = [Int]()
            for (step, count) in [1, 0, 1, 1].enumerated() {
                await next.receive(try sample(count, step + 2))
                counts.append(await channel.payloads.count)
            }
            print("credits delayed interrupted=\(interrupted) recoveries=\(counts)")
            XCTAssertEqual(counts, interrupted ? [0, 0, 1, 1] : [1, 1, 2, 2])
        }
    }

    func testMapperPreservesSourceIdentityRawUsedPercentAndPresentationDerivation() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_786_300_000)
        let source = providerSource()
        let account = try parsedAccount(planType: "pro")
        let rateLimits = try parsedRateLimits(fullRateLimitsJSON(codexUsed: 40, sparkUsed: 1))

        let mapping = try OpenAIQuotaDomainMapper.map(
            account: account,
            rateLimits: rateLimits,
            source: source,
            fetchedAt: fetchedAt
        )

        XCTAssertFalse(mapping.diagnostics.hasPartialFailure)
        XCTAssertTrue(mapping.productsAreAuthoritative)
        XCTAssertEqual(mapping.data.providerID, .openAI)
        XCTAssertEqual(mapping.data.source, source)
        XCTAssertEqual(mapping.data.fetchedAt, fetchedAt)
        XCTAssertEqual(mapping.data.products.map(\.sourceProductID), ["codex", "codex_bengalfox"])

        let codex = try XCTUnwrap(mapping.data.products.first { $0.sourceProductID == "codex" })
        XCTAssertEqual(codex.titleKey, "provider.openai.product.codex")
        XCTAssertEqual(codex.planLevel?.value, "pro")
        XCTAssertEqual(
            codex.planLevel?.origin,
            .reported(sourceField: "account/read.account.planType")
        )

        let metric = try XCTUnwrap(codex.metrics.first)
        guard case let .percent(rawPercent) = metric.value else {
            return XCTFail("Expected a source percent")
        }
        XCTAssertEqual(rawPercent.sourceValue, Decimal(40))
        XCTAssertEqual(rawPercent.sourceDirection, .used)
        XCTAssertEqual(metric.sourceMetricID, "primary.used_percent")
        XCTAssertEqual(metric.id.sourceIdentity.sourceProductID, "codex")
        XCTAssertEqual(metric.id.sourceIdentity.sourceBucketID, "codex")
        XCTAssertEqual(metric.provenance.providerSource, source)
        XCTAssertEqual(metric.provenance.fetchedAt, fetchedAt)
        XCTAssertEqual(metric.window?.kind, .weekly)
        XCTAssertEqual(
            metric.window?.timeEvent,
            QuotaTimeEvent(
                kind: .reset,
                occursAt: Date(timeIntervalSince1970: 1_786_846_755)
            )
        )

        let rule = try XCTUnwrap(mapping.presentationRules[metric.id])
        XCTAssertEqual(rule.contractVersion, source.contractVersion)
        XCTAssertEqual(rule.displayDirection, .remaining)
        XCTAssertEqual(rule.percentDerivation, .complementOfUsed)
        XCTAssertEqual(rule.timeEventKind, .reset)
        XCTAssertEqual(rule.timeStyle, .absoluteDateTime)

        let spark = try XCTUnwrap(
            mapping.data.products.first { $0.sourceProductID == "codex_bengalfox" }
        )
        XCTAssertEqual(spark.titleKey, "provider.openai.product.spark")
        XCTAssertEqual(spark.metrics.count, 1)
        XCTAssertTrue(mapping.authoritativeProductIDs.contains(spark.id))

        let balance = try XCTUnwrap(mapping.data.balances.first)
        XCTAssertEqual(balance.sourceBalanceID, "codex.credits.balance")
        XCTAssertEqual(balance.amount, decimal("12.5"))
        XCTAssertEqual(balance.provenance.sourceIdentity.sourceProductID, "codex")
        XCTAssertEqual(balance.provenance.sourceIdentity.sourceBucketID, "codex")
        XCTAssertEqual(balance.provenance.sourceIdentity.sourceMetricID, "credits.balance")
    }

    func testMapperUsesAuthoritativeResetCountAndSelectsEarliestAvailableExpiry() throws {
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: try parsedAccount(planType: nil),
            rateLimits: try parsedRateLimits(resetRateLimitsJSON()),
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 10_000)
        )

        let summary = try XCTUnwrap(mapping.data.resetEntitlements.first)
        XCTAssertEqual(summary.availableCount, Decimal(4))
        XCTAssertEqual(summary.details?.count, 4)
        XCTAssertEqual(summary.provenance.sourceIdentity.sourceProductID, "account")
        XCTAssertEqual(summary.provenance.sourceIdentity.sourceBucketID, "rateLimitResetCredits")
        XCTAssertEqual(summary.provenance.sourceIdentity.sourceMetricID, "availableCount")

        guard case let .detail(selected)? = mapping.resetEntitlementPresentation else {
            return XCTFail("Expected earliest available reset detail")
        }
        XCTAssertEqual(selected.sourceID, "winner")
        XCTAssertEqual(selected.grantedAt, Date(timeIntervalSince1970: 10))
        XCTAssertEqual(selected.expiresAt, Date(timeIntervalSince1970: 200))
    }

    func testMalformedSparkBucketMakesOnlyCodexAuthoritativeAndPlanNeverCreatesSpark() throws {
        let projected = try parsedRateLimits(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 20, "windowDurationMins": 10080, "resetsAt": 5000 },
              "planType": "pro"
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-Codex-Spark",
              "primary": { "usedPercent": "malformed", "windowDurationMins": 10080 }
            }
          }
        }
        """#)
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: try parsedAccount(planType: "pro"),
            rateLimits: projected,
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 5_000)
        )

        XCTAssertTrue(mapping.diagnostics.hasPartialFailure)
        XCTAssertFalse(mapping.productsAreAuthoritative)
        XCTAssertEqual(mapping.diagnostics.invalidBucketSourceIDs, ["codex_bengalfox"])
        XCTAssertEqual(mapping.data.products.map(\.sourceProductID), ["codex"])
        XCTAssertEqual(mapping.authoritativeProductIDs, [
            ProductID(providerID: .openAI, sourceProductID: "codex")
        ])
        XCTAssertFalse(
            mapping.data.products.contains { $0.sourceProductID == "codex_bengalfox" },
            "planType must never synthesize Spark"
        )
    }

    func testResetCreditAlternativesAndUnidentifiedDetailDoNotInventSourceIDs() throws {
        let alternate = #"[{"id":"alternative","status":"available","expiresAt":500}]"#
        let unidentified = #"{"status":"available","expiresAt":200}"#
        let mixed = #"[null,{"id":"used","status":"consumed","expiresAt":120},\#(unidentified),{"id":"ok","status":"available","expiresAt":300}]"#
        for (credits, expectedDate, expectedID) in [
            ("null", 500, "alternative"), ("[]", 0, ""), ("{}", 0, ""),
            ("[\(unidentified)]", 200, ""), (mixed, 200, "ok")
        ] {
            let projected = try parsedRateLimits(#"""
            {"rateLimitsByLimitId":{},"rateLimitResetCredits":{
              "availableCount":1,"credits":\#(credits),"details":\#(alternate)}}
            """#)
            let summary = try XCTUnwrap(projected.resetCredits)
            if case let .detail(selected) = summary.display {
                XCTAssertEqual(selected.expiresAt, Int64(expectedDate))
            } else {
                XCTAssertEqual(summary.display, .countOnly)
                XCTAssertEqual(expectedDate, 0)
            }
            let mapping = try OpenAIQuotaDomainMapper.map(
                account: nil, rateLimits: projected, source: providerSource(), fetchedAt: Date(timeIntervalSince1970: 100))
            let result = try XCTUnwrap(mapping.data.resetEntitlements.first)
            XCTAssertEqual(result.availableCount, 1)
            XCTAssertTrue(mapping.resetEntitlementsAreAuthoritative)
            let available = (result.details ?? []).filter { $0.status == "available" }
            XCTAssertEqual(available.map(\.sourceID), expectedID.isEmpty ? [] : [expectedID])
            if expectedID.isEmpty {
                XCTAssertEqual(mapping.resetEntitlementPresentation, .countOnly)
            } else {
                guard case let .detail(item) = mapping.resetEntitlementPresentation else { return XCTFail("date lost") }
                XCTAssertEqual(item.sourceID, expectedID)
                XCTAssertEqual(item.expiresAt, Date(timeIntervalSince1970: expectedID == "ok" ? 300 : 500))
            }
            print("reset fixture credits=\(credits) projected=\(expectedDate) domain=\(available.map(\.sourceID))")
        }
    }

    func testPositiveResetCountWithoutUsableDetailsRemainsCountOnly() throws {
        let projected = try parsedRateLimits(#"""
        {
          "rateLimitsByLimitId": {},
          "rateLimitResetCredits": {
            "availableCount": 2,
            "details": [
              { "id": "consumed", "status": "consumed", "expiresAt": 100 }
            ]
          }
        }
        """#)
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: nil,
            rateLimits: projected,
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(mapping.data.resetEntitlements.first?.availableCount, Decimal(2))
        XCTAssertEqual(mapping.resetEntitlementPresentation, .countOnly)
    }

    func testMalformedCreditsArePartialWithoutDiscardingValidQuotaProduct() throws {
        let projected = try parsedRateLimits(#"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": { "usedPercent": 20, "windowDurationMins": 10080 },
              "credits": { "balance": { "opaque": "must-not-escape" } }
            }
          }
        }
        """#)
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: nil,
            rateLimits: projected,
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(mapping.data.products.map(\.sourceProductID), ["codex"])
        XCTAssertEqual(mapping.diagnostics.invalidCreditSourceIDs, ["codex"])
        XCTAssertTrue(mapping.diagnostics.hasPartialFailure)
        XCTAssertFalse(mapping.balancesAreAuthoritative)
        XCTAssertTrue(mapping.data.balances.isEmpty)
    }

    func testNegativeResetCountIsPartialAndCannotAuthoritativelyClearLastGood() throws {
        let projected = try parsedRateLimits(#"""
        {
          "rateLimitsByLimitId": {},
          "rateLimitResetCredits": { "availableCount": -1, "details": null }
        }
        """#)
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: nil,
            rateLimits: projected,
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(mapping.resetEntitlementPresentation, .invalid)
        XCTAssertEqual(mapping.diagnostics.invalidResetSummaryCount, 1)
        XCTAssertTrue(mapping.diagnostics.hasPartialFailure)
        XCTAssertFalse(mapping.resetEntitlementsAreAuthoritative)
        XCTAssertTrue(mapping.data.resetEntitlements.isEmpty)
    }

    func testMissingOrNullResetContainerIsLegalOmissionNotZeroOrPartialFailure() throws {
        for json in [
            #"{"rateLimitsByLimitId": {}}"#,
            #"{"rateLimitsByLimitId": {}, "rateLimitResetCredits": null}"#
        ] {
            let mapping = try OpenAIQuotaDomainMapper.map(
                account: nil,
                rateLimits: try parsedRateLimits(json),
                source: providerSource(),
                fetchedAt: Date(timeIntervalSince1970: 100)
            )

            XCTAssertNil(mapping.resetEntitlementPresentation)
            XCTAssertFalse(mapping.resetEntitlementsAreAuthoritative)
            XCTAssertTrue(mapping.data.resetEntitlements.isEmpty)
            XCTAssertEqual(mapping.diagnostics.invalidResetSummaryCount, 0)
            XCTAssertFalse(mapping.diagnostics.hasPartialFailure)
            XCTAssertTrue(mapping.productsAreAuthoritative)
        }
    }

    func testExplicitAvailableCountZeroIsAuthoritativeClear() throws {
        let mapping = try OpenAIQuotaDomainMapper.map(
            account: nil,
            rateLimits: try parsedRateLimits(#"""
            {
              "rateLimitsByLimitId": {},
              "rateLimitResetCredits": { "availableCount": 0, "details": null }
            }
            """#),
            source: providerSource(),
            fetchedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(mapping.resetEntitlementPresentation, .hidden)
        XCTAssertTrue(mapping.resetEntitlementsAreAuthoritative)
        XCTAssertTrue(mapping.data.resetEntitlements.isEmpty)
        XCTAssertEqual(mapping.diagnostics.invalidResetSummaryCount, 0)
    }

    func testResetCreditRecoveryUsesOnlyExplicitLiveZeroAndCurrentAvailableExpiry() async throws {
        let zero = #"{"availableCount":0}"#, invalid = #"{"availableCount":-1}"#
        let mixed = #"{"availableCount":2,"details":[{"id":"used","status":"consumed","expiresAt":50,"title":"private-used"},{"status":"available","expiresAt":100},{"id":"live","status":"AVAILABLE","expiresAt":300,"title":"private-current"},{"id":"other","status":"available"}]}"#
        let positive = #"{"availableCount":1}"#
        for path in ["first", "omitted", "invalid", "zero-missing", "restart", "switch", "source", "disabled", "cleared", "stale", "count", "off"] {
            let store = FakeQuotaAlertMarkerStore(), channel = FakeQuotaAlertNotifier(id: "system")
            func service(enabled: Bool = true) -> QuotaAlertService {
                .init(channels: [.init(id: "system", notifier: channel)], markerStore: store, isAlertsEnabled: { enabled })
            }
            func snapshot(_ raw: String, _ at: Int, scope: String = "fixture-a", executable: String = "a") throws -> ProviderProjection {
                let original = providerSource()
                let source = ProviderSourceIdentity(providerID: .openAI, adapterID: original.adapterID, executableIdentity: executable,
                    cliVersion: original.cliVersion, schemaVersion: original.schemaVersion, contractVersion: original.contractVersion,
                    sessionScope: scope)
                let body = #"{"rateLimitsByLimitId":{},"rateLimitResetCredits":\#(raw)}"#
                let mapping = try OpenAIQuotaDomainMapper.map(account: nil, rateLimits: parsedRateLimits(body),
                    source: source, fetchedAt: Date(timeIntervalSince1970: Double(at)))
                if raw == zero { XCTAssertTrue(mapping.data.resetEntitlements.isEmpty) }
                return QuotaAlertFixture.projection(lastGood: mapping.data, revision: UInt64(at))
            }
            let original = service()
            if path != "first" {
                let baseline = try snapshot(path == "omitted" ? "null" : path == "invalid" ? invalid : zero, 1)
                if path == "stale" {
                    let state = ProviderReducer.reduce(state: baseline.state, event: .cacheLoaded(try XCTUnwrap(baseline.state.lastGood)),
                                                       now: Date(timeIntervalSince1970: 2))
                    await original.receive(.init(revision: 2, isEnabled: true, phase: .running, state: state))
                } else { await original.receive(baseline) }
                if path == "cleared" {
                    await original.cacheWasCleared(.openAI, through: 1)
                    await original.receive(baseline)
                }
                if path == "disabled" { await original.receive(QuotaAlertFixture.projection(lastGood: baseline.state.lastGood, isEnabled: false)) }
                if path == "zero-missing" {
                    await original.receive(try snapshot("null", 2))
                    await original.receive(try snapshot(invalid, 3))
                }
            }
            let next = ["restart", "off"].contains(path) ? service(enabled: path != "off") : original
            let raw = path == "count" ? positive : mixed
            let scope = path == "switch" ? "fixture-b" : "fixture-a", executable = path == "source" ? "b" : "a"
            await next.receive(try snapshot(raw, 4, scope: scope, executable: executable))
            await service().receive(try snapshot(raw, 5, scope: scope, executable: executable))
            let payloads = await channel.payloads
            let expected = ["zero-missing", "restart", "count"].contains(path)
            let records = QuotaAlertReceipt.history(in: try JSONEncoder().encode(await store.stored))
            print("credits \(path) deliveries=\(payloads.count) records=\(records.count) expiry=\(records.first?.events?.first?.at.timeIntervalSince1970 ?? -1)")
            XCTAssertEqual(payloads.map(\.title), expected ? ["OpenAI 重置权益已恢复"] : [], path)
            XCTAssertEqual(records.count, expected ? 1 : 0, path)
            XCTAssertEqual(records.first?.events?.first?.at, expected && path != "count" ? Date(timeIntervalSince1970: 300) : nil)
            XCTAssertFalse(String(describing: records).contains("private-"))
        }
    }

    private func parsedAccount(planType: String?) throws -> ParsedOpenAIAccount {
        let planField = planType.map { #", "planType": "\#($0)""# } ?? ""
        let data = Data(
            #"{"account":{"type":"chatgpt"\#(planField)},"requiresOpenaiAuth":false}"#.utf8
        )
        return OpenAIQuotaProjector.projectAccount(
            try OpenAIAppServerDecoder.decodeAccountRead(from: data)
        )
    }

    private func parsedRateLimits(_ json: String) throws -> ParsedOpenAIRateLimits {
        try OpenAIQuotaProjector.projectRateLimits(
            OpenAIAppServerDecoder.decodeRateLimitsRead(from: Data(json.utf8))
        )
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

    private func fullRateLimitsJSON(codexUsed: Int, sparkUsed: Int) -> String {
        #"""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": {
                "usedPercent": \#(codexUsed),
                "windowDurationMins": 10080,
                "resetsAt": 1786846755
              },
              "credits": {
                "hasCredits": true,
                "unlimited": false,
                "balance": "12.5"
              }
            },
            "codex_bengalfox": {
              "limitId": "codex_bengalfox",
              "limitName": "GPT-5.3-Codex-Spark",
              "primary": {
                "usedPercent": \#(sparkUsed),
                "windowDurationMins": 10080,
                "resetsAt": 1786880818
              }
            }
          },
          "rateLimitResetCredits": {
            "availableCount": 0,
            "details": []
          }
        }
        """#
    }

    private func resetRateLimitsJSON() -> String {
        #"""
        {
          "rateLimitsByLimitId": {},
          "rateLimitResetCredits": {
            "availableCount": 4,
            "details": [
              { "id": "consumed-earliest", "status": "consumed", "grantedAt": 1, "expiresAt": 50 },
              { "id": "later", "status": "available", "grantedAt": 1, "expiresAt": 300 },
              { "id": "tie-later-grant", "status": "AVAILABLE", "grantedAt": 20, "expiresAt": 200 },
              { "id": "winner", "status": "available", "grantedAt": 10, "expiresAt": 200 }
            ]
          }
        }
        """#
    }

    private func decimal(_ value: String) -> Decimal {
        Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }
}
