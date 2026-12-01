import SwiftUI
import UsageButlerCore

struct AntigravityQuotaCard: View {
    let displayMode: QuotaDisplayMode
    @ObservedObject var source: AntigravityQuotaRefresh

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Divider().padding(.horizontal, 14)

            if let snapshot = source.snapshot {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    quotaGroups(snapshot, now: context.date)
                }
            } else if !source.isRefreshing && source.feedback == nil {
                Text("暂无额度读数")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }

            if let feedback = source.feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("antigravity.feedback")
            }
        }
        .frame(maxWidth: .infinity)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(.separator.opacity(0.55), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("antigravity.quotaCard")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image("ProviderAntigravityLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            Text("Antigravity").font(.headline)
            if let snapshot = source.snapshot,
               let updateLabel = QuotaUpdatePresentation.headerLabel(
                   dataState: source.feedback == nil
                       ? .fresh(asOf: snapshot.importedAt)
                       : .stale(asOf: snapshot.importedAt)
               ) {
                Text(updateLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help(snapshot.importedAt.formatted(date: .abbreviated, time: .shortened))
            }

            if source.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 14, height: 14)
                    .accessibilityLabel("正在读取 Antigravity 额度")
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func quotaGroups(_ snapshot: AntigravityQuotaSnapshot, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(snapshot.groups) { group in
                VStack(alignment: .leading, spacing: 7) {
                    Text(groupTitle(group.name))
                        .font(.subheadline.weight(.medium))
                    ForEach(group.buckets) { bucket in
                        quotaRow(bucket, importedAt: snapshot.importedAt, now: now)
                    }
                }
            }
        }
        .padding(.horizontal, QuotaMetricLayout.horizontalPadding)
        .padding(.vertical, 10)
    }

    private func quotaRow(
        _ bucket: AntigravityQuotaSnapshot.Bucket,
        importedAt: Date,
        now: Date
    ) -> some View {
        let title = bucket.window == .fiveHour ? String(localized: "五小时") : String(localized: "每周")
        let value: Stage3QuotaValue = bucket.remainingFraction.map {
            .percent(value: $0 * 100, direction: .remaining)
        } ?? .unavailable
        let presentation = QuotaMetricPresentation(
            metric: .init(id: bucket.id, title: title, value: value),
            mode: displayMode
        )
        // A saved reading can outlive an entire window even if the source
        // omitted the exact reset time. Its import date is never a reset date.
        let maxAge: TimeInterval = bucket.window == .fiveHour ? 5 * 3600 : 7 * 24 * 3600
        let expired = bucket.resetAt.map { $0 <= now } == true || now.timeIntervalSince(importedAt) >= maxAge
        let valueText = bucket.remainingFraction == nil ? String(localized: "暂无读数") : presentation.valueText

        return HStack(spacing: QuotaMetricLayout.columnSpacing) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .frame(width: QuotaMetricLayout.titleWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(valueText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(expired ? .secondary : .primary)
                if let progress = presentation.progressFraction {
                    ProgressView(value: progress)
                        .progressViewStyle(QuotaProgressStyle(color: barColor(for: value, expired: expired)))
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            QuotaEventLabel(text: eventText(resetAt: bucket.resetAt, expired: expired))
        }
        .accessibilityElement(children: .combine)
    }

    private func groupTitle(_ name: String) -> String {
        switch name {
        case "Gemini Models": String(localized: "Gemini 模型")
        case "Claude and GPT models": String(localized: "Claude 和 GPT 模型")
        default: name
        }
    }

    private func eventText(resetAt: Date?, expired: Bool) -> String {
        if expired { return String(localized: "数据已过期") }
        guard let resetAt else { return String(localized: "重置时间未知") }
        return QuotaEventLabel.text(for: .init(kind: .reset, occursAt: resetAt, style: .absoluteDateTime))
    }

    private func barColor(for value: Stage3QuotaValue, expired: Bool) -> Color {
        guard !expired else { return .secondary }
        return switch QuotaAvailabilityBand.band(value: value, asOf: nil, now: .now, refreshIntervalSeconds: 0) {
        case .low: .red
        case .medium: .yellow
        case .high: .green
        case .lost, .none: .secondary
        }
    }
}
