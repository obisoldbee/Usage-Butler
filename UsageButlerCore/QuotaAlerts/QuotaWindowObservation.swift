import Foundation
import CryptoKit
import UsageButlerDomain

/// A real window transition needs two comparable fresh reads. A timer, first
/// read, moved future target, account switch or stale row cannot open a window.
enum QuotaWindowObservation {
    static let antigravitySourceID = "antigravity"

    private enum ExhaustionWindow {
        case reportedStart
        case fixedDuration(TimeInterval)

        func isSuccessor(start: Date?, end: Date, of old: Sample, tolerance: TimeInterval) -> Bool {
            switch self {
            case .reportedStart:
                guard let start, let priorStart = old.start else { return false }
                return start > priorStart && start > old.at && abs(start.timeIntervalSince(old.end)) <= tolerance
            case let .fixedDuration(duration):
                // The CLI supplies a reset deadline but no start timestamp.
                return abs(end.timeIntervalSince(old.end) - duration) <= tolerance
            }
        }
    }

    private struct Sample: Codable {
        let at: Date
        let start: Date?
        let end: Date
        let remaining: Decimal
        let stableSince: Date
        let reachedLimitInWindow: Bool?
        let resetPending: Bool?
        // Keep the on-disk keys from when only MiniMax used this policy.
        // An older sample with a measured zero can still arm a reset.
        private enum CodingKeys: String, CodingKey {
            case at, start, end, remaining, stableSince
            case reachedLimitInWindow = "miniMaxReachedLimit"
            case resetPending = "miniMaxResetPending"
        }

        var reachedLimit: Bool { reachedLimitInWindow == true || remaining == 0 }
    }

    private static func previous(_ key: String, in markers: [String: String]) -> Sample? {
        markers["quota-window-v1|" + key].flatMap { try? JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }
    }

    static func previousEnd(_ key: String, in markers: [String: String]) -> Date? {
        previous(key, in: markers)?.end
    }

    static func remaining(_ value: QuotaMetricValue) -> Decimal? {
        switch value {
        case let .percent(p) where p.sourceDirection != .neutral && (0...100).contains(p.sourceValue):
            return p.sourceDirection == .used ? 100 - p.sourceValue : p.sourceValue
        case let .usedTotal(v) where v.total > 0 && (0...v.total).contains(v.used):
            return (v.total - v.used) / v.total * 100
        case let .count(v) where v.sourceDirection != .neutral:
            guard let total = v.total, total > 0, (0...total).contains(v.sourceValue) else { return nil }
            return (v.sourceDirection == .used ? total - v.sourceValue : v.sourceValue) / total * 100
        default: return nil
        }
    }

    static func actionable(_ data: ProviderQuotaData) -> [QuotaMetricStatus] {
        let values = Dictionary(data.products.flatMap(\.metrics).map {
            (QuotaExhaustionEvaluator.stableMetricKey(for: $0.id.sourceIdentity), $0.value)
        }, uniquingKeysWith: { a, _ in a })
        return QuotaExhaustionEvaluator.statuses(in: data).filter { status in
            guard let value = values[status.metricKey] else { return true } // balance or entitlement
            if remaining(value) != nil { return true }
            switch value {
            case .unlimited: return true
            case let .count(n): return n.sourceDirection == .remaining && n.total == nil && n.sourceValue >= 0
            default: return false
            }
        }
    }

