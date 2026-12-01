import XCTest
import UsageButlerCore
import UsageButlerDomain
import UsageButlerProviders

final class MiniMaxResetAlertTests: XCTestCase {
    private let origin = 1_800_000_000
    private let interval = 18_000

    // Actual mapper: general.current_interval and general.weekly are remaining
    // percentages; video windows are used/total counts, even the hidden weekly row.
    private func projection(_ t: Int, general: Int, weekly: Int = 100, video: Int = 0,
                            weeklyVideo: Int = 0, generalStatus: Int = 1) throws -> ProviderProjection {
        func window(_ duration: Int, _ remaining: Int, status: Int = 1, used: Int = 0, total: Int = 0) -> ParsedMiniMaxQuotaWindow {
            let begin = Int(floor(Double(t) / Double(duration))) * duration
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

    private func service(_ channel: FakeQuotaAlertNotifier, _ store: FakeQuotaAlertMarkerStore) -> QuotaAlertService {
        .init(channels: [.init(id: "lark", notifier: channel)], markerStore: store, isAlertsEnabled: { true })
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
}
