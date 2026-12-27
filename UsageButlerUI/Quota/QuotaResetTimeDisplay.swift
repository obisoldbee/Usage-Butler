import Foundation
import UsageButlerCore

/// A local presentation preference for quota reset, refresh, and entitlement timestamps.
/// Changing this never mutates Domain models, caches, schedules, or alerts.
public enum ResetTimeDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case officialDefault
    case dateTime
    case remainingTime

    public static let preferenceKey = "usageButler.settings.v1.resetTimeDisplayMode"

    public var id: String { rawValue }

    public static func validated(storedValue: String) -> Self {
        Self(rawValue: storedValue) ?? .officialDefault
    }

    public var title: String {
        switch self {
        case .officialDefault: String(localized: "官方默认")
        case .dateTime: String(localized: "日期时间")
        case .remainingTime: String(localized: "剩余时间")
        }
    }

    public var disablesRemainingTimeUnit: Bool {
        self == .dateTime
    }

    public func resolvedStyle(sourceDefault: Stage3TimeStyle) -> Stage3TimeStyle {
        switch self {
        case .officialDefault: sourceDefault
        case .dateTime: .absoluteDateTime
        case .remainingTime: .relativeCountdown
        }
    }
}

/// A local unit preference for remaining-time countdown rendering.
public enum RemainingTimeUnitStyle: String, CaseIterable, Identifiable, Sendable {
    case chinese
    case english

    public static let preferenceKey = "usageButler.settings.v1.remainingTimeUnitStyle"

    public var id: String { rawValue }

    public static func validated(storedValue: String) -> Self {
        Self(rawValue: storedValue) ?? .chinese
    }

    public var title: String {
        switch self {
        case .chinese: String(localized: "天/小时/分")
        case .english: "D/H/Min"
        }
    }

    public var exampleText: String {
        switch self {
        case .chinese: String(localized: "示例：3天5小时 · 1小时17分")
        case .english: String(localized: "示例：3D 5H · 1H 17Min")
        }
    }

    public func settingsSubtitle(for displayMode: ResetTimeDisplayMode) -> String {
        if displayMode.disablesRemainingTimeUnit {
            return String(localized: "仅在显示剩余时间时生效")
        }
        return exampleText
    }
}

/// Visual label paired with full-semantic tooltip and VoiceOver descriptions.
public struct QuotaEventPresentation: Equatable, Sendable {
    public let text: String
    public let helpText: String?
    public let accessibilityLabel: String

    public init(text: String, helpText: String?, accessibilityLabel: String) {
        self.text = text
        self.helpText = helpText
        self.accessibilityLabel = accessibilityLabel
    }
}

public enum QuotaResetTimeFormatter {
    /// Local countdown refresh cadence while the panel is open and showing
    /// remaining-time labels. Pure UI re-evaluation; never initiates network I/O.
    public static let countdownTickInterval: TimeInterval = 30

    public static let unknownResetTimePresentation = QuotaEventPresentation(
        text: String(localized: "时间未知"),
        helpText: String(localized: "重置时间未知"),
        accessibilityLabel: String(localized: "重置时间未知")
    )

    public static let unknownEntitlementExpiryPresentation = QuotaEventPresentation(
        text: String(localized: "时间未知"),
        helpText: String(localized: "到期时间未知"),
        accessibilityLabel: String(localized: "到期时间未知")
    )

    public static let notApplicablePresentation = QuotaEventPresentation(
        text: "—",
        helpText: nil,
        accessibilityLabel: "—"
    )

    public static func expiredPresentation(
        originalEvent: Stage3TimeEvent?,
        timeZone: TimeZone = .current
    ) -> QuotaEventPresentation {
        let label = String(localized: "数据已过期")
        if let originalEvent, originalEvent.occursAt.timeIntervalSinceReferenceDate.isFinite {
            let fullDate = fullDateTimeText(originalEvent.occursAt, timeZone: timeZone)
            let detail = String(localized: "数据已过期（原定下次重置：\(fullDate)）")
            return QuotaEventPresentation(
                text: label,
                helpText: detail,
                accessibilityLabel: detail
            )
        }
        return QuotaEventPresentation(
            text: label,
            helpText: label,
            accessibilityLabel: label
        )
    }

    public static func rowPresentation(
        metric: Stage3QuotaMetricProjection,
        isGroupedWindow: Bool = false,
        expired: Bool = false,
        displayMode: ResetTimeDisplayMode = .officialDefault,
        unitStyle: RemainingTimeUnitStyle = .chinese,
        relativeTo now: Date = .now,
        timeZone: TimeZone = .current
    ) -> QuotaEventPresentation {
        if isGroupedWindow {
            if expired {
                return expiredPresentation(originalEvent: metric.event, timeZone: timeZone)
            }
            if metric.event == nil {
                return unknownResetTimePresentation
            }
        }
        guard let event = metric.event else {
            if case .entitlement = metric.value {
                return unknownEntitlementExpiryPresentation
            }
            return notApplicablePresentation
        }
        return presentation(
            for: event,
            displayMode: displayMode,
            unitStyle: unitStyle,
            relativeTo: now,
            timeZone: timeZone
        )
    }

