import Foundation
import UsageButlerDomain

enum QuotaAlertKind: String {
    case exhausted = "已用完", reset = "已重置", recovered = "已恢复"
}

enum QuotaAlertMessage {
    struct Row {
        let name: String
        let detail: String
        let event: QuotaAlertReceipt.Event?
    }

    static func make(_ kind: QuotaAlertKind, _ statuses: [QuotaMetricStatus],
                     data: ProviderQuotaData) -> QuotaAlertPayload {
        let metrics = Dictionary(data.products.flatMap(\.metrics).map {
            (QuotaExhaustionEvaluator.stableMetricKey(for: $0.id.sourceIdentity), $0)
        }, uniquingKeysWith: { a, _ in a })
        let provider = switch data.providerID {
        case .grokBot: "Grok"; case .openAI: "OpenAI"; case .miniMax: "MiniMax"; case .ark: "火山方舟"
        }
        let rows = statuses.map { s -> Row in
            let m = metrics[s.metricKey]
            let name = title(s, metric: m)
            var facts: [String] = []
            if kind != .exhausted || s.resetAt == nil {
                if let m, case let .count(count) = m.value, let total = count.total,
                   count.sourceDirection != .neutral, total > 0, (0...total).contains(count.sourceValue) {
                    let left = count.sourceDirection == .used ? total - count.sourceValue : count.sourceValue
                    facts.append("剩余 \(left) 次")
                } else if let m, let left = QuotaWindowObservation.remaining(m.value) {
                    facts.append(remainingText(left))
                } else { facts.append(s.usageSummary) }
            }
            var event: QuotaAlertReceipt.Event?
            if let date = m?.window?.endsAt ?? s.resetAt {
                let action: QuotaAlertReceipt.Event.Action =
                    m?.window?.timeEvent?.kind == .refresh ? .refresh : m == nil ? .expiry : .reset
                // Only attach a local, recognized product/window label for combined alerts.
                let known = ["codex", "codex-bengalfox", "codex-spark", "general", "video", "agent-plan",
                             "coding-plan", "agentplan", "codingplan", "grok"]
                let product = m?.id.sourceIdentity.sourceProductID.lowercased().replacingOccurrences(of: "_", with: "-")
                let identified = product.map { known.contains($0) } == true || s.providerID == .miniMax || s.providerID == .grokBot
                let credit = s.providerID == .openAI && m == nil && s.productLabel == "OpenAI 重置权益"
                event = .init(action: action, at: date, metric: statuses.count > 1 && ((identified && m != nil) || credit) ? name : nil)
                facts.append(eventText(action.rawValue, at: date))
            }
            return Row(name: name, detail: facts.joined(separator: " · "), event: event)
        }
        return make(kind, rows: rows, provider: provider)
    }

    static func make(_ kind: QuotaAlertKind, rows: [Row], provider: String) -> QuotaAlertPayload {
        let events = rows.enumerated().compactMap { index, row -> QuotaAlertReceipt.Event? in
            guard var event = row.event else { return nil }
            if rows.count > 1, event.metric == nil { event.metric = "第 \(index + 1) 项" }
            return event
        }
        if let row = rows.first, rows.count == 1 {
            return .init(title: row.name + kind.rawValue, bodyLines: row.detail.isEmpty ? [] : [row.detail], events: events)
        }
        return .init(title: "\(provider) \(rows.count) 项额度\(kind.rawValue)",
                     bodyLines: rows.map { "\($0.name) · \($0.detail)" }, events: events)
    }

    static func antigravityRow(
        group: String, window: AntigravityQuotaSnapshot.Window, remaining: Decimal, nextReset: Date
    ) -> Row {
        let model = switch group {
        case "Gemini Models": "Gemini"
        case "Claude and GPT models": "Claude 和 GPT"
        default: group
        }
        let period = window == .weekly ? "周额度" : "5 小时额度"
        return Row(name: "Antigravity \(model) \(period)",
                   detail: remainingText(remaining) + " · " + eventText("下次重置", at: nextReset),
                   event: .init(action: .reset, at: nextReset,
                                metric: ["Gemini Models", "Claude and GPT models"].contains(group) ? "\(model) \(period)" : nil))
    }

    private static func remainingText(_ left: Decimal) -> String {
        "剩余 \(left.formatted(.number.precision(.fractionLength(0...1))))%"
    }

    private static func eventText(_ action: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日 HH:mm"
        return "\(action) \(formatter.string(from: date))"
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
