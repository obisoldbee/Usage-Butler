import Foundation
@testable import UsageButlerCore
import UsageButlerDomain
@testable import UsageButlerProviders
import XCTest
@testable import UsageButlerUI

@MainActor
final class QuotaResetTimeDisplayTests: XCTestCase {
    private var shanghaiTimeZone: TimeZone {
        TimeZone(secondsFromGMT: 8 * 3_600)!
    }

    private func date(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int = 0
    ) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = shanghaiTimeZone
        return try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: shanghaiTimeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )))
    }

    private func assertNoActionSuffixes(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for forbidden in ["重置", "后重置", "刷新", "后刷新", "到期"] {
            XCTAssertFalse(
                text.contains(forbidden),
                "Visual text must not contain redundant suffix '\(forbidden)': \(text)",
                file: file,
                line: line
            )
        }
    }

    func testDefaultTitlesAndCorruptStoredPreferencesFallbackSafely() {
        XCTAssertEqual(
            ResetTimeDisplayMode.allCases.map(\.title),
            ["官方默认", "日期时间", "剩余时间"]
        )
        XCTAssertEqual(
            RemainingTimeUnitStyle.allCases.map(\.title),
            ["天/小时/分", "D/H/Min"]
        )

        for invalid in ["", "unknown", "DATETIME", "relative", "official\0", "123"] {
            XCTAssertEqual(ResetTimeDisplayMode.validated(storedValue: invalid), .officialDefault)
            XCTAssertEqual(RemainingTimeUnitStyle.validated(storedValue: invalid), .chinese)
        }
        for mode in ResetTimeDisplayMode.allCases {
            XCTAssertEqual(ResetTimeDisplayMode.validated(storedValue: mode.rawValue), mode)
        }
        for unit in RemainingTimeUnitStyle.allCases {
            XCTAssertEqual(RemainingTimeUnitStyle.validated(storedValue: unit.rawValue), unit)
        }
    }

    func testPreferencesPersistAcrossSeparateDefaultsAndPreserveUnitWhileDisabled() throws {
        let suite = "io.github.obisoldbee.UsageButler.Tests.ResetTimeDisplay." + UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { first.removePersistentDomain(forName: suite) }

        XCTAssertNil(first.object(forKey: ResetTimeDisplayMode.preferenceKey))
        XCTAssertNil(first.object(forKey: RemainingTimeUnitStyle.preferenceKey))
        XCTAssertEqual(
            ResetTimeDisplayMode.validated(storedValue: first.string(forKey: ResetTimeDisplayMode.preferenceKey) ?? ""),
            .officialDefault
        )
        XCTAssertEqual(
            RemainingTimeUnitStyle.validated(storedValue: first.string(forKey: RemainingTimeUnitStyle.preferenceKey) ?? ""),
            .chinese
        )

        // Select English unit, switch to dateTime (disables unit control), verify stored unit survives.
        first.set(RemainingTimeUnitStyle.english.rawValue, forKey: RemainingTimeUnitStyle.preferenceKey)
        first.set(ResetTimeDisplayMode.dateTime.rawValue, forKey: ResetTimeDisplayMode.preferenceKey)
        first.synchronize()

        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        let reopenedMode = ResetTimeDisplayMode.validated(
            storedValue: reopened.string(forKey: ResetTimeDisplayMode.preferenceKey) ?? ""
        )
        let reopenedUnit = RemainingTimeUnitStyle.validated(
            storedValue: reopened.string(forKey: RemainingTimeUnitStyle.preferenceKey) ?? ""
        )
        XCTAssertEqual(reopenedMode, .dateTime)
        XCTAssertTrue(reopenedMode.disablesRemainingTimeUnit)
        XCTAssertEqual(reopenedUnit, .english)
        XCTAssertEqual(reopenedUnit.settingsSubtitle(for: reopenedMode), "仅在显示剩余时间时生效")

        for enabledMode in [ResetTimeDisplayMode.remainingTime, .officialDefault] {
            reopened.set(enabledMode.rawValue, forKey: ResetTimeDisplayMode.preferenceKey)
            let resolvedMode = ResetTimeDisplayMode.validated(
                storedValue: reopened.string(forKey: ResetTimeDisplayMode.preferenceKey) ?? ""
            )
            let resolvedUnit = RemainingTimeUnitStyle.validated(
                storedValue: reopened.string(forKey: RemainingTimeUnitStyle.preferenceKey) ?? ""
            )
            XCTAssertFalse(resolvedMode.disablesRemainingTimeUnit)
            XCTAssertEqual(resolvedUnit, .english)
            XCTAssertEqual(resolvedUnit.settingsSubtitle(for: resolvedMode), "示例：3D 5H · 1H 17Min")
        }

        XCTAssertEqual(RemainingTimeUnitStyle.chinese.settingsSubtitle(for: .officialDefault), "示例：3天5小时 · 1小时17分")
        XCTAssertEqual(RemainingTimeUnitStyle.chinese.settingsSubtitle(for: .remainingTime), "示例：3天5小时 · 1小时17分")
        XCTAssertEqual(RemainingTimeUnitStyle.chinese.settingsSubtitle(for: .dateTime), "仅在显示剩余时间时生效")

        for invalid: Any in [42, ["dateTime"], ["unit": "english"]] {
            first.set(invalid, forKey: ResetTimeDisplayMode.preferenceKey)
            first.set(invalid, forKey: RemainingTimeUnitStyle.preferenceKey)
            XCTAssertEqual(
                ResetTimeDisplayMode.validated(storedValue: first.string(forKey: ResetTimeDisplayMode.preferenceKey) ?? ""),
                .officialDefault
            )
            XCTAssertEqual(
                RemainingTimeUnitStyle.validated(storedValue: first.string(forKey: RemainingTimeUnitStyle.preferenceKey) ?? ""),
                .chinese
            )
        }
    }

    func testSevenRemainingDurationTiersAndCarryBoundariesInBothUnits() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0, second: 0)
        let cases: [(TimeInterval, String, String)] = [
            // Tier 1: >= 1 day with remaining hours
            (3 * 86_400 + 5 * 3_600, "3天5小时", "3D 5H"),
            (4 * 86_400 + 10 * 3_600 + 18 * 60, "4天10小时", "4D 10H"),
            (3 * 86_400 + 23 * 3_600 + 59 * 60 + 59, "3天23小时", "3D 23H"),
            (1 * 86_400 + 1 * 3_600, "1天1小时", "1D 1H"),
            // Tier 2: >= 1 day exact days (omit zero hours)
            (3 * 86_400, "3天", "3D"),
            (86_400, "1天", "1D"),
            (86_400 + 59 * 60 + 59, "1天", "1D"),
            // Tier 3: 1h <= r < 1d with remaining minutes
            (1 * 3_600 + 17 * 60, "1小时17分", "1H 17Min"),
            (23 * 3_600 + 59 * 60 + 59, "23小时59分", "23H 59Min"),
            (1 * 3_600 + 1 * 60, "1小时1分", "1H 1Min"),
            // Tier 4: 1h <= r < 1d exact hours (omit zero minutes)
            (2 * 3_600, "2小时", "2H"),
            (3_600, "1小时", "1H"),
            (3_600 + 59, "1小时", "1H"),
            // Tier 5: 1m <= r < 1h
            (40 * 60, "40分钟", "40Min"),
            (59 * 60 + 59, "59分钟", "59Min"),
            (60, "1分钟", "1Min"),
            // Tier 6: 0 < r < 60s
            (59.9, "<1分钟", "<1Min"),
            (59, "<1分钟", "<1Min"),
            (1, "<1分钟", "<1Min"),
            (0.2, "<1分钟", "<1Min"),
            // Tier 7: r <= 0 (never negative)
            (0, "已到时间", "已到时间"),
            (-1, "已到时间", "已到时间"),
            (-7_200, "已到时间", "已到时间")
        ]

        for (offset, expectedChinese, expectedEnglish) in cases {
            let target = now.addingTimeInterval(offset)
            let chinese = QuotaResetTimeFormatter.remainingDurationText(
                until: target, relativeTo: now, unitStyle: .chinese
            )
            let english = QuotaResetTimeFormatter.remainingDurationText(
                until: target, relativeTo: now, unitStyle: .english
            )
            XCTAssertEqual(chinese, expectedChinese, "offset=\(offset)")
            XCTAssertEqual(english, expectedEnglish, "offset=\(offset)")
            XCTAssertFalse(chinese.contains("-"))
            XCTAssertFalse(english.contains("-"))
            XCTAssertFalse(chinese.contains("60分"))
            XCTAssertFalse(chinese.contains("24小时"))
            XCTAssertFalse(english.contains("60Min"))
            XCTAssertFalse(english.contains("24H"))
        }
    }

    func testCompactDateTimeUsesLocalTwentyFourHourFormatWithoutYearOrAmPm() throws {
        let samples: [(Int, Int, Int, Int, String)] = [
            (12, 27, 9, 36, "12/27 09:36"),
            (12, 1, 20, 18, "12/1 20:18"),
            (1, 5, 0, 4, "1/5 00:04"),
            (11, 26, 13, 5, "11/26 13:05")
        ]
        for (month, day, hour, minute, expected) in samples {
            let target = try date(year: 2026, month: month, day: day, hour: hour, minute: minute)
            XCTAssertEqual(
                QuotaResetTimeFormatter.compactDateTimeText(target, timeZone: shanghaiTimeZone),
                expected
            )
        }

        let utcMidnight = try date(year: 2026, month: 12, day: 27, hour: 8, minute: 15)
        XCTAssertEqual(
            QuotaResetTimeFormatter.compactDateTimeText(utcMidnight, timeZone: TimeZone(secondsFromGMT: 0)!),
            "12/27 00:15"
        )
    }

    func testAllActionSuffixesStrippedVisuallyWhileTooltipAndVoiceOverKeepFullSemantics() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let resetAt = try date(year: 2026, month: 12, day: 25, hour: 13, minute: 17)
        let refreshAt = try date(year: 2026, month: 12, day: 26, hour: 15, minute: 0)
        let expiryAt = try date(year: 2026, month: 12, day: 29, hour: 22, minute: 18)

        let events: [(Stage3TimeEvent, String, String)] = [
            (Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .absoluteDateTime), "下次重置：2026年12月25日 13:17", "12/25 13:17"),
            (Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .relativeCountdown), "下次重置：2026年12月25日 13:17", "12/25 13:17"),
            (Stage3TimeEvent(kind: .refresh, occursAt: refreshAt, style: .relativeCountdown), "下次刷新：2026年12月26日 15:00", "12/26 15:00"),
            (Stage3TimeEvent(kind: .entitlementExpiry, occursAt: expiryAt, style: .absoluteDateTime), "到期时间：2026年12月29日 22:18", "12/29 22:18")
        ]

        for (event, expectedActionPrefix, expectedDateText) in events {
            for mode in ResetTimeDisplayMode.allCases {
                for unit in RemainingTimeUnitStyle.allCases {
                    let result = QuotaResetTimeFormatter.presentation(
                        for: event,
                        displayMode: mode,
                        unitStyle: unit,
                        relativeTo: now,
                        timeZone: shanghaiTimeZone
                    )
                    assertNoActionSuffixes(result.text)
                    XCTAssertTrue(result.helpText?.hasPrefix(expectedActionPrefix) == true, "help=\(String(describing: result.helpText))")
                    XCTAssertTrue(result.accessibilityLabel.hasPrefix(expectedActionPrefix), "a11y=\(result.accessibilityLabel)")

                    let effectiveStyle = mode.resolvedStyle(sourceDefault: event.style)
                    if effectiveStyle == .absoluteDateTime {
                        XCTAssertEqual(result.text, expectedDateText)
                        // P2 fix: date-time display must not carry a frozen parenthesized countdown.
                        XCTAssertEqual(result.helpText, expectedActionPrefix)
                        XCTAssertEqual(result.accessibilityLabel, expectedActionPrefix)
                        XCTAssertFalse(result.helpText?.contains("剩余") == true)
                        XCTAssertFalse(result.helpText?.contains("（") == true)
                    } else {
                        // Countdown display keeps full local date-time fallback and live remaining info.
                        XCTAssertTrue(result.helpText?.contains("（剩余 \(result.text)）") == true)
                        XCTAssertTrue(result.accessibilityLabel.contains("（剩余 \(result.text)）"))
                    }
                }
            }
        }
    }

    func testDateTimeModeTooltipAndVoiceOverNeverFreezeOrDriftAcrossTime() throws {
        let t1 = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let t2 = try date(year: 2026, month: 12, day: 25, hour: 18, minute: 45)
        let target = try date(year: 2026, month: 12, day: 29, hour: 22, minute: 18)

        let kinds: [(Stage3TimeEventKind, String)] = [
            (.reset, "下次重置：2026年12月29日 22:18"),
            (.refresh, "下次刷新：2026年12月29日 22:18"),
            (.entitlementExpiry, "到期时间：2026年12月29日 22:18")
        ]
        for (kind, expectedSemantic) in kinds {
            for style: Stage3TimeStyle in [.absoluteDateTime, .relativeCountdown] {
                let event = Stage3TimeEvent(kind: kind, occursAt: target, style: style)
                let p1 = QuotaResetTimeFormatter.presentation(
                    for: event, displayMode: .dateTime, unitStyle: .chinese,
                    relativeTo: t1, timeZone: shanghaiTimeZone
                )
                let p2 = QuotaResetTimeFormatter.presentation(
                    for: event, displayMode: .dateTime, unitStyle: .english,
                    relativeTo: t2, timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(p1.text, "12/29 22:18")
                XCTAssertEqual(p2.text, "12/29 22:18")
                XCTAssertEqual(p1.helpText, expectedSemantic)
                XCTAssertEqual(p1.accessibilityLabel, expectedSemantic)
                XCTAssertEqual(p1, p2)
            }
        }
    }

    func testOpenAIEntitlementMainRowAndExpandedDetailsFollowDisplayModesUnitsAndLiveTicks() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let expiry = try date(year: 2026, month: 12, day: 29, hour: 22, minute: 18) // 4d 10h 18m ahead

        let entitlementMetric = Stage3QuotaMetricProjection(
            id: "openai-reset-entitlement",
            title: "重置权益",
            value: .entitlement(availableCount: 2),
            event: Stage3TimeEvent(kind: .entitlementExpiry, occursAt: expiry, style: .absoluteDateTime),
            resetEntitlements: [
                Stage3ResetEntitlementItem(id: "card-1", title: "Full reset", expiresAt: expiry),
                Stage3ResetEntitlementItem(id: "card-2", title: "Full reset (待定)", expiresAt: nil)
            ]
        )

        // Official default & dateTime: compact date-time without "到期"; Tooltip/VO exact without frozen countdown.
        for mode in [ResetTimeDisplayMode.officialDefault, .dateTime] {
            for unit in RemainingTimeUnitStyle.allCases {
                let main = QuotaResetTimeFormatter.rowPresentation(
                    metric: entitlementMetric, displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                let detailDated = QuotaResetTimeFormatter.entitlementDetailPresentation(
                    expiresAt: expiry, displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(main.text, "12/29 22:18")
                XCTAssertEqual(main.helpText, "到期时间：2026年12月29日 22:18")
                XCTAssertEqual(main.accessibilityLabel, "到期时间：2026年12月29日 22:18")
                XCTAssertEqual(detailDated, main)
            }
        }

        // Remaining time (Chinese): 4天10小时 without "到期", Tooltip/VO includes full date-time fallback.
        let mainCN = QuotaResetTimeFormatter.rowPresentation(
            metric: entitlementMetric, displayMode: .remainingTime, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        let detailCN = QuotaResetTimeFormatter.entitlementDetailPresentation(
            expiresAt: expiry, displayMode: .remainingTime, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(mainCN.text, "4天10小时")
        XCTAssertEqual(mainCN.helpText, "到期时间：2026年12月29日 22:18（剩余 4天10小时）")
        XCTAssertEqual(mainCN.accessibilityLabel, "到期时间：2026年12月29日 22:18（剩余 4天10小时）")
        XCTAssertEqual(detailCN, mainCN)

        // Remaining time (English): 4D 10H without "到期".
        let mainEN = QuotaResetTimeFormatter.rowPresentation(
            metric: entitlementMetric, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        let detailEN = QuotaResetTimeFormatter.entitlementDetailPresentation(
            expiresAt: expiry, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(mainEN.text, "4D 10H")
        XCTAssertEqual(mainEN.helpText, "到期时间：2026年12月29日 22:18（剩余 4D 10H）")
        XCTAssertEqual(mainEN.accessibilityLabel, "到期时间：2026年12月29日 22:18（剩余 4D 10H）")
        XCTAssertEqual(detailEN, mainEN)

        // Local clock tick advances countdown on both main row and expanded detail without mutating expiry.
        let twoHoursLater = now.addingTimeInterval(2 * 3_600)
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: entitlementMetric, displayMode: .remainingTime, unitStyle: .chinese,
                relativeTo: twoHoursLater, timeZone: shanghaiTimeZone
            ).text,
            "4天8小时"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.entitlementDetailPresentation(
                expiresAt: expiry, displayMode: .remainingTime, unitStyle: .english,
                relativeTo: twoHoursLater, timeZone: shanghaiTimeZone
            ).text,
            "4D 8H"
        )

        // Past-due entitlement renders "已到时间" without negative values, keeping "到期时间" in Tooltip/VO.
        let pastDue = QuotaResetTimeFormatter.entitlementDetailPresentation(
            expiresAt: expiry, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: expiry.addingTimeInterval(300), timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(pastDue.text, "已到时间")
        XCTAssertEqual(pastDue.helpText, "到期时间：2026年12月29日 22:18（已到时间）")
        XCTAssertEqual(pastDue.accessibilityLabel, "到期时间：2026年12月29日 22:18（已到时间）")

        // Missing expiry on both count-only main row and expanded detail shows "时间未知" visually,
        // preserving "到期时间未知" in Tooltip and VoiceOver.
        let countOnlyMain = Stage3QuotaMetricProjection(
            id: "entitlement-no-date",
            title: "重置权益",
            value: .entitlement(availableCount: 1),
            event: nil
        )
        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                let mainMissing = QuotaResetTimeFormatter.rowPresentation(
                    metric: countOnlyMain, displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                let detailMissing = QuotaResetTimeFormatter.entitlementDetailPresentation(
                    expiresAt: nil, displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(mainMissing.text, "时间未知")
                XCTAssertEqual(mainMissing.helpText, "到期时间未知")
                XCTAssertEqual(mainMissing.accessibilityLabel, "到期时间未知")
                XCTAssertEqual(detailMissing, mainMissing)
            }
        }
    }

    func testOnlyGroupedWindowsAndEntitlementsUseUnknownWhenEventIsMissing() throws {
        let now = try date(year: 2026, month: 12, day: 27, hour: 9, minute: 36)
        let end = Stage3TimeEvent(kind: .reset, occursAt: now, style: .absoluteDateTime)
        let period = Stage3QuotaMetricProjection(id: "period", title: "通用", windowBadge: "周限",
                                                 value: .percent(value: 60, direction: .remaining))
        let noWindow = Stage3QuotaMetricProjection(id: "balance", title: "余额", value: .balance(amount: 1, unlimited: false))
        let unlimited = Stage3QuotaMetricProjection(id: "video", title: "视频", value: .unlimited, event: end)
        let entitlement = Stage3QuotaMetricProjection(id: "rights", title: "重置权益", value: .entitlement(availableCount: 1),
            resetEntitlements: [.init(id: "real", title: nil, expiresAt: nil)])
        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                func text(_ row: Stage3QuotaMetricProjection, group: Bool = false, expired: Bool = false) -> String {
                    QuotaResetTimeFormatter.rowPresentation(metric: row, isGroupedWindow: group, expired: expired,
                        displayMode: mode, unitStyle: unit, relativeTo: now, timeZone: shanghaiTimeZone).text
                }
                XCTAssertEqual(text(period), "—")
                XCTAssertEqual(text(noWindow), "—")
                XCTAssertEqual(text(.init(id: "unlimited", title: "不限量", value: .unlimited)), "—")
                XCTAssertEqual(text(period, group: true), "时间未知")
                XCTAssertEqual(text(period, group: true, expired: true), "数据已过期")
                XCTAssertEqual(text(unlimited, group: true, expired: true), "数据已过期")
                XCTAssertEqual(text(unlimited), mode == .remainingTime ? "已到时间" : "12/27 09:36")
                XCTAssertEqual(text(entitlement), "时间未知")
                XCTAssertEqual(QuotaResetTimeFormatter.entitlementDetailPresentation(
                    expiresAt: nil, displayMode: mode, unitStyle: unit, relativeTo: now).text, "时间未知")
            }
        }
    }

    func testUnknownExpiredDashAndNonFiniteTimestampDistinctions() throws {
        let resetAt = try date(year: 2026, month: 12, day: 25, hour: 10, minute: 0)
        let expired = QuotaResetTimeFormatter.expiredPresentation(
            originalEvent: Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .absoluteDateTime),
            timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(expired.text, "数据已过期")
        XCTAssertEqual(expired.helpText, "数据已过期（原定下次重置：2026年12月25日 10:00）")
        XCTAssertEqual(expired.accessibilityLabel, "数据已过期（原定下次重置：2026年12月25日 10:00）")

        let expiredWithoutDate = QuotaResetTimeFormatter.expiredPresentation(originalEvent: nil)
        XCTAssertEqual(expiredWithoutDate.text, "数据已过期")
        XCTAssertEqual(expiredWithoutDate.accessibilityLabel, "数据已过期")

        let unknownReset = QuotaResetTimeFormatter.unknownResetTimePresentation
        XCTAssertEqual(unknownReset.text, "时间未知")
        XCTAssertEqual(unknownReset.helpText, "重置时间未知")
        XCTAssertEqual(unknownReset.accessibilityLabel, "重置时间未知")

        let unknownExpiry = QuotaResetTimeFormatter.unknownEntitlementExpiryPresentation
        XCTAssertEqual(unknownExpiry.text, "时间未知")
        XCTAssertEqual(unknownExpiry.helpText, "到期时间未知")
        XCTAssertEqual(unknownExpiry.accessibilityLabel, "到期时间未知")

        let dash = QuotaResetTimeFormatter.notApplicablePresentation
        XCTAssertEqual(dash.text, "—")
        XCTAssertNil(dash.helpText)
        XCTAssertEqual(dash.accessibilityLabel, "—")

        let nonFiniteReset = Stage3TimeEvent(
            kind: .reset,
            occursAt: Date(timeIntervalSinceReferenceDate: .infinity),
            style: .absoluteDateTime
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.presentation(
                for: nonFiniteReset, displayMode: .dateTime, unitStyle: .chinese,
                relativeTo: resetAt, timeZone: shanghaiTimeZone
            ),
            unknownReset
        )
        let nonFiniteExpiry = Stage3TimeEvent(
            kind: .entitlementExpiry,
            occursAt: Date(timeIntervalSinceReferenceDate: .nan),
            style: .absoluteDateTime
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.presentation(
                for: nonFiniteExpiry, displayMode: .remainingTime, unitStyle: .english,
                relativeTo: resetAt, timeZone: shanghaiTimeZone
            ),
            unknownExpiry
        )
    }

    func testMiniMaxDerivesAbsoluteResetFromCollectedAtWithoutFabricatingFutureDates() throws {
        let fetchedAt = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let remainsMs: Int64 = (2 * 3_600 + 18 * 60) * 1_000
        let json = """
        {
          "base_resp": { "status_code": 0 },
          "model_remains": [
            {
              "model_name": "general",
              "start_time": 1798171200000,
              "end_time": 1798189200000,
              "remains_time": \(remainsMs),
              "current_interval_total_count": 0,
              "current_interval_usage_count": 0,
              "current_interval_remaining_percent": 80,
              "current_interval_status": 1,
              "weekly_start_time": 1797652800000,
              "weekly_end_time": 1798257600000,
              "weekly_remains_time": 259200000,
              "current_weekly_total_count": 0,
              "current_weekly_usage_count": 0,
              "current_weekly_remaining_percent": 100,
              "current_weekly_status": 3
            },
            {
              "model_name": "video",
              "start_time": 1798171200000,
              "end_time": 1798257600000,
              "remains_time": 7200000,
              "current_interval_total_count": 3,
              "current_interval_usage_count": 1,
              "current_interval_remaining_percent": 66,
              "current_interval_status": 1,
              "weekly_start_time": 1797652800000,
              "weekly_end_time": 1798257600000,
              "weekly_remains_time": 259200000,
              "current_weekly_total_count": 21,
              "current_weekly_usage_count": 1,
              "current_weekly_remaining_percent": 95,
              "current_weekly_status": 1
            }
          ]
        }
        """
        let snapshot = try MiniMaxQuotaParser.parse(
            Data(json.utf8),
            context: ParsedMiniMaxParsingContext(
                completeness: .completeSuccess,
                sourceVersion: "1.0.19",
                region: "cn",
                catalogID: "minimax-token-plan-zh-cn-2026-08-10",
                contractVersion: "minimax-quota-v1",
                fetchedAt: fetchedAt
            )
        )
        let source = ProviderSourceIdentity(
            providerID: .miniMax,
            adapterID: MiniMaxDomainContract.adapterID,
            executableIdentity: MiniMaxDomainContract.executableIdentity,
            cliVersion: "1.0.19",
            schemaVersion: MiniMaxDomainContract.schemaVersion,
            contractVersion: MiniMaxDomainContract.quotaContractVersion
        )
        let domainData = try MiniMaxDomainMapper.map(snapshot, source: source)
        let state = ProviderReducer.reduce(
            state: ProviderBootstrap.initialState(
                id: .miniMax,
                capabilities: ProviderCapabilities(
                    contractVersion: MiniMaxDomainContract.quotaContractVersion,
                    loginMethod: .oauth,
                    hasOfficialDocumentation: true,
                    allowsExecutableSelection: true
                ),
                now: fetchedAt
            ),
            event: .refreshSucceeded(domainData),
            now: fetchedAt
        )

        let oneHourLater = fetchedAt.addingTimeInterval(3_600)
        let projection = LiveProviderProjectionMapper.map(state, now: oneHourLater)
        let metrics = try XCTUnwrap(projection.products.first?.metrics)
        let currentMetric = try XCTUnwrap(metrics.first { $0.title == "当前周期" })
        let weeklyMetric = try XCTUnwrap(metrics.first { $0.title == "每周" })
        let videoMetric = try XCTUnwrap(metrics.first { $0.title == "赠送视频额度" })
        let event = try XCTUnwrap(currentMetric.event)

        XCTAssertEqual(event.occursAt, try date(year: 2026, month: 12, day: 25, hour: 14, minute: 18))
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: currentMetric, displayMode: .dateTime, unitStyle: .chinese,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "12/25 14:18"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: currentMetric, displayMode: .officialDefault, unitStyle: .chinese,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "1小时18分"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: currentMetric, displayMode: .officialDefault, unitStyle: .english,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "1H 18Min"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: weeklyMetric, displayMode: .officialDefault, unitStyle: .chinese,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "2天23小时"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: videoMetric, displayMode: .officialDefault, unitStyle: .english,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "1H"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: videoMetric, displayMode: .dateTime, unitStyle: .chinese,
                relativeTo: oneHourLater, timeZone: shanghaiTimeZone
            ).text,
            "12/25 14:00"
        )

        let threeHoursLater = fetchedAt.addingTimeInterval(3 * 3_600)
        XCTAssertEqual(
            QuotaResetTimeFormatter.presentation(
                for: event, displayMode: .dateTime, unitStyle: .chinese,
                relativeTo: threeHoursLater, timeZone: shanghaiTimeZone
            ).text,
            "12/25 14:18"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.presentation(
                for: event, displayMode: .remainingTime, unitStyle: .english,
                relativeTo: threeHoursLater, timeZone: shanghaiTimeZone
            ).text,
            "已到时间"
        )
    }

    func testGrokSharedMainRowRespondsToDisplayModesWhileDetailLabelsStayIntact() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let weeklyReset = try date(year: 2026, month: 12, day: 28, hour: 17, minute: 0)
        let monthlyReset = try date(year: 2027, month: 1, day: 1, hour: 8, minute: 0)
        let iso = ISO8601DateFormatter()
        let json = """
        {
          "availability": "available",
          "weeklyIncludedStatus": { "status": "metered" },
          "weeklyIncludedUsage": {
            "usedCents": 4500,
            "budgetCents": 10000,
            "resetsAt": "\(iso.string(from: weeklyReset))"
          },
          "monthlyUsage": {
            "usedCents": 1200,
            "limitCents": 5000,
            "creditsUsedCents": 300,
            "resetsAt": "\(iso.string(from: monthlyReset))"
          }
        }
        """
        let domain = try GrokSharedQuotaMapper.map(
            Data(json.utf8), fetchedAt: now, sessionScope: "SYNTHETIC-RESET-DISPLAY"
        )
        let state = ProviderReducer.reduce(
            state: ProviderBootstrap.initialState(
                id: .grokBot,
                capabilities: ProviderCapabilities(
                    contractVersion: GrokSharedQuotaMapper.contractVersion,
                    loginMethod: nil,
                    hasOfficialDocumentation: true,
                    allowsExecutableSelection: false
                ),
                now: now
            ),
            event: .refreshSucceeded(domain),
            now: now
        )
        let projection = LiveProviderProjectionMapper.map(state, now: now)
        let metric = try XCTUnwrap(projection.products.first?.metrics.first)
        let event = try XCTUnwrap(metric.event)

        let official = QuotaResetTimeFormatter.presentation(
            for: event, displayMode: .officialDefault, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(official.text, "12/28 17:00")
        XCTAssertEqual(official.helpText, "下次重置：2026年12月28日 17:00")

        let remainingCN = QuotaResetTimeFormatter.presentation(
            for: event, displayMode: .remainingTime, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(remainingCN.text, "3天5小时")
        XCTAssertEqual(remainingCN.helpText, "下次重置：2026年12月28日 17:00（剩余 3天5小时）")

        let remainingEN = QuotaResetTimeFormatter.presentation(
            for: event, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(remainingEN.text, "3D 5H")
        XCTAssertEqual(remainingEN.helpText, "下次重置：2026年12月28日 17:00（剩余 3D 5H）")

        let detail = try XCTUnwrap(metric.detailText)
        XCTAssertTrue(detail.contains("周已用"))
        XCTAssertTrue(detail.contains("周剩余"))
        XCTAssertTrue(detail.contains("本月额外用量"))
        XCTAssertTrue(detail.contains("月用量重置"))
    }

    func testSwitchingDisplayPreferencesDoesNotTriggerNetworkRefreshOrChangeColorsOrAlerts() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let resetAt = try date(year: 2026, month: 12, day: 27, hour: 9, minute: 36)

        var manualRefreshCount = 0
        var providerProjection = Stage3ProviderProjection(
            id: .openAI,
            rowState: .connected,
            dataState: .fresh(asOf: now),
            products: [
                Stage3QuotaProductProjection(
                    id: "openai-codex",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "openai-codex-weekly",
                            title: "Codex",
                            windowBadge: "每周",
                            value: .percent(value: 25, direction: .remaining),
                            event: Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .absoluteDateTime),
                            dataState: .fresh(asOf: now)
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )
        let snapshotBefore = providerProjection
        let memory = Stage3MemoryProjection(
            pressure: .normal, fields: [], history: [], capturedAt: now, origin: .runtime
        )
        let viewModel = MenuPanelViewModel(
            snapshot: Stage3AppProjection(providers: [providerProjection], memory: memory)
        )
        viewModel.configureRuntimeActions(
            onPanelPresented: {},
            onManualRefresh: { manualRefreshCount += 1 },
            onSetProviderEnabled: { _, _ in },
            onSetGlobalRefreshFrequency: { _ in },
            onSetProviderRefreshOverride: { _, _ in },
            onRedetectProvider: { _ in },
            onLoginProvider: { _, _ in .unsupported },
            onSelectProviderExecutable: { _ in .cancelled },
            onClearQuotaCache: { .completed },
            onLoadSafeDiagnostics: { .loaded([]) },
            onMemoryPageVisibilityChanged: { _ in }
        )

        let suite = "io.github.obisoldbee.UsageButler.Tests.NoSideEffects." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let metric = try XCTUnwrap(providerProjection.products.first?.metrics.first)
        let baselineBand = QuotaAvailabilityBand.band(
            value: metric.value, asOf: now, now: now, refreshIntervalSeconds: 300
        )
        let baselinePresentation = QuotaMetricPresentation(metric: metric, mode: .source)

        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                defaults.set(mode.rawValue, forKey: ResetTimeDisplayMode.preferenceKey)
                defaults.set(unit.rawValue, forKey: RemainingTimeUnitStyle.preferenceKey)
                _ = QuotaResetTimeFormatter.presentation(
                    for: try XCTUnwrap(metric.event),
                    displayMode: mode,
                    unitStyle: unit,
                    relativeTo: now,
                    timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(
                    QuotaAvailabilityBand.band(value: metric.value, asOf: now, now: now, refreshIntervalSeconds: 300),
                    baselineBand
                )
                XCTAssertEqual(
                    QuotaMetricPresentation(metric: metric, mode: .source).valueText,
                    baselinePresentation.valueText
                )
                XCTAssertEqual(
                    QuotaMetricPresentation(metric: metric, mode: .source).progressFraction,
                    baselinePresentation.progressFraction
                )
            }
        }

        XCTAssertEqual(manualRefreshCount, 0)
        XCTAssertEqual(providerProjection, snapshotBefore)
        providerProjection = viewModel.snapshot.providers[0]
        XCTAssertEqual(providerProjection, snapshotBefore)
    }

    func testLiveCountdownScheduleCoversEntitlementMainAndDetailsWithoutDuplicatingAntigravity() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let resetAt = now.addingTimeInterval(3_600)

        let absoluteOnlyProvider = Stage3ProviderProjection(
            id: .openAI,
            rowState: .connected,
            products: [
                Stage3QuotaProductProjection(
                    id: "codex",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "codex-weekly",
                            title: "Codex",
                            value: .percent(value: 80, direction: .remaining),
                            event: Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .absoluteDateTime)
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )
        let countdownProvider = Stage3ProviderProjection(
            id: .miniMax,
            rowState: .connected,
            products: [
                Stage3QuotaProductProjection(
                    id: "token-plan",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "minimax-current",
                            title: "当前周期",
                            value: .percent(value: 20, direction: .used),
                            event: Stage3TimeEvent(kind: .reset, occursAt: resetAt, style: .relativeCountdown)
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )
        let entitlementMainProvider = Stage3ProviderProjection(
            id: .openAI,
            rowState: .connected,
            products: [
                Stage3QuotaProductProjection(
                    id: "entitlement-main",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "reset-card",
                            title: "重置权益",
                            value: .entitlement(availableCount: 1),
                            event: Stage3TimeEvent(kind: .entitlementExpiry, occursAt: resetAt, style: .absoluteDateTime)
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )
        let entitlementDetailsOnlyProvider = Stage3ProviderProjection(
            id: .openAI,
            rowState: .connected,
            products: [
                Stage3QuotaProductProjection(
                    id: "entitlement-details",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "reset-card-details",
                            title: "重置权益",
                            value: .entitlement(availableCount: 2),
                            event: nil,
                            resetEntitlements: [
                                Stage3ResetEntitlementItem(id: "card-dated", title: "Full reset", expiresAt: resetAt),
                                Stage3ResetEntitlementItem(id: "card-unknown", title: "Full reset", expiresAt: nil)
                            ]
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )
        let entitlementUndatedOnlyProvider = Stage3ProviderProjection(
            id: .openAI,
            rowState: .connected,
            products: [
                Stage3QuotaProductProjection(
                    id: "entitlement-undated",
                    metrics: [
                        Stage3QuotaMetricProjection(
                            id: "reset-card-undated",
                            title: "重置权益",
                            value: .entitlement(availableCount: 1),
                            event: nil,
                            resetEntitlements: [
                                Stage3ResetEntitlementItem(id: "card-unknown", title: "Full reset", expiresAt: nil)
                            ]
                        )
                    ]
                )
            ],
            capturedAt: now,
            origin: .runtime
        )

        // Date-time mode never needs a provider countdown tick.
        XCTAssertFalse(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [absoluteOnlyProvider, countdownProvider, entitlementMainProvider],
                displayMode: .dateTime
            )
        )
        // P2 fix: empty providers list never starts an outer TimelineView (Antigravity owns its own single tick).
        XCTAssertFalse(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [],
                displayMode: .remainingTime
            )
        )
        // Official default: only sources defaulting to countdown trigger the provider tick.
        XCTAssertFalse(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [absoluteOnlyProvider, entitlementMainProvider],
                displayMode: .officialDefault
            )
        )
        XCTAssertTrue(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [countdownProvider],
                displayMode: .officialDefault
            )
        )
        // Remaining time: both OpenAI entitlement main row and dated expanded detail items trigger the tick.
        XCTAssertTrue(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [entitlementMainProvider],
                displayMode: .remainingTime
            )
        )
        XCTAssertTrue(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [entitlementDetailsOnlyProvider],
                displayMode: .remainingTime
            )
        )
        XCTAssertFalse(
            QuotaResetTimeFormatter.usesLiveCountdown(
                providers: [entitlementUndatedOnlyProvider],
                displayMode: .remainingTime
            )
        )
    }

    func testAlertMessagesKeepFullNextResetAndNextRefreshCopyRegardlessOfDisplayPreferences() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let nextReset = try date(year: 2026, month: 12, day: 27, hour: 14, minute: 35)

        let antigravityRow = QuotaAlertMessage.antigravityRow(
            group: "Gemini Models",
            window: .weekly,
            remaining: 100,
            nextReset: nextReset
        )
        let antigravityPayload = QuotaAlertMessage.make(.reset, rows: [antigravityRow], provider: "Antigravity")
        XCTAssertTrue(antigravityPayload.bodyLines.first?.contains("下次重置 ") == true)

        let source = ProviderSourceIdentity(
            providerID: .ark,
            adapterID: ArkDomainContract.adapterID,
            executableIdentity: ArkDomainContract.executableIdentity,
            cliVersion: "1.0.0",
            schemaVersion: ArkDomainContract.schemaVersion,
            contractVersion: ArkDomainContract.quotaContractVersion
        )
        let codingIdentity = MetricSourceIdentity(
            providerID: .ark,
            sourceProductID: "coding-plan",
            sourceBucketID: "weekly",
            sourceMetricID: "usage"
        )
        let codingMetric = QuotaMetric(
            id: MetricID(sourceIdentity: codingIdentity),
            sourceMetricID: "usage",
            sourceLabel: "weekly",
            window: QuotaWindow(
                kind: .weekly,
                duration: 7 * 86_400,
                startsAt: nil,
                endsAt: nextReset,
                timeEvent: QuotaTimeEvent(kind: .refresh, occursAt: nextReset)
            ),
            value: .percent(DirectedPercent(sourceValue: 0, sourceDirection: .used)),
            sourceStatus: nil,
            provenance: MetricProvenance(
                sourceIdentity: codingIdentity,
                providerSource: source,
                fetchedAt: now
            ),
            state: QuotaNodeState.authoritativeData(asOf: now)
        )
        let data = ProviderQuotaData(
            providerID: .ark,
            source: source,
            fetchedAt: now,
            products: [
                QuotaProductData(
                    id: ProductID(providerID: .ark, sourceProductID: "coding-plan"),
                    sourceProductID: "coding-plan",
                    titleKey: "provider.ark.product.coding-plan",
                    canonicalOrder: 1,
                    planLevel: nil,
                    state: QuotaNodeState.authoritativeData(asOf: now),
                    metrics: [codingMetric]
                )
            ],
            balances: [],
            resetEntitlements: []
        )
        let status = QuotaMetricStatus(
            providerID: .ark,
            metricKey: QuotaExhaustionEvaluator.stableMetricKey(for: codingIdentity),
            productLabel: "Coding Plan",
            windowLabel: "每周",
            usageSummary: "已用 0%",
            cycleKey: "weekly-2026-12-27",
            resetAt: nextReset,
            isExhausted: false
        )
        let codingPayload = QuotaAlertMessage.make(.reset, [status], data: data)
        XCTAssertTrue(codingPayload.bodyLines.first?.contains("下次刷新 ") == true)
    }

    func testAllFiveProvidersThreeModesTwoUnitsAndMissingEventDistinctions() throws {
        let now = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 0)
        let iso = ISO8601DateFormatter()

        // 1. OpenAI: Codex (5h), Reset Entitlement (4d 10h 18m -> 12/29 22:18 / 4天10小时 / 4D 10H), Credits (—)
        let openAICodexReset = try date(year: 2026, month: 12, day: 25, hour: 13, minute: 17)
        let openAIExpiry = try date(year: 2026, month: 12, day: 29, hour: 22, minute: 18)
        let openAIRateLimitsJSON = """
        {
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": {
                "usedPercent": 25,
                "windowDurationMins": 300,
                "resetsAt": \(Int64(openAICodexReset.timeIntervalSince1970))
              },
              "credits": {
                "hasCredits": true,
                "unlimited": false,
                "balance": "12.5"
              }
            }
          },
          "rateLimitResetCredits": {
            "availableCount": 2,
            "details": [
              {
                "id": "card-1",
                "status": "available",
                "grantedAt": \(Int64(now.addingTimeInterval(-3_600).timeIntervalSince1970)),
                "expiresAt": \(Int64(openAIExpiry.timeIntervalSince1970)),
                "title": "Full reset"
              }
            ]
          }
        }
        """
        let openAIRateLimits = try OpenAIQuotaProjector.projectRateLimits(
            OpenAIAppServerDecoder.decodeRateLimitsRead(from: Data(openAIRateLimitsJSON.utf8))
        )
        let openAISource = ProviderSourceIdentity(
            providerID: .openAI,
            adapterID: "openai-app-server",
            executableIdentity: "codex",
            cliVersion: "1.0.0",
            schemaVersion: "v1",
            contractVersion: "openai-v1"
        )
        let openAIMapped = try OpenAIQuotaDomainMapper.map(
            account: nil, rateLimits: openAIRateLimits, source: openAISource, fetchedAt: now
        )
        let openAIState = ProviderReducer.reduce(
            state: ProviderBootstrap.initialState(
                id: .openAI,
                capabilities: ProviderCapabilities(
                    contractVersion: "openai-v1", loginMethod: nil,
                    hasOfficialDocumentation: true, allowsExecutableSelection: true
                ),
                now: now
            ),
            event: .refreshSucceeded(openAIMapped.data),
            now: now
        )
        let openAIProjection = LiveProviderProjectionMapper.map(openAIState, now: now)
        let openAIMetrics = openAIProjection.products.flatMap(\.metrics)
        let codexMetric = try XCTUnwrap(openAIMetrics.first { $0.title == "Codex" })
        let entitlementMetric = try XCTUnwrap(openAIMetrics.first { $0.title == "重置权益" })
        let creditsMetric = try XCTUnwrap(openAIMetrics.first { $0.title == "Credits" })

        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: codexMetric, displayMode: .officialDefault, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "12/25 13:17"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: codexMetric, displayMode: .dateTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "12/25 13:17"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: codexMetric, displayMode: .remainingTime, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "1小时17分"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: codexMetric, displayMode: .remainingTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "1H 17Min"
        )

        // OpenAI Reset Entitlement follows global mode & unit with no "到期" suffix.
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: entitlementMetric, displayMode: .officialDefault, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "12/29 22:18"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: entitlementMetric, displayMode: .dateTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "12/29 22:18"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: entitlementMetric, displayMode: .remainingTime, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "4天10小时"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: entitlementMetric, displayMode: .remainingTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "4D 10H"
        )
        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                XCTAssertEqual(
                    QuotaResetTimeFormatter.rowPresentation(
                        metric: creditsMetric, displayMode: mode, unitStyle: unit,
                        relativeTo: now, timeZone: shanghaiTimeZone
                    ).text,
                    "—"
                )
            }
        }

        // 2. Volcengine Ark (1B + 2A + no "刷新"/"重置" suffix across all 3 modes)
        let agentReset = try date(year: 2026, month: 12, day: 25, hour: 12, minute: 40)
        let codingReset = try date(year: 2026, month: 12, day: 26, hour: 15, minute: 0)
        let arkJSON = """
        {
          "viewer": {},
          "items": [
            {
              "product": "agent-plan",
              "tier": "medium",
              "subscribed": true,
              "periods": [
                { "label": "5h", "percent": 46, "reset_at": "\(iso.string(from: agentReset))" }
              ]
            },
            {
              "product": "coding-plan",
              "tier": "pro",
              "subscribed": true,
              "periods": [
                { "label": "session", "percent": 0, "reset_at": null },
                { "label": "weekly", "percent": 25, "reset_at": "\(iso.string(from: codingReset))" }
              ]
            }
          ]
        }
        """
        let arkSnapshot = try ArkUsagePlanParser.parse(
            Data(arkJSON.utf8),
            context: ParsedArkParsingContext(
                completeness: .completeSuccess,
                authoritativeDiscovery: true,
                sourceVersion: "1.0.0",
                fetchedAt: now
            )
        )
        let arkSource = ProviderSourceIdentity(
            providerID: .ark,
            adapterID: ArkDomainContract.adapterID,
            executableIdentity: ArkDomainContract.executableIdentity,
            cliVersion: "1.0.0",
            schemaVersion: ArkDomainContract.schemaVersion,
            contractVersion: ArkDomainContract.quotaContractVersion
        )
        let arkDomain = try ArkDomainMapper.map(arkSnapshot, source: arkSource)
        let arkState = ProviderReducer.reduce(
            state: ProviderBootstrap.initialState(
                id: .ark,
                capabilities: ProviderCapabilities(
                    contractVersion: ArkDomainContract.quotaContractVersion, loginMethod: .sso,
                    hasOfficialDocumentation: true, allowsExecutableSelection: true
                ),
                now: now
            ),
            event: .refreshSucceeded(arkDomain),
            now: now
        )
        let arkProjection = LiveProviderProjectionMapper.map(arkState, now: now)
        let agentMetric = try XCTUnwrap(arkProjection.products.first { $0.sourceProductID == "agent-plan" }?.metrics.first)
        let codingProducts = try XCTUnwrap(arkProjection.products.first { $0.sourceProductID == "coding-plan" }?.metrics)
        let codingSessionMetric = try XCTUnwrap(codingProducts.first { $0.windowBadge == "当前会话" })
        let codingWeeklyMetric = try XCTUnwrap(codingProducts.first { $0.title == "每周" })

        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: agentMetric, displayMode: .officialDefault, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "40分钟"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: agentMetric, displayMode: .officialDefault, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "40Min"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: agentMetric, displayMode: .dateTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "12/25 12:40"
        )

        // Coding Plan removes "刷新" visually across all 3 modes while Tooltip/VO preserves "下次刷新".
        let codingOfficialCN = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .officialDefault, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingOfficialCN.text, "1天3小时")
        assertNoActionSuffixes(codingOfficialCN.text)
        XCTAssertEqual(codingOfficialCN.helpText, "下次刷新：2026年12月26日 15:00（剩余 1天3小时）")
        XCTAssertEqual(codingOfficialCN.accessibilityLabel, "下次刷新：2026年12月26日 15:00（剩余 1天3小时）")

        let codingOfficialEN = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .officialDefault, unitStyle: .english,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingOfficialEN.text, "1D 3H")
        assertNoActionSuffixes(codingOfficialEN.text)
        XCTAssertEqual(codingOfficialEN.helpText, "下次刷新：2026年12月26日 15:00（剩余 1D 3H）")

        let codingDateTime = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .dateTime, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingDateTime.text, "12/26 15:00")
        assertNoActionSuffixes(codingDateTime.text)
        XCTAssertEqual(codingDateTime.helpText, "下次刷新：2026年12月26日 15:00")
        XCTAssertEqual(codingDateTime.accessibilityLabel, "下次刷新：2026年12月26日 15:00")

        let codingRemainingCN = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .remainingTime, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingRemainingCN.text, "1天3小时")
        assertNoActionSuffixes(codingRemainingCN.text)

        let codingRemainingEN = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingRemainingEN.text, "1D 3H")
        assertNoActionSuffixes(codingRemainingEN.text)

        let codingPastDue = QuotaResetTimeFormatter.rowPresentation(
            metric: codingWeeklyMetric, displayMode: .remainingTime, unitStyle: .english,
            relativeTo: codingReset.addingTimeInterval(120), timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(codingPastDue.text, "已到时间")
        XCTAssertEqual(codingPastDue.helpText, "下次刷新：2026年12月26日 15:00（已到时间）")

        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                XCTAssertEqual(
                    QuotaResetTimeFormatter.rowPresentation(
                        metric: codingSessionMetric, displayMode: mode, unitStyle: unit,
                        relativeTo: now, timeZone: shanghaiTimeZone
                    ).text,
                    "—"
                )
            }
        }

        // 3. Antigravity: normal / unknown ("时间未知") / expired ("数据已过期")
        let agNormalReset = try date(year: 2026, month: 12, day: 25, hour: 15, minute: 25)
        let agExpiredReset = try date(year: 2026, month: 12, day: 25, hour: 11, minute: 50)
        let agJSON = """
        {
          "status": "SUCCESS",
          "num_turns": 0,
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "id": "gem-5h", "window": "5h", "remaining_fraction": 0.88, "reset_time": "\(iso.string(from: agNormalReset))" },
                    { "id": "gem-wk", "window": "weekly", "remaining_fraction": 0.64, "reset_time": null }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    { "id": "cg-5h", "window": "5h", "remaining_fraction": 0.50, "reset_time": "\(iso.string(from: agExpiredReset))" }
                  ]
                }
              ]
            }
          }
        }
        """
        let agSnapshot = try AntigravityQuotaSnapshot.parse(agJSON, importedAt: now)
        let gemNormal = agSnapshot.groups[0].buckets[0]
        let gemUnknown = agSnapshot.groups[0].buckets[1]
        let cgExpired = agSnapshot.groups[1].buckets[0]

        let agNormalMetric = Stage3QuotaMetricProjection(
            id: gemNormal.id,
            title: "五小时",
            value: .percent(value: 88, direction: .remaining),
            event: gemNormal.resetAt.map { .init(kind: .reset, occursAt: $0, style: .absoluteDateTime) }
        )
        let agUnknownMetric = Stage3QuotaMetricProjection(
            id: gemUnknown.id,
            title: "每周",
            value: .percent(value: 64, direction: .remaining),
            event: nil
        )
        let agExpiredMetric = Stage3QuotaMetricProjection(
            id: cgExpired.id,
            title: "五小时",
            value: .percent(value: 50, direction: .remaining),
            event: cgExpired.resetAt.map { .init(kind: .reset, occursAt: $0, style: .absoluteDateTime) }
        )

        let agOfficial = QuotaResetTimeFormatter.rowPresentation(
            metric: agNormalMetric, isGroupedWindow: true, expired: false,
            displayMode: .officialDefault, unitStyle: .chinese,
            relativeTo: now, timeZone: shanghaiTimeZone
        )
        XCTAssertEqual(agOfficial.text, "12/25 15:25")
        XCTAssertEqual(agOfficial.helpText, "下次重置：2026年12月25日 15:25")

        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: agNormalMetric, isGroupedWindow: true, expired: false,
                displayMode: .remainingTime, unitStyle: .chinese,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "3小时25分"
        )
        XCTAssertEqual(
            QuotaResetTimeFormatter.rowPresentation(
                metric: agNormalMetric, isGroupedWindow: true, expired: false,
                displayMode: .remainingTime, unitStyle: .english,
                relativeTo: now, timeZone: shanghaiTimeZone
            ).text,
            "3H 25Min"
        )

        for mode in ResetTimeDisplayMode.allCases {
            for unit in RemainingTimeUnitStyle.allCases {
                let unknownResult = QuotaResetTimeFormatter.rowPresentation(
                    metric: agUnknownMetric, isGroupedWindow: true, expired: false,
                    displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(unknownResult.text, "时间未知")
                XCTAssertEqual(unknownResult.helpText, "重置时间未知")
                XCTAssertEqual(unknownResult.accessibilityLabel, "重置时间未知")

                let expiredResult = QuotaResetTimeFormatter.rowPresentation(
                    metric: agExpiredMetric, isGroupedWindow: true, expired: true,
                    displayMode: mode, unitStyle: unit,
                    relativeTo: now, timeZone: shanghaiTimeZone
                )
                XCTAssertEqual(expiredResult.text, "数据已过期")
                XCTAssertEqual(expiredResult.helpText, "数据已过期（原定下次重置：2026年12月25日 11:50）")
                XCTAssertEqual(expiredResult.accessibilityLabel, "数据已过期（原定下次重置：2026年12月25日 11:50）")
            }
        }
    }
}
