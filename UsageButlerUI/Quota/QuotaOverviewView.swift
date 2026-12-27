import SwiftUI
import UsageButlerCore
import UsageButlerDomain

public struct QuotaOverviewView: View {
    let providers: [Stage3ProviderProjection]
    @AppStorage(QuotaDisplayMode.preferenceKey)
    private var storedDisplayMode = QuotaDisplayMode.source.rawValue
    @AppStorage(ResetTimeDisplayMode.preferenceKey)
    private var storedResetTimeDisplayMode = ResetTimeDisplayMode.officialDefault.rawValue
    @AppStorage(RemainingTimeUnitStyle.preferenceKey)
    private var storedRemainingTimeUnitStyle = RemainingTimeUnitStyle.chinese.rawValue
    @AppStorage(AntigravityQuotaRefresh.enabledKey) private var antigravityEnabled = false
    private let antigravityRefresh: AntigravityQuotaRefresh?
    private let isPanelVisible: Bool
    private let referenceNow: Date?
    private let timeZone: TimeZone
    private let expandedMetricIDs: Set<String>
    let onLoginProvider: (
        ProviderID,
        ProviderLoginRequest
    ) async -> ProviderLoginFeedback

    public init(
        providers: [Stage3ProviderProjection],
        antigravityRefresh: AntigravityQuotaRefresh? = nil,
        isPanelVisible: Bool = true,
        referenceNow: Date? = nil,
        timeZone: TimeZone = .current,
        expandedMetricIDs: Set<String> = [],
        onLoginProvider: @escaping (
            ProviderID,
            ProviderLoginRequest
        ) async -> ProviderLoginFeedback
    ) {
        self.providers = providers
        self.antigravityRefresh = antigravityRefresh
        self.isPanelVisible = isPanelVisible
        self.referenceNow = referenceNow
        self.timeZone = timeZone
        self.expandedMetricIDs = expandedMetricIDs
        self.onLoginProvider = onLoginProvider
    }

    private var resetTimeDisplayMode: ResetTimeDisplayMode {
        .validated(storedValue: storedResetTimeDisplayMode)
    }

    private var remainingTimeUnitStyle: RemainingTimeUnitStyle {
        .validated(storedValue: storedRemainingTimeUnitStyle)
    }

    private var shouldTickProviderCountdowns: Bool {
        guard referenceNow == nil, isPanelVisible else { return false }
        return QuotaResetTimeFormatter.usesLiveCountdown(
            providers: providers,
            displayMode: resetTimeDisplayMode
        )
    }

