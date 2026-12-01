import Foundation
import UsageButlerDomain

enum QuotaAlertKind: String {
    case exhausted = "已用完", reset = "已重置", recovered = "已恢复"
}

enum QuotaAlertMessage {
    static func make(_ kind: QuotaAlertKind, _ statuses: [QuotaMetricStatus],
                     data: ProviderQuotaData) -> QuotaAlertPayload {
        let metrics = Dictionary(data.products.flatMap(\.metrics).map {
            (QuotaExhaustionEvaluator.stableMetricKey(for: $0.id.sourceIdentity), $0)
        }, uniquingKeysWith: { a, _ in a })
        let provider = switch data.providerID {
        case .grokBot: "Grok"; case .openAI: "OpenAI"; case .miniMax: "MiniMax"; case .ark: "火山方舟"
        }
        let rows = statuses.map { s -> (String, String) in
            let m = metrics[s.metricKey]
            let name = title(s, metric: m)
            var facts: [String] = []
            if kind != .exhausted || s.resetAt == nil {
                if let m, case let .count(count) = m.value, let total = count.total,
                   count.sourceDirection != .neutral, total > 0, (0...total).contains(count.sourceValue) {
                    let left = count.sourceDirection == .used ? total - count.sourceValue : count.sourceValue
                    facts.append("剩余 \(left) 次")
                } else if let m, let left = QuotaWindowObservation.remaining(m.value) {
                    facts.append("剩余 \(left.formatted(.number.precision(.fractionLength(0...1))))%")
                } else { facts.append(s.usageSummary) }
            }
            if let date = m?.window?.endsAt ?? s.resetAt {
                let action = m?.window?.timeEvent?.kind == .refresh ? "下次刷新" : m == nil ? "到期" : "下次重置"
                let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M 月 d 日 HH:mm"
                facts.append("\(action) \(f.string(from: date))")
            }
            return (name, facts.joined(separator: " · "))
        }
        if let row = rows.first, rows.count == 1 {
            return .init(title: row.0 + kind.rawValue, bodyLines: row.1.isEmpty ? [] : [row.1])
        }
        return .init(title: "\(provider) \(rows.count) 项额度\(kind.rawValue)",
                     bodyLines: rows.map { "\($0.0) · \($0.1)" })
    }

    private static func title(_ s: QuotaMetricStatus, metric m: QuotaMetric?) -> String {
        guard let m else {
            if s.productLabel == "余额" { return (s.providerID == .openAI ? "OpenAI " : "") + "余额" }
            return s.productLabel
        }
        let product = m.id.sourceIdentity.sourceProductID
        let name: String
        switch s.providerID {
        case .openAI:
            name = product == "codex" ? "Codex" : product.localizedCaseInsensitiveContains("spark") ? "Spark" : product
        case .grokBot: name = "Grok"
        case .miniMax: name = m.sourceLabel == "video" ? "MiniMax 赠送视频" : "MiniMax"
        case .ark:
            switch product.lowercased().replacingOccurrences(of: "_", with: "-") {
            case "agent-plan", "agentplan": name = "方舟 Agent Plan"
            case "coding-plan", "codingplan": name = "方舟 Coding Plan"
            default: name = product
            }
        }
        let window: String
        switch m.window?.kind {
        case .weekly: window = "周额度"
        case .monthly: window = "月额度"
        case .session: window = "会话额度"
        case .shortCycle: window = m.window?.duration == 18_000 ? "5 小时额度" : "短周期额度"
        case .providerDefined("current_interval"): window = m.sourceLabel == "video" ? "当日额度" : "当前周期额度"
        default: window = "额度"
        }
        return "\(name) \(window)"
    }
}
