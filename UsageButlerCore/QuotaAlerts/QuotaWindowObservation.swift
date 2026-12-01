import Foundation
import UsageButlerDomain

/// A real window transition needs two comparable fresh reads. A timer, first
/// read, moved future target, account switch or stale row cannot open a window.
enum QuotaWindowObservation {
    struct Sample: Codable {
        let at: Date
        let start: Date?
        let end: Date
        let remaining: Decimal
        let stableSince: Date
        // Optional for observations saved before 0.6.8. A stored zero is
        // sufficient evidence when upgrading from the previous format.
        let miniMaxReachedLimit: Bool?
        let miniMaxResetPending: Bool?
        var reachedLimit: Bool { miniMaxReachedLimit == true || remaining == 0 }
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
                let end = w.endsAt ?? event.occursAt
                let observationKey = "quota-window-v1|" + key
                let old = markers[observationKey].flatMap { try? JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }
                if let old, at <= old.at { continue }
                let same = old.map { previous in
                    guard abs(end.timeIntervalSince(previous.end)) <= 60 else { return false }
                    guard miniMax else { return true }
                    guard let start = w.startsAt, let priorStart = previous.start else { return false }
                    return abs(start.timeIntervalSince(priorStart)) <= 60
                } ?? false
                let miniMaxResetDue: Bool
                if miniMax, let old, let start = w.startsAt, let priorStart = old.start {
                    // Only the immediate successor of an exhausted general window
                    // qualifies. Never replay a reset after sleeping through it.
                    miniMaxResetDue = same ? old.miniMaxResetPending == true :
                        old.reachedLimit && old.at < old.end && at >= old.end &&
                        start > priorStart && start > old.at && abs(start.timeIntervalSince(old.end)) <= 60
                } else { miniMaxResetDue = false }
                let current = Sample(at: at, start: w.startsAt, end: same ? (old?.end ?? end) : end,
                                     remaining: left, stableSince: same ? (old?.stableSince ?? at) : at,
                                     miniMaxReachedLimit: miniMax ? (left == 0 || (same && old?.reachedLimit == true)) : nil,
                                     miniMaxResetPending: miniMaxResetDue && left == 0 ? true : nil)
                if let encoded = try? JSONEncoder().encode(current) { markers[observationKey] = String(decoding: encoded, as: UTF8.self) }
                if miniMax {
                    if miniMaxResetDue && left > 0 { result.append(status) }
                    continue
                }
                guard let old, !same, left > 0, old.at < old.end, at >= old.end,
                      end.timeIntervalSince(old.end) > QuotaExhaustionTracker.resetCycleToleranceSeconds else { continue }
                if let start = current.start, let previous = old.start {
                    guard start > previous, start > old.at, start >= old.end.addingTimeInterval(-60) else { continue }
                } else {
                    // Refresh-only sources need actual replenishment. A previously full,
                    // moving expiry needs a stable old boundary as corroboration.
                    guard event.kind == .refresh ? left > old.remaining :
                        (old.remaining < 100 || old.at.timeIntervalSince(old.stableSince) >= 120) else { continue }
                }
                result.append(status)
            }
        }
        return result
    }

    static func bindScope(_ data: ProviderQuotaData, into markers: inout [String: String]) {
        guard data.providerID == .grokBot, let scope = data.source.sessionScope else { return }
        let scopeKey = "quota-active-scope|grok"
        guard markers[scopeKey] != scope else { return }
        clear(.grokBot, in: &markers)
        markers[scopeKey] = scope
    }

    static func clear(_ provider: ProviderID, in markers: inout [String: String]) {
        let id = provider.rawValue
        let part = "\(id.utf8.count):\(id)|"
        let prefixes = ["metric|", "balance|", "entitlement|", "quota-window-v1|metric|", "openai-weekly-reset-observation|metric|"]
        for key in Array(markers.keys) where prefixes.contains(where: { key.hasPrefix($0 + part) }) {
            markers.removeValue(forKey: key)
        }
        markers["quota-last-read|" + id] = nil
        if provider == .grokBot { markers["quota-active-scope|grok"] = nil }
    }
}
