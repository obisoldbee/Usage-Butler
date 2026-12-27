import SwiftUI
import UsageButlerDomain

struct BackgroundHistorySettingsView: View {
    @ObservedObject var model: BackgroundNetworkViewModel
    @State private var ruleFields = HistoryUploadRuleFields(.init())
    @State private var ruleMessage: String?
    @State private var savingRule = false
    var body: some View {
        SettingsSection(title: "后台采集与历史记录") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("主程序退出后继续记录应用流量", isOn: Binding(
                    get: { model.desired }, set: { model.setEnabled($0) }))
                    .disabled(model.changing || model.onEnabled == nil || (!model.collectionEnabled && !model.desired))
                    .accessibilityIdentifier("settings.history.enabled")
                Text(model.serviceTitle).font(.callout).accessibilityIdentifier("settings.history.status")
                Text("历史持续保留，不按天数自动删除。停止后台会保留已有记录。")
                    .font(.caption).foregroundStyle(.secondary)
                if let committed = model.status?.coverage.lastCommittedAt {
                    Text("最近保存  \(committed.formatted(date: .abbreviated, time: .standard))").font(.caption)
                }
                HStack {
                    Button("查看历史") { model.onOpenHistory?() }.accessibilityIdentifier("settings.history.open")
                    if model.registration == "requiresApproval" {
                        Button("打开系统后台项目设置") { model.onOpenApproval?() }
                            .accessibilityIdentifier("settings.history.approval")
                    } else {
                        Button(model.desired && model.collectionEnabled && model.registration != "enabled" ? "手动启用后台" : "刷新后台状态") { model.refreshService() }.disabled(model.changing)
                    }
                }
                Divider()
                Text("上传活动筛选").font(.subheadline.weight(.semibold))
                HStack {
                    Text("连续上传量 ≥")
                    TextField("MiB", text: $ruleFields.largeMiB).frame(width: 260)
                        .accessibilityIdentifier("settings.history.largeMiB")
                    Text("MiB")
                }
                HStack {
                    Text("持续 ≥"); TextField("秒", text: $ruleFields.sustainedSeconds).frame(width: 70); Text("秒，每次读数 ≥")
                    TextField("KiB/s", text: $ruleFields.sustainedKiB).frame(width: 80); Text("KiB/s")
                }
                Text("新阈值用于之后的记录，旧活动保留当时规则。")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("记录如何分段") {
                    VStack(alignment: .leading, spacing: 6) {
                if let bytes = ruleFields.parsedLargeBytes {
                    Text("精确阈值：\(String(bytes)) 字节").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.history.largeBytes")
                } else {
                    Text("请输入 1–1,073,741,824 MiB，换算后须为整数个字节。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                        Text("零流量或没有可用读数会结束连续段；持续上传还会在读数低于速率阈值时结束。")
                        Text("后台重启、系统时间校准及 UTC 跨日时会自动分段。")
                        Text("筛选只影响本地记录，不发送提醒或阻断连接。")
                    }.font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("保存筛选阈值") { saveRule() }.disabled(savingRule || model.onRule == nil)
                        .accessibilityIdentifier("settings.history.saveRule")
                    if let ruleMessage { Text(ruleMessage).font(.caption).foregroundStyle(.secondary) }
                }
                DisclosureGroup("后台与存储诊断") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统注册：\(model.registration)")
                        if let status = model.status {
                            Text("helper \(status.version) · PID \(status.pid) · 来源 \(status.sourceState.rawValue)")
                            Text("数据库 \(status.coverage.databaseBytes / 1_048_576) MiB · WAL \(status.coverage.walBytes / 1_048_576) MiB")
                            Text("SQLite \(status.sqliteVersion)")
                            if let issue = status.coverage.issue ?? status.sourceIssue { Text(issue) }
                        }
                        if let issue = model.serviceIssue { Text(issue) }
                        Text("本地代码签名与当前用户边界；同用户可修改本地文件，不是防篡改审计记录。")
                        Text("数据源为系统 nettop，可能包含本机回环与代理转发流量；未采集访问目标、数据内容或前台状态。")
                    }.font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.padding(12)
        }.onAppear { loadRule() }
            .onChange(of: model.configuredRule) { _ in loadRule() }
    }
    private func loadRule() {
        ruleFields = HistoryUploadRuleFields(model.configuredRule)
    }
    private func saveRule() {
        guard let rule = ruleFields.parsedRule else {
            ruleMessage = "请输入范围内的数字；MiB 必须对应完整字节。"; return
        }
        guard rule.isValid, let onRule = model.onRule else { ruleMessage = "持续时间需5–86400秒，速率至少1 KiB/s。"; return }
        savingRule = true; ruleMessage = nil
        Task {
            do { try await onRule(rule); ruleMessage = model.desired ? "已保存，后续采样生效。" : "已保存，下次开启后台生效。" }
            catch { ruleMessage = "已保留设置，但后台确认失败，请刷新状态后重试。" }
            savingRule = false
        }
    }
}