    public static func entitlementDetailPresentation(
        expiresAt: Date?,
        displayMode: ResetTimeDisplayMode = .officialDefault,
        unitStyle: RemainingTimeUnitStyle = .chinese,
        relativeTo now: Date = .now,
        timeZone: TimeZone = .current
    ) -> QuotaEventPresentation {
        guard let expiresAt else {
            return unknownEntitlementExpiryPresentation
        }
        return presentation(
            for: Stage3TimeEvent(
                kind: .entitlementExpiry,
                occursAt: expiresAt,
                style: .absoluteDateTime
            ),
            displayMode: displayMode,
            unitStyle: unitStyle,
            relativeTo: now,
            timeZone: timeZone
        )
    }

    public static func presentation(
        for event: Stage3TimeEvent,
        displayMode: ResetTimeDisplayMode = .officialDefault,
        unitStyle: RemainingTimeUnitStyle = .chinese,
        relativeTo now: Date = .now,
        timeZone: TimeZone = .current
    ) -> QuotaEventPresentation {
        guard event.occursAt.timeIntervalSinceReferenceDate.isFinite else {
            return event.kind == .entitlementExpiry
                ? unknownEntitlementExpiryPresentation
                : unknownResetTimePresentation
        }

        let compactDate = compactDateTimeText(event.occursAt, timeZone: timeZone)
        let fullDate = fullDateTimeText(event.occursAt, timeZone: timeZone)
        let effectiveStyle = displayMode.resolvedStyle(sourceDefault: event.style)
        let action: String
        switch event.kind {
        case .reset: action = String(localized: "下次重置")
        case .refresh: action = String(localized: "下次刷新")
        case .entitlementExpiry: action = String(localized: "到期时间")
        }

        switch effectiveStyle {
        case .absoluteDateTime:
            // Date-time presentation carries no frozen parenthesized countdown.
            let semantic = "\(action)：\(fullDate)"
            return QuotaEventPresentation(
                text: compactDate,
                helpText: semantic,
                accessibilityLabel: semantic
            )

        case .relativeCountdown:
            let remaining = event.occursAt.timeIntervalSince(now)
            let durationText = remainingDurationText(
                until: event.occursAt,
                relativeTo: now,
                unitStyle: unitStyle
            )
            let semantic: String
            if !remaining.isFinite {
                semantic = "\(action)：\(fullDate)"
            } else if remaining <= 0 {
                semantic = "\(action)：\(fullDate)（\(String(localized: "已到时间"))）"
            } else {
                semantic = "\(action)：\(fullDate)（\(String(localized: "剩余")) \(durationText)）"
            }
            return QuotaEventPresentation(
                text: durationText,
                helpText: semantic,
                accessibilityLabel: semantic
            )
        }
    }

    public static func compactDateTimeText(
        _ date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = gregorianCalendar(timeZone: timeZone)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }

    public static func fullDateTimeText(
        _ date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = gregorianCalendar(timeZone: timeZone)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter.string(from: date)
    }

    public static func remainingDurationText(
        until occursAt: Date,
        relativeTo now: Date,
        unitStyle: RemainingTimeUnitStyle
    ) -> String {
        let remaining = occursAt.timeIntervalSince(now)
        guard remaining.isFinite,
              occursAt.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite else {
            return String(localized: "时间未知")
        }
        if remaining <= 0 {
            return String(localized: "已到时间")
        }
        if remaining < 60 {
            return unitStyle == .chinese ? String(localized: "<1分钟") : "<1Min"
        }

        let flooredMinutes = floor(remaining / 60)
        guard flooredMinutes < Double(Int.max) else {
            return String(localized: "时间未知")
        }
        let totalMinutes = Int(flooredMinutes)
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            if hours > 0 {
                return unitStyle == .chinese
                    ? String(localized: "\(days)天\(hours)小时")
                    : "\(days)D \(hours)H"
            }
            return unitStyle == .chinese
                ? String(localized: "\(days)天")
                : "\(days)D"
        }
        if hours > 0 {
            if minutes > 0 {
                return unitStyle == .chinese
                    ? String(localized: "\(hours)小时\(minutes)分")
                    : "\(hours)H \(minutes)Min"
            }
            return unitStyle == .chinese
                ? String(localized: "\(hours)小时")
                : "\(hours)H"
        }
        return unitStyle == .chinese
            ? String(localized: "\(minutes)分钟")
            : "\(minutes)Min"
    }

    /// Evaluates whether the outer provider list needs a local 30-second countdown
    /// schedule. Antigravity is a sibling card that owns its own single freshness/countdown
    /// schedule, preventing nested duplicate timers.
    public static func usesLiveCountdown(
        providers: [Stage3ProviderProjection],
        displayMode: ResetTimeDisplayMode
    ) -> Bool {
        switch displayMode {
        case .dateTime:
            return false
        case .remainingTime:
            return providers.contains { provider in
                provider.products.contains { product in
                    product.metrics.contains { metric in
                        metric.event != nil
                            || (metric.resetEntitlements?.contains { $0.expiresAt != nil } == true)
                    }
                }
            }
        case .officialDefault:
            return providers.contains { provider in
                provider.products.contains { product in
                    product.metrics.contains { metric in
                        metric.event?.style == .relativeCountdown
                    }
                }
            }
        }
    }

    private static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}
