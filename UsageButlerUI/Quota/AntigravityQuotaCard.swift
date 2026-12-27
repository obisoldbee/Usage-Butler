import SwiftUI
import UsageButlerCore

struct AntigravityQuotaCard: View {
    let displayMode: QuotaDisplayMode
    var resetTimeDisplayMode: ResetTimeDisplayMode = .officialDefault
    var remainingTimeUnitStyle: RemainingTimeUnitStyle = .chinese
    var isPanelVisible: Bool = true
    var referenceNow: Date? = nil
    var timeZone: TimeZone = .current
    @ObservedObject var source: AntigravityQuotaRefresh

    var body: some View {
        if let referenceNow {
            card(at: referenceNow)
        } else if isPanelVisible {
            TimelineView(.periodic(from: .now, by: ProviderFreshnessSLA.tickInterval)) { context in
                card(at: context.date)
            }
        } else {
            card(at: .now)
        }
    }

    private func card(at now: Date) -> some View {
        let state = source.dataState(at: now)
        return VStack(alignment: .leading, spacing: 0) {
            header(state: state)

            Divider().padding(.horizontal, 14)

            if let snapshot = source.snapshot {
                quotaGroups(snapshot, state: state, now: now)
            } else if !source.isRefreshing && source.feedback == nil {
                Text("暂无额度读数")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }

            if !source.isRefreshing, let feedback = source.feedback {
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

    private func header(state: Stage3ProviderDataState) -> some View {
        HStack(spacing: 10) {
            Image("ProviderAntigravityLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            Text("Antigravity").font(.headline)
            if let snapshot = source.snapshot,
               let updateLabel = QuotaUpdatePresentation.headerLabel(dataState: state) {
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

    private func quotaGroups(
        _ snapshot: AntigravityQuotaSnapshot, state: Stage3ProviderDataState, now: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(snapshot.groups) { group in
                VStack(alignment: .leading, spacing: 7) {
                    Text(groupTitle(group.name))
                        .font(.subheadline.weight(.medium))
                    ForEach(group.buckets) { bucket in
                        quotaRow(bucket, importedAt: snapshot.importedAt, state: state, now: now)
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
        state: Stage3ProviderDataState,
        now: Date
    ) -> some View {
        let title = bucket.window == .fiveHour ? String(localized: "五小时") : String(localized: "每周")
        let value: Stage3QuotaValue = bucket.remainingFraction.map {
            .percent(value: $0 * 100, direction: .remaining)
        } ?? .unavailable
        // A saved reading can outlive an entire window even if the source
        // omitted the exact reset time. Its import date is never a reset date.
        let maxAge: TimeInterval = bucket.window == .fiveHour ? 5 * 3600 : 7 * 24 * 3600
        let expired = bucket.resetAt.map { $0 <= now } == true || now.timeIntervalSince(importedAt) >= maxAge
        let fresh = state == .fresh(asOf: importedAt) && !expired
        return QuotaMetricRow(
            metric: .init(
                id: bucket.id, title: title, value: value,
                event: bucket.resetAt.map { .init(kind: .reset, occursAt: $0, style: .absoluteDateTime) },
                dataState: fresh ? .fresh(asOf: importedAt) : .stale(asOf: importedAt),
                displayValueText: bucket.remainingFraction == nil ? String(localized: "暂无读数") : nil
            ),
            displayMode: displayMode,
            resetTimeDisplayMode: resetTimeDisplayMode,
            remainingTimeUnitStyle: remainingTimeUnitStyle,
            now: now,
            timeZone: timeZone,
            commonStaleTime: importedAt,
            refreshIntervalSeconds: source.frequency.rawValue,
            layout: .groupedWindow(expired: expired)
        )
    }

    private func groupTitle(_ name: String) -> String {
        switch name {
        case "Gemini Models": String(localized: "Gemini 模型")
        case "Claude and GPT models": String(localized: "Claude 和 GPT 模型")
        default: name
        }
    }
}