/// Editable rule values need a round-trippable representation, unlike the
/// rounded rates used for live traffic. MiB uses exact decimal arithmetic to
/// reject fractional bytes even when a Double would round them to an integer.
struct HistoryUploadRuleFields {
    var largeMiB: String
    var sustainedSeconds: String
    var sustainedKiB: String

    init(_ rule: HistoryUploadRule) {
        largeMiB = Self.exactMiB(rule.largeBytes)
        sustainedSeconds = Self.number(rule.sustainedSeconds)
        sustainedKiB = Self.number(rule.sustainedBytesPerSecond / 1_024)
    }

    var parsedRule: HistoryUploadRule? {
        guard let bytes = parsedLargeBytes,
              let seconds = Double(sustainedSeconds), let kib = Double(sustainedKiB) else { return nil }
        let rule = HistoryUploadRule(largeBytes: bytes, sustainedSeconds: seconds, sustainedBytesPerSecond: kib * 1_024)
        return rule.isValid ? rule : nil
    }

    var parsedLargeBytes: UInt64? {
        let text = largeMiB.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 128 else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let whole = String(parts[0].drop(while: { $0 == "0" }))
        var fraction = parts.count == 2 ? String(parts[1]) : ""
        while fraction.last == "0" { fraction.removeLast() }
        // A whole byte divided by 2^20 has at most 20 decimal places.
        // These bounds also keep multiplication within Decimal's exact precision.
        guard whole.count <= 10, fraction.count <= 20,
              var mib = Decimal(string: (whole.isEmpty ? "0" : whole) + (fraction.isEmpty ? "" : "." + fraction),
                                locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var scale = Decimal(1_048_576), bytes = Decimal(), integral = Decimal()
        guard NSDecimalMultiply(&bytes, &mib, &scale, .plain) == .noError else { return nil }
        NSDecimalRound(&integral, &bytes, 0, .down)
        guard bytes == integral, bytes >= Decimal(1_048_576), bytes <= Decimal(1_125_899_906_842_624 as UInt64) else { return nil }
        return NSDecimalNumber(decimal: bytes).uint64Value
    }

    private static func exactMiB(_ bytes: UInt64) -> String {
        let scale: UInt64 = 1_048_576
        var text = String(bytes / scale), remainder = bytes % scale
        guard remainder != 0 else { return text }
        text += "."
        while remainder != 0 {
            remainder *= 10
            text += String(remainder / scale)
            remainder %= scale
        }
        return text
    }

    static func sustainedThreshold(_ rule: HistoryUploadRule) -> String {
        "当时阈值：连续 ≥ \(number(rule.sustainedSeconds)) 秒，每次读数 ≥ \(number(rule.sustainedBytesPerSecond / 1_024)) KiB/s"
    }

    private static func number(_ value: Double) -> String {
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}