    public var body: some View {
        let displayMode = QuotaDisplayMode.validated(storedValue: storedDisplayMode)
        let resetMode = resetTimeDisplayMode
        let unitStyle = remainingTimeUnitStyle
        LazyVStack(spacing: 12) {
            if providers.isEmpty && (!antigravityEnabled || antigravityRefresh == nil) {
                VStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.0percent")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("未启用任何额度来源")
                        .font(.headline)
                    Text("可前往设置开启需要监控的 AI 服务")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else {
                if !providers.isEmpty {
                    providersSection(
                        displayMode: displayMode,
                        resetMode: resetMode,
                        unitStyle: unitStyle
                    )
                }
                if antigravityEnabled, let antigravityRefresh {
                    AntigravityQuotaCard(
                        displayMode: displayMode,
                        resetTimeDisplayMode: resetMode,
                        remainingTimeUnitStyle: unitStyle,
                        isPanelVisible: isPanelVisible,
                        referenceNow: referenceNow,
                        timeZone: timeZone,
                        source: antigravityRefresh
                    )
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func providersSection(
        displayMode: QuotaDisplayMode,
        resetMode: ResetTimeDisplayMode,
        unitStyle: RemainingTimeUnitStyle
    ) -> some View {
        // Keep the same subtree when switching between a clock and a static date.
        TimelineView(.animation(minimumInterval: QuotaResetTimeFormatter.countdownTickInterval,
                                paused: !shouldTickProviderCountdowns)) { context in
            providerCards(
                now: referenceNow ?? context.date,
                displayMode: displayMode,
                resetMode: resetMode,
                unitStyle: unitStyle
            )
        }
    }

    private func providerCards(
        now: Date,
        displayMode: QuotaDisplayMode,
        resetMode: ResetTimeDisplayMode,
        unitStyle: RemainingTimeUnitStyle
    ) -> some View {
        VStack(spacing: 12) {
            ForEach(providers) { provider in
                ProviderQuotaCard(
                    provider: provider,
                    displayMode: displayMode,
                    resetTimeDisplayMode: resetMode,
                    remainingTimeUnitStyle: unitStyle,
                    now: now,
                    timeZone: timeZone,
                    expandedMetricIDs: expandedMetricIDs,
                    onLogin: { request in
                        await onLoginProvider(provider.id, request)
                    }
                )
            }
        }
    }
}

private struct ProviderQuotaCard: View {
    let provider: Stage3ProviderProjection
    let displayMode: QuotaDisplayMode
    let resetTimeDisplayMode: ResetTimeDisplayMode
    let remainingTimeUnitStyle: RemainingTimeUnitStyle
    let now: Date
    let timeZone: TimeZone
    let expandedMetricIDs: Set<String>
    let onLogin: (ProviderLoginRequest) async -> ProviderLoginFeedback

    @State private var isLoginInFlight = false
    @State private var isLoginCancellationInFlight = false
    @State private var loginNotice: ProviderQuotaLoginNotice?
    @AppStorage(ProviderPreferenceKey.globalRefreshSeconds)
    private var globalRefreshSeconds = 300
    @AppStorage private var refreshOverrideSeconds: Int

    init(
        provider: Stage3ProviderProjection,
        displayMode: QuotaDisplayMode,
        resetTimeDisplayMode: ResetTimeDisplayMode,
        remainingTimeUnitStyle: RemainingTimeUnitStyle,
        now: Date,
        timeZone: TimeZone = .current,
        expandedMetricIDs: Set<String> = [],
        onLogin: @escaping (ProviderLoginRequest) async -> ProviderLoginFeedback
    ) {
        self.provider = provider
        self.displayMode = displayMode
        self.resetTimeDisplayMode = resetTimeDisplayMode
        self.remainingTimeUnitStyle = remainingTimeUnitStyle
        self.now = now
        self.timeZone = timeZone
        self.expandedMetricIDs = expandedMetricIDs
        self.onLogin = onLogin
        self._refreshOverrideSeconds = AppStorage(
            wrappedValue: -1,
            ProviderPreferenceKey.refreshOverrideSecondsKey(for: provider.id)
        )
    }

    private var effectiveRefreshIntervalSeconds: Int {
        ProviderRefreshOverride
            .validated(storedSeconds: refreshOverrideSeconds)
            .resolving(
                globalFrequency: .validated(storedSeconds: globalRefreshSeconds)
            )
            .rawValue
    }

    private var accent: Color {
        ProviderPresentation.accentColor(for: provider.id)
    }

    @ViewBuilder
    private var providerIcon: some View {
        if let assetName = ProviderPresentation.imageAssetName(for: provider.id) {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .accessibilityLabel(ProviderPresentation.displayName(for: provider.id))
        } else {
            Image(systemName: ProviderPresentation.symbolName(for: provider.id))
                .font(.title2)
                .foregroundStyle(accent)
                .accessibilityLabel(ProviderPresentation.displayName(for: provider.id))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let recovery = headerRecovery {
                HStack(spacing: 10) {
                    providerIcon
                        .frame(width: 28, height: 28)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(ProviderPresentation.displayName(for: provider.id))
                                .font(.headline)

                            if let planLevel = provider.planLevel {
                                PlanBadge(badge: planLevel)
                            }
                        }

                        ProviderQuotaHeaderRecoveryView(recovery: recovery)
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 4)

                    if let actionTitle = recovery.actionTitle {
                        loginButton(title: actionTitle)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 10) {
                    providerIcon
                        .frame(width: 28, height: 28)

                    Text(ProviderPresentation.displayName(for: provider.id))
                        .font(.headline)

                    if let planLevel = provider.planLevel {
                        PlanBadge(badge: planLevel)
                    }

                    if let warningTitle = provider.rowState.authenticationWarningTitle {
                        if provider.loginMethod != nil {
                            loginButton(
                                title: warningTitle,
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .disabled(
                                provider.activity.isInFlight
                                    && provider.activity != .loggingIn
                            )
                            .help(reauthorizationHelp)
                        } else {
                            Label(warningTitle, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .fixedSize()
                        }
                    }

                    if let updateLabel = QuotaUpdatePresentation.headerLabel(
                        dataState: provider.dataState
                    ) {
                        Text(updateLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if provider.activity == .refreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                            .frame(width: 14, height: 14)
                            .accessibilityLabel(
                                ProviderActivityPresentation.title(for: .refreshing)
                                    ?? String(localized: "正在更新额度")
                            )
                    }

                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            if let notice = provider.sourceNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            if hasBodyContent {
                Divider()
                    .padding(.horizontal, 14)

                if shouldShowStatusRow {
                    ProviderQuotaStateRow(provider: provider)
                    if !provider.products.isEmpty {
                        Divider()
                            .padding(.horizontal, 14)
                    }
                }

                ForEach(Array(provider.products.enumerated()), id: \.element.id) { index, product in
                    if index > 0 {
                        Divider()
                            .padding(.horizontal, 10)
                    }

                    ProductQuotaSection(
                        product: product,
                        displayMode: displayMode,
                        resetTimeDisplayMode: resetTimeDisplayMode,
                        remainingTimeUnitStyle: remainingTimeUnitStyle,
                        now: now,
                        timeZone: timeZone,
                        expandedMetricIDs: expandedMetricIDs,
                        commonStaleTime: ProviderQuotaStatusPlacement.commonStaleTime(for: provider),
                        refreshIntervalSeconds: effectiveRefreshIntervalSeconds
                    )
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(.separator.opacity(0.55), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .alert(item: $loginNotice) { notice in
            Alert(
                title: Text("重新登录"),
                message: Text(notice.message),
                dismissButton: .default(Text("好"))
            )
        }
    }

    private var headerRecovery: ProviderQuotaHeaderRecoveryPresentation? {
        ProviderQuotaHeaderRecoveryPresentation(provider: provider)
    }

    private var reauthorizationHelp: String {
        if provider.activity == .loggingIn { return "取消本次登录" }
        if let expiresAt = provider.authenticationExpiresAt {
            return "授权到期：\(expiresAt.formatted(date: .abbreviated, time: .standard))。点击提前重新登录并刷新授权。"
        }
        return "点击重新登录账号，刷新授权并验证额度"
    }

    private var hasBodyContent: Bool {
        shouldShowStatusRow || !provider.products.isEmpty
    }

    private var shouldShowStatusRow: Bool {
        ProviderQuotaStatusPlacement.showsBodyStatusRow(for: provider)
    }

    private func loginButton(title: String, systemImage: String? = nil) -> some View {
        Button {
            if provider.activity == .loggingIn {
                guard !isLoginCancellationInFlight else { return }
                isLoginCancellationInFlight = true
                Task { @MainActor in
                    _ = await onLogin(.cancel)
                    isLoginCancellationInFlight = false
                }
                return
            }
            guard !isLoginInFlight else { return }
            isLoginInFlight = true
            Task { @MainActor in
                let result = await onLogin(.start)
                isLoginInFlight = false
                guard result != .verifiedFresh else { return }
                loginNotice = ProviderQuotaLoginNotice(
                    message: ProviderPresentation.loginFeedbackMessage(
                        result,
                        for: provider.id
                    )
                )
            }
        } label: {
            if provider.activity == .loggingIn {
                if isLoginCancellationInFlight {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在取消…")
                } else {
                    Text("取消登录")
                }
            } else if isLoginInFlight {
                ProgressView()
                    .controlSize(.small)
                Text("登录中…")
            } else if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
        .controlSize(.small)
        .fixedSize()
        .disabled(
            isLoginCancellationInFlight
                || (isLoginInFlight && provider.activity != .loggingIn)
        )
        .accessibilityLabel(
            provider.activity == .loggingIn
                ? String(localized: "取消 \(ProviderPresentation.displayName(for: provider.id)) 登录")
                : isLoginInFlight
                ? String(localized: "正在重新登录 \(ProviderPresentation.displayName(for: provider.id))")
                : String(localized: "重新登录 \(ProviderPresentation.displayName(for: provider.id))")
        )
        .accessibilityValue(
            isLoginInFlight || isLoginCancellationInFlight
                ? String(localized: "进行中")
                : ""
        )
        .accessibilityHint(
            provider.activity == .loggingIn
                ? String(localized: "取消本次官方授权流程")
                : String(localized: "启动官方登录流程并重新验证额度")
        )
    }
}

enum ProviderQuotaStatusPlacement {
    static func commonStaleTime(for provider: Stage3ProviderProjection) -> Date? {
        guard provider.partialDataState == nil, case let .stale(asOf) = provider.dataState else { return nil }
        let rows = provider.products.flatMap(\.metrics)
        return !rows.isEmpty && rows.allSatisfy { $0.dataState == .stale(asOf: asOf) } ? asOf : nil
    }

    static func showsBodyStatusRow(
        for provider: Stage3ProviderProjection
    ) -> Bool {
        if provider.partialDataState != nil { return true }
        if let failureCode = provider.failureCode {
            if case .expired = provider.rowState,
               failureCode == .authenticationExpired {
                return false
            }
            return true
        }
        if provider.activity.isInFlight {
            if case .expired = provider.rowState { return false }
            // A plain refresh is signaled by the header timestamp spinner;
            // a body row here would appear and vanish on every cycle.
            if provider.activity == .refreshing { return false }
            return true
        }
        if case .expired = provider.rowState { return false }
        if provider.products.isEmpty { return true }
        if provider.rowState != .connected,
           provider.rowState != .authenticationWarning { return true }
        if case .stale = provider.dataState { return true }
        return false
    }
}

struct ProviderQuotaHeaderRecoveryPresentation: Equatable {
    let title: String
    let detail: String?
    let actionTitle: String?

    init?(provider: Stage3ProviderProjection) {
        guard case let .expired(lastSuccessAt) = provider.rowState else {
            return nil
        }

        title = ProviderActivityPresentation.title(for: provider.activity)
            ?? String(localized: "登录已过期")
        if provider.partialDataState != nil {
            if let lastSuccessAt {
                detail = String(
                    localized: "上次成功 \(lastSuccessAt.formatted(date: .abbreviated, time: .shortened))"
                )
            } else if provider.products.isEmpty {
                detail = String(localized: "尚未获取额度数据")
            } else {
                detail = nil
            }
        } else if case let .stale(asOf) = provider.dataState {
            detail = String(
                localized: "显示 \(asOf.formatted(date: .abbreviated, time: .shortened)) 缓存数据"
            )
        } else if let lastSuccessAt {
            detail = String(
                localized: "上次成功 \(lastSuccessAt.formatted(date: .abbreviated, time: .shortened))"
            )
        } else if provider.products.isEmpty {
            detail = String(localized: "尚未获取额度数据")
        } else {
            detail = nil
        }
        if provider.activity == .loggingIn {
            actionTitle = String(localized: "取消登录")
        } else {
            actionTitle = provider.activity.isInFlight || provider.loginMethod == nil
                ? nil
                : String(localized: "重新登录")
        }
    }
}

private struct ProviderQuotaHeaderRecoveryView: View {
    let recovery: ProviderQuotaHeaderRecoveryPresentation

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(recovery.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                if let detail = recovery.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProviderQuotaLoginNotice: Identifiable {
    let id = UUID()
    let message: String
}

private struct ProviderQuotaStateRow: View {
    let provider: Stage3ProviderProjection

    var body: some View {
        HStack(spacing: 10) {
            stateIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if provider.failureCode != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(retryText(now: context.date))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var stateIcon: some View {
        if ProviderActivityPresentation.usesProgressIndicator(provider.activity) {
            ProgressView()
                .controlSize(.small)
        } else if provider.activity == .shuttingDown {
            Image(systemName: "stop.circle")
                .foregroundStyle(.secondary)
        } else if let failureCode = ProviderStatusPriority.visibleFailure(
            for: provider
        ) {
            let presentation = ProviderPresentation.failure(failureCode, for: provider.id)
            Image(systemName: presentation.symbol)
                .foregroundStyle(presentation.color)
        } else if ProviderStatusPriority.visiblePartial(for: provider) != nil {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundStyle(.orange)
        } else {
            switch provider.rowState {
            case .detecting:
                EmptyView()
            case .connected, .authenticationWarning:
                Image(systemName: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange)
            case .requiresLogin:
                Image(systemName: "key.fill")
                    .foregroundStyle(.orange)
            case .expired:
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.red)
            case .unavailable:
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var title: String {
        if let activityTitle = ProviderActivityPresentation.title(
            for: provider.activity
        ) {
            return activityTitle
        }
        if provider.rowState == .detecting { return String(localized: "正在检测") }
        if let failureCode = ProviderStatusPriority.visibleFailure(
            for: provider
        ) {
            return provider.isQuotaValidationFailure
                ? String(localized: "部分额度数据异常")
                : ProviderPresentation.failure(failureCode, for: provider.id).title
        }
        if ProviderStatusPriority.visiblePartial(for: provider) != nil {
            return String(localized: "部分信息未更新")
        }
        switch provider.rowState {
        case .detecting:
            return String(localized: "正在检测")
        case .connected, .authenticationWarning:
            if case .stale = provider.dataState {
                return String(localized: "数据已过期")
            } else {
                return String(localized: "尚未同步到额度数据")
            }
        case .requiresLogin:
            return String(localized: "需要登录")
        case .expired:
            return String(localized: "登录已过期")
        case .unavailable:
            return String(localized: "暂时无法获取额度")
        }
    }

    private func retryText(now: Date) -> String {
        if provider.activity.isInFlight { return String(localized: "正在重试…") }
        if provider.automaticRetry == false { return String(localized: "已设为手动刷新，请点击刷新重试") }
        if let retryAt = provider.retryAt, retryAt > now {
            return String(localized: "将于 \(retryAt.formatted(date: .omitted, time: .standard)) 自动重试")
        }
        return String(localized: "等待重新检测，可点击刷新重试")
    }

    private var detail: String? {
        if let activityDetail = ProviderActivityPresentation.detail(
            for: provider
        ) {
            return activityDetail
        }
        if let partial = provider.partialDataState {
            return String(
                localized: "部分项目显示 \(partial.retainedStaleAsOf.formatted(date: .abbreviated, time: .shortened)) 缓存数据"
            )
        }
        if ProviderQuotaStatusPlacement.commonStaleTime(for: provider) != nil { return nil }
        if case let .stale(asOf) = provider.dataState {
            return String(
                localized: "显示 \(asOf.formatted(date: .abbreviated, time: .shortened)) 缓存数据"
            )
        }
        switch provider.rowState {
        case .detecting, .requiresLogin:
            return provider.products.isEmpty ? String(localized: "尚未获取额度数据") : nil
        case let .expired(lastSuccessAt):
            guard let lastSuccessAt else {
                return provider.products.isEmpty ? String(localized: "尚未获取额度数据") : nil
            }
            return String(
                localized: "显示 \(lastSuccessAt.formatted(date: .abbreviated, time: .shortened)) 缓存数据"
            )
        case .connected, .authenticationWarning:
            return nil
        case .unavailable:
            return provider.products.isEmpty ? String(localized: "尚未获取额度数据") : nil
        }
    }
}

private struct ProductQuotaSection: View {
    let product: Stage3QuotaProductProjection
    let displayMode: QuotaDisplayMode
    let resetTimeDisplayMode: ResetTimeDisplayMode
    let remainingTimeUnitStyle: RemainingTimeUnitStyle
    let now: Date
    let timeZone: TimeZone
    let expandedMetricIDs: Set<String>
    let commonStaleTime: Date?
    let refreshIntervalSeconds: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = product.title {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    if let planLevel = product.planLevel {
                        PlanBadge(badge: planLevel)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.quaternary.opacity(0.45))
            }

            if product.metrics.isEmpty {
                HStack {
                    Text("暂无额度数据")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
                ForEach(Array(product.metrics.enumerated()), id: \.element.id) { index, metric in
                    if index > 0 {
                        Divider()
                            .padding(.leading, 14)
                    }
                    QuotaMetricRow(
                        metric: metric,
                        displayMode: displayMode,
                        resetTimeDisplayMode: resetTimeDisplayMode,
                        remainingTimeUnitStyle: remainingTimeUnitStyle,
                        now: now,
                        timeZone: timeZone,
                        commonStaleTime: commonStaleTime,
                        refreshIntervalSeconds: refreshIntervalSeconds,
                        initiallyExpanded: expandedMetricIDs.contains(metric.id)
                    )
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

enum QuotaMetricLayout {
    static let titleWidth: CGFloat = 116
    static let eventWidth: CGFloat = 96
    static let columnSpacing: CGFloat = 10
    static let horizontalPadding: CGFloat = 14
}

struct QuotaMetricRow: View {
    enum Layout {
        case standard
        case groupedWindow(expired: Bool)
    }

    let metric: Stage3QuotaMetricProjection
    let displayMode: QuotaDisplayMode
    let resetTimeDisplayMode: ResetTimeDisplayMode
    let remainingTimeUnitStyle: RemainingTimeUnitStyle
    let now: Date
    let timeZone: TimeZone
    let commonStaleTime: Date?
    let refreshIntervalSeconds: Int
    let layout: Layout

    init(
        metric: Stage3QuotaMetricProjection,
        displayMode: QuotaDisplayMode,
        resetTimeDisplayMode: ResetTimeDisplayMode = .officialDefault,
        remainingTimeUnitStyle: RemainingTimeUnitStyle = .chinese,
        now: Date = .now,
        timeZone: TimeZone = .current,
        commonStaleTime: Date?,
        refreshIntervalSeconds: Int,
        layout: Layout = .standard,
        initiallyExpanded: Bool = false
    ) {
        self.metric = metric
        self.displayMode = displayMode
        self.resetTimeDisplayMode = resetTimeDisplayMode
        self.remainingTimeUnitStyle = remainingTimeUnitStyle
        self.now = now
        self.timeZone = timeZone
        self.commonStaleTime = commonStaleTime
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.layout = layout
        self._isExpanded = State(initialValue: initiallyExpanded)
    }

    private var rowInsets: EdgeInsets {
        switch layout {
        case .standard:
            EdgeInsets(top: 10, leading: QuotaMetricLayout.horizontalPadding,
                       bottom: 10, trailing: QuotaMetricLayout.horizontalPadding)
        case .groupedWindow:
            EdgeInsets()
        }
    }

    @State private var isExpanded = false
    @State private var showingMissingExpiry = false

    private var expandableItems: [Stage3ResetEntitlementItem] {
        metric.resetEntitlements ?? []
    }

    private var presentation: QuotaMetricPresentation {
        QuotaMetricPresentation(metric: metric, mode: displayMode)
    }

    var body: some View {
        if case let .entitlement(count) = metric.value, count > 0, !presentation.hasDetails, metric.event == nil {
            let explanation = String(localized: "本次未取得到期时间")
            let expiry = QuotaResetTimeFormatter.unknownEntitlementExpiryPresentation
            Button {
                showingMissingExpiry.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    rowContent(showChevron: false)
                        .help("\(expiry.accessibilityLabel)。\(explanation)")
                    if showingMissingExpiry {
                        Text(explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, QuotaMetricLayout.horizontalPadding)
                            .padding(.bottom, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("quota.entitlement.\(metric.id)")
            .accessibilityLabel("\(metric.title)，\(presentation.valueText)")
            .accessibilityValue(expiry.accessibilityLabel)
            .accessibilityHint(explanation)
        } else if !presentation.hasDetails {
            rowContent(showChevron: false)
        } else {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    rowContent(showChevron: true)
                    if isExpanded {
                        expandedDetails
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("quota.\(isEntitlement ? "entitlement" : "details").\(metric.id)")
            .accessibilityHint(
                isExpanded
                    ? (isEntitlement ? String(localized: "收起重置卡明细") : String(localized: "收起用量详情"))
                    : (isEntitlement ? String(localized: "展开重置卡明细") : String(localized: "展开用量详情"))
            )
        }
    }

    private func rowContent(showChevron: Bool) -> some View {
        HStack(alignment: .center, spacing: QuotaMetricLayout.columnSpacing) {
            HStack(spacing: 6) {
                Text(metric.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let badge = metric.windowBadge, badge != metric.title {
                    Text(badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .frame(width: QuotaMetricLayout.titleWidth, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(valueText)
                        .font(.subheadline)
                        .foregroundStyle(valueColor)
                        .lineLimit(1)
                    if showChevron {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }

                if let progress = presentation.progressFraction {
                    ProgressView(value: progress)
                        .progressViewStyle(QuotaProgressStyle(color: barTint))
                        .frame(maxWidth: .infinity)
                        .accessibilityValue(valueText)
                }

                if case let .stale(asOf)? = metric.dataState, commonStaleTime != asOf {
                    Text(String(localized: "显示 \(asOf.formatted(date: .abbreviated, time: .shortened)) 的结果"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            QuotaEventLabel(presentation: eventPresentation)
        }
        .frame(maxWidth: .infinity)
        .padding(rowInsets)
        .accessibilityElement(children: .combine)
    }

    private var expandedDetails: some View {
        Group {
        if let detail = presentation.detailText {
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
        } else {
        VStack(alignment: .leading, spacing: 8) {
            Text("重置次数与到期时间")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(Array(expandableItems.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Divider()
                            .padding(.leading, 12)
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "clock")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(detailTitle(item))
                            .font(.caption)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        QuotaEventLabel(
                            presentation: QuotaResetTimeFormatter.entitlementDetailPresentation(
                                expiresAt: item.expiresAt,
                                displayMode: resetTimeDisplayMode,
                                unitStyle: remainingTimeUnitStyle,
                                relativeTo: now,
                                timeZone: timeZone
                            )
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8)
            )
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        }
        }
    }

    private func detailTitle(_ item: Stage3ResetEntitlementItem) -> String {
        if let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return String(localized: "重置权益")
    }

    private var valueText: String { presentation.valueText }

    private var valueColor: Color {
        if case .unlimited = metric.value { return .blue }
        if isStale { return .secondary }
        return .primary
    }

    private var isStale: Bool {
        if case .stale = metric.dataState { return true }
        return false
    }

    private var barTint: Color {
        if case .groupedWindow(expired: true) = layout { return .secondary }
        return switch QuotaAvailabilityBand.band(
            value: metric.value,
            asOf: metric.dataState?.asOf,
            now: now,
            refreshIntervalSeconds: refreshIntervalSeconds
        ) {
        case .low: .red
        case .medium: .yellow
        case .high: .green
        case .lost, .none: Color.secondary
        }
    }

    private var eventPresentation: QuotaEventPresentation {
        let isGroupedWindow: Bool
        let expired: Bool
        switch layout {
        case .standard:
            isGroupedWindow = false
            expired = false
        case let .groupedWindow(isExpired):
            isGroupedWindow = true
            expired = isExpired
        }
        return QuotaResetTimeFormatter.rowPresentation(
            metric: metric,
            isGroupedWindow: isGroupedWindow,
            expired: expired,
            displayMode: resetTimeDisplayMode,
            unitStyle: remainingTimeUnitStyle,
            relativeTo: now,
            timeZone: timeZone
        )
    }

    private var isEntitlement: Bool {
        if case .entitlement = metric.value { return true }
        return false
    }
}

struct QuotaEventLabel: View {
    let presentation: QuotaEventPresentation

    var body: some View {
        labelText
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(width: QuotaMetricLayout.eventWidth, alignment: .trailing)
            .accessibilityLabel(presentation.accessibilityLabel)
    }

    @ViewBuilder
    private var labelText: some View {
        if let helpText = presentation.helpText, !helpText.isEmpty {
            Text(presentation.text)
                .help(helpText)
        } else {
            Text(presentation.text)
        }
    }

    static func text(
        for event: Stage3TimeEvent,
        displayMode: ResetTimeDisplayMode = .officialDefault,
        unitStyle: RemainingTimeUnitStyle = .chinese,
        relativeTo now: Date = .now,
        timeZone: TimeZone = .current
    ) -> String {
        QuotaResetTimeFormatter.presentation(
            for: event,
            displayMode: displayMode,
            unitStyle: unitStyle,
            relativeTo: now,
            timeZone: timeZone
        ).text
    }
}

enum PlanBadgePresentation {
    static func accessibilityLabel(for badge: Stage3PlanBadge) -> String {
        switch badge.origin {
        case .reported:
            return String(localized: "\(badge.value) 套餐")
        case .inferred:
            return String(localized: "\(badge.value)，根据视频额度推测")
        }
    }
}

private struct PlanBadge: View {
    let badge: Stage3PlanBadge

    var body: some View {
        Text(badge.value)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityLabel(PlanBadgePresentation.accessibilityLabel(for: badge))
    }
}