    static func consume(_ data: ProviderQuotaData, statuses: [QuotaMetricStatus],
                        into markers: inout [String: String]) -> [QuotaMetricStatus] {
        let available = Dictionary(statuses.map { ($0.metricKey, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [QuotaMetricStatus] = []
        for product in data.products {
            for m in product.metrics {
                let key = QuotaExhaustionEvaluator.stableMetricKey(for: m.id.sourceIdentity)
                let miniMax = data.providerID == .miniMax
                if miniMax {
                    let bucket = m.id.sourceIdentity.sourceBucketID
                    guard bucket == "general.current_interval" || bucket == "general.weekly",
                          m.window?.startsAt != nil, m.window?.endsAt != nil else { continue }
                }
                guard let status = available[key], let w = m.window,
                      data.providerID != .grokBot || (data.source.sessionScope != nil && w.startsAt != nil && w.endsAt != nil),
                      !(data.providerID == .openAI && product.sourceProductID == "codex" && w.kind == .weekly),
                      case let .fresh(at) = m.state.freshness, let left = remaining(m.value),
                      let event = w.timeEvent, event.kind == .reset || event.kind == .refresh,
                      (w.endsAt ?? event.occursAt) > at,
                      w.startsAt.map({ $0 <= at && $0 < (w.endsAt ?? event.occursAt) }) ?? true else { continue }
                if observe(key: key, at: at, start: w.startsAt, end: w.endsAt ?? event.occursAt,
                           remaining: left, kind: event.kind,
                           exhaustionWindow: miniMax ? .reportedStart : nil, into: &markers) {
                    result.append(status)
                }
            }
        }
        return result
    }

    static func antigravityResets(
        _ snapshot: AntigravityQuotaSnapshot, into markers: inout [String: String]
    ) -> [(group: String, window: AntigravityQuotaSnapshot.Window, remaining: Decimal, nextReset: Date)] {
        let at = snapshot.importedAt
        return snapshot.groups.flatMap { group in
            group.buckets.compactMap { bucket in
                guard let fraction = bucket.remainingFraction, (0...1).contains(fraction),
                      let end = bucket.resetAt, end > at else { return nil }
                let left = fraction * 100
                let source = antigravitySourceID
                let key = "metric|\(source.utf8.count):\(source)|\(group.name.utf8.count):\(group.name)|\(bucket.window.rawValue)|\(bucket.id)"
                let exhaustionWindow: ExhaustionWindow? = bucket.window == .fiveHour ? .fixedDuration(5 * 3600) : nil
                guard observe(key: key, at: at, start: nil, end: end, remaining: left,
                              kind: .reset, exhaustionWindow: exhaustionWindow, into: &markers) else { return nil }
                return (group.name, bucket.window, left, end)
            }
        }
    }

    private static func observe(
        key: String, at: Date, start: Date?, end: Date, remaining: Decimal,
        kind: QuotaTimeEvent.Kind, exhaustionWindow: ExhaustionWindow?, into markers: inout [String: String]
    ) -> Bool {
        let observationKey = "quota-window-v1|" + key
        let old = previous(key, in: markers)
        if let old, at <= old.at { return false }

        let boundaryTolerance: TimeInterval = 60
        let same = old.map { previous in
            guard abs(end.timeIntervalSince(previous.end)) <= boundaryTolerance else { return false }
            guard case .reportedStart? = exhaustionWindow else { return true }
            guard let start, let priorStart = previous.start else { return false }
            return abs(start.timeIntervalSince(priorStart)) <= boundaryTolerance
        } ?? false

        var resetDue = false
        if let exhaustionWindow, let old {
            if same {
                resetDue = old.resetPending == true
            } else if old.reachedLimit && old.at < old.end && at >= old.end {
                resetDue = exhaustionWindow.isSuccessor(start: start, end: end, of: old, tolerance: boundaryTolerance)
            }
        }
        let current = Sample(at: at, start: start, end: same ? (old?.end ?? end) : end,
                             remaining: remaining, stableSince: same ? (old?.stableSince ?? at) : at,
                             reachedLimitInWindow: exhaustionWindow == nil ? nil : (remaining == 0 || (same && old?.reachedLimit == true)),
                             resetPending: resetDue && remaining == 0 ? true : nil)
        if let encoded = try? JSONEncoder().encode(current) {
            markers[observationKey] = String(decoding: encoded, as: UTF8.self)
        }
        if exhaustionWindow != nil { return resetDue && remaining > 0 }

        guard let old, !same, remaining > 0, old.at < old.end, at >= old.end,
              end.timeIntervalSince(old.end) > QuotaExhaustionTracker.resetCycleToleranceSeconds else { return false }
        if kind == .refresh && remaining <= old.remaining { return false }
        if let start, let previous = old.start {
            return start > previous && start > old.at && start >= old.end.addingTimeInterval(-60)
        }
        // Refresh-only sources need actual replenishment. A previously full,
        // moving expiry needs a stable old boundary as corroboration.
        return kind == .refresh || old.remaining < 100 || old.at.timeIntervalSince(old.stableSince) >= 120
    }

    // A zero clears the visible row. Keep only a source-bound recovery edge,
    // separate from exhaustion notifications and never derived from omission.
    private static let creditKey = QuotaExhaustionEvaluator.stableMetricKey(for: .init(
        providerID: .openAI, sourceProductID: "account", sourceBucketID: "rateLimitResetCredits",
        sourceMetricID: "availableCount"), prefix: "entitlement")

    static func observeResetCredits(_ data: ProviderQuotaData, account: String?, into markers: inout [String: String]) {
        guard data.providerID == .openAI else { return }
        let source = data.source
        var parts = [source.adapterID, source.executableIdentity, source.cliVersion, source.schemaVersion,
                     source.contractVersion, String(describing: source.transport), source.sessionScope ?? ""]
        // Use the account generation at submission, never at deferred save.
        // The original digest remains comparable until the first known break.
        if let account, !account.isEmpty { parts.append(account) }
        let key = "zero:" + Data(SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))).base64EncodedString()
        if data.observedZeroResetCredits {
            markers[creditKey] = key
        } else if markers[creditKey] != key {
            markers[creditKey] = nil
        }
    }

    static func bindScope(_ data: ProviderQuotaData, into markers: inout [String: String]) {
        if data.providerID == .openAI || data.providerID == .miniMax {
            let key = "quota-active-scope|" + data.providerID.rawValue
            let scope = WakeupReading(data, for: data.providerID == .openAI ? .openAICodex : .miniMaxGeneral).scope
            guard (markers[key] ?? "") != scope else { return }
            clear(data.providerID, in: &markers)
            markers[key] = scope
            return
        }
        guard data.providerID == .grokBot, let scope = data.source.sessionScope else { return }
        let scopeKey = "quota-active-scope|grok"
        guard markers[scopeKey] != scope else { return }
        clear(.grokBot, in: &markers)
        markers[scopeKey] = scope
    }

    static func clear(_ provider: ProviderID, in markers: inout [String: String]) {
        clear(sourceID: provider.rawValue, in: &markers)
        if provider == .grokBot { markers["quota-active-scope|grok"] = nil }
    }

    static func clear(sourceID id: String, in markers: inout [String: String]) {
        let part = "\(id.utf8.count):\(id)|"
        let prefixes = ["metric|", "balance|", "entitlement|", "quota-window-v1|metric|", "openai-weekly-reset-observation|metric|"]
        for key in Array(markers.keys) where prefixes.contains(where: { key.hasPrefix($0 + part) }) {
            markers.removeValue(forKey: key)
        }
        markers["quota-last-read|" + id] = nil
    }
}
