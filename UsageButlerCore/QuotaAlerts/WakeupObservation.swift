import Foundation
import CryptoKit
import UsageButlerDomain

/// Carries only fresh metric facts, never presentation text, account details or a cached time.
public struct WakeupReading: Sendable {
    struct Sample: Sendable {
        let remaining: Decimal?
        let resetAt: Date?
        let key: String
        var startsAt: Date? = nil
        var anchored: Bool { remaining.map { $0 < 100 } == true && resetAt != nil }
    }
    let at: Date
    private(set) var source: ProviderSourceIdentity?
    var samples: [WakeupWindow: Sample] = [:]

    init(at: Date, samples: [WakeupWindow: Sample], source: ProviderSourceIdentity? = nil) {
        self.source = source
        self.at = at
        self.samples = samples
    }

    public init(_ data: ProviderQuotaData, for target: ResetAutoWakeupTarget) {
        at = data.fetchedAt
        source = data.source
        for product in data.products {
            for metric in product.metrics {
                guard case .fresh(let measured) = metric.state.freshness, measured == at,
                    let w = metric.window, let left = QuotaWindowObservation.remaining(metric.value)
                else { continue }
                let window: WakeupWindow
                switch (target, data.providerID) {
                case (.openAICodex, .openAI) where product.sourceProductID == "codex":
                    if w.kind == .weekly {
                        window = .weekly
                    } else if w.kind == .shortCycle && w.duration == 18_000 {
                        window = .fiveHour
                    } else {
                        continue
                    }
                case (.miniMaxGeneral, .miniMax):
                    switch metric.id.sourceIdentity.sourceBucketID {
                    case "general.current_interval": window = .fiveHour
                    case "general.weekly": window = .weekly
                    default: continue
                    }
                default: continue
                }
                let end = w.endsAt ?? w.timeEvent?.occursAt
                samples[window] = .init(
                    remaining: left, resetAt: end.flatMap { $0 > at ? $0 : nil },
                    key: QuotaExhaustionEvaluator.stableMetricKey(for: metric.id.sourceIdentity), startsAt: w.startsAt)
            }
        }
    }

    public init(_ snapshot: AntigravityQuotaSnapshot, for target: ResetAutoWakeupTarget) {
        at = snapshot.importedAt
        guard target == .antigravityGemini || target == .antigravityClaudeGPT else { return }
        let prefix = target == .antigravityGemini ? "gemini-" : "3p-"
        for group in snapshot.groups {
            for bucket in group.buckets where bucket.id == prefix + bucket.window.rawValue {
                let window: WakeupWindow = bucket.window == .weekly ? .weekly : .fiveHour
                samples[window] = .init(
                    remaining: bucket.remainingFraction.map { $0 * 100 },
                    resetAt: bucket.resetAt.flatMap { $0 > at ? $0 : nil }, key: group.name)
            }
        }
    }
}

extension WakeupReading {
    // Only an existing random scope can distinguish accounts. Never derive a
    // scope from credentials, a user name, plan, or a quota percentage.
    var scope: String {
        guard let scope = source?.sessionScope else { return "" }
        return SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Persist only the cycle coordinates and a digest of the source and
    /// metric key. A missing peer or endpoint is not evidence of a full reset.
    struct Period: Codable, Sendable {
        let key: String
        let start: Date
        let end: Date

        func matches(_ other: Period) -> Bool {
            key == other.key && abs(start.timeIntervalSince(other.start)) <= 60
                && abs(end.timeIntervalSince(other.end)) <= 60
        }
    }

    func period(_ window: WakeupWindow, for target: ResetAutoWakeupTarget) -> Period? {
        guard let sample = samples[window], let end = sample.resetAt, end > at,
              let remaining = sample.remaining, (0...100).contains(remaining),
              target != .miniMaxGeneral || sample.startsAt != nil else { return nil }
        let start = sample.startsAt ?? end.addingTimeInterval(window == .weekly ? -604_800 : -18_000)
        guard start < end else { return nil }
        return .init(key: comparisonKey(sample, for: target), start: start, end: end)
    }

    func comparisonKey(_ sample: Sample, for target: ResetAutoWakeupTarget) -> String {
        let transport = source.map { String(describing: $0.transport) }
        let parts = [target.rawValue, transport, source?.adapterID, source?.executableIdentity,
                     source?.cliVersion, source?.schemaVersion, source?.contractVersion, sample.key]
        let key = SHA256.hash(data: Data(parts.compactMap { $0 }.joined(separator: "\0").utf8))
        return Data(key).base64EncodedString()
    }

    func isCurrent(_ windows: Set<WakeupWindow>, at now: Date) -> Bool {
        windows.allSatisfy { window in
            guard let sample = samples[window] else { return false }
            if let end = sample.resetAt { return now < end }
            return now.timeIntervalSince(at) < (window == .weekly ? 604_800 : 18_000)
        }
    }

    func matches(_ original: Self, windows: Set<WakeupWindow>) -> Bool {
        guard source == original.source, at >= original.at else { return false }
        return windows.allSatisfy { window in
            guard let old = original.samples[window], let new = samples[window],
                  old.key == new.key, let remaining = new.remaining, (0...100).contains(remaining)
            else { return false }
            if let end = old.resetAt, at >= end { return false }
            if let start = old.startsAt, let newer = new.startsAt, abs(newer.timeIntervalSince(start)) > 60 {
                return false
            }
            if let end = old.resetAt, let newer = new.resetAt,
               abs(newer.timeIntervalSince(end)) > max(60, at.timeIntervalSince(original.at) + 60) { return false }
            return true
        }
    }
}

struct WakeupTrigger: Sendable {
    let target: ResetAutoWakeupTarget
    let reading: WakeupReading
    var resetWindows: Set<WakeupWindow>
    // Codex distinguishes a crossed boundary from a value-only recovery.
    // Neither the observation time nor a rolling next target can stand in for it.
    private(set) var crossed: [WakeupWindow: Date]?
    private var canDiscoverPeer = true
    var unconfirmed: Set<WakeupWindow> = []
    var grant: WakeupGrant?
    var arrived: Date?
    var cycles: [WakeupWindow: String]

    init(target: ResetAutoWakeupTarget, reading: WakeupReading, cycles: [WakeupWindow: String]) {
        self.target = target
        self.reading = reading
        self.resetWindows = Set(cycles.keys)
        self.cycles = cycles
    }

    func boundary(for window: WakeupWindow) -> Date? {
        if let crossed { return crossed[window] }
        return reading.period(window, for: target)?.start
    }

    mutating func excludeRechecked(_ windows: Set<WakeupWindow>) {
        cycles = cycles.filter { !windows.contains($0.key) }
        // If the other Codex window gets its own job, the initiating
        // window already had its read budget. It isn't an unknown peer.
        if target == .openAICodex && !windows.isEmpty { canDiscoverPeer = false }
    }

    // Eligibility may narrow while the first notifications or CLI checks are
    // in flight. Preserve the original reset facts only for reporting.
    func selecting(_ preferences: WakeupPreferences) -> Self? {
        guard preferences.enabled else { return nil }
        var copy = self
        copy.cycles = cycles.filter { preferences[target].windows.contains($0.key) }
        return copy.cycles.isEmpty ? nil : copy
    }

    // A single reminder can cover two independently renewed periods. Compare
    // their starts, never their different next deadlines or the read timestamp.
    func spendingRounds() -> [Self] {
        guard resetWindows.count == 2 else { return [self] }
        guard let short = boundary(for: .fiveHour), let week = boundary(for: .weekly) else {
            // Incomplete evidence cannot authorize a second charge or a full
            // report. Reserve the selected signatures together against replay.
            var copy = self
            let selected = WakeupWindow.allCases.filter { cycles[$0] != nil }
            let primary = selected.first { reading.samples[$0]?.anchored != true } ?? selected.first
            copy.canDiscoverPeer = false
            copy.resetWindows = Set([primary].compactMap { $0 })
            return [copy]
        }
        guard abs(short.timeIntervalSince(week)) > 60 else { return [self] }
        let order: [WakeupWindow] = short < week ? [.fiveHour, .weekly] : [.weekly, .fiveHour]
        return order.compactMap { window in
            guard let signature = cycles[window] else { return nil }
            var copy = self
            copy.cycles = [window: signature]
            copy.canDiscoverPeer = false
            copy.resetWindows = [window]
            return copy
        }
    }

    func needsAnotherRead(after first: WakeupReading?, selected: Set<WakeupWindow>) -> Bool {
        guard let first else { return false }
        return reading.samples.contains { window, original in
            guard let sample = first.samples[window], sample.key == original.key,
                  let before = original.remaining, let now = sample.remaining,
                  (0...100).contains(before), (0...100).contains(now),
                  original.resetAt == nil, sample.resetAt == nil else { return false }
            if cycles[window] != nil || (selected.contains(window) && resetWindows.contains(window)) { return true }
            guard canDiscoverPeer, selected.contains(window) else { return false }
            // An unknown peer may acquire a new anchor on the shared retry.
            // Evidence already placing it in another period rules that out.
            let boundary = resetWindows.first.flatMap { self.boundary(for: $0) }
            return [original.startsAt, sample.startsAt].compactMap { $0 }.allSatisfy { start in
                abs(start.timeIntervalSince(boundary ?? reading.at)) <= 60
            }
        }
    }

    static func provider(_ data: ProviderQuotaData, resets: [QuotaMetricStatus],
                         prior: [String: String] = [:]) -> [Self] {
        guard !resets.isEmpty, data.providerID == .openAI || data.providerID == .miniMax else { return [] }
        let target: ResetAutoWakeupTarget = data.providerID == .openAI ? .openAICodex : .miniMaxGeneral
        let reading = WakeupReading(data, for: target)
        let cycles = reading.samples.compactMapValues { sample in
            resets.first { $0.metricKey == sample.key }?.cycleKey
        }
        guard !cycles.isEmpty else { return [] }
        var event = Self(target: target, reading: reading, cycles: cycles)
        if target == .openAICodex {
            // The weekly tracker signs the handled boundary (or "observed:").
            // The short tracker signs the NEXT deadline; it crossed the prior end.
            var boundaries: [WakeupWindow: Date] = [:]
            if let signature = cycles[.weekly], let timestamp = QuotaExhaustionTracker.resetTimestamp(from: signature) {
                let handled = Date(timeIntervalSince1970: timestamp)
                if handled <= reading.at {
                    boundaries[.weekly] = handled
                } else if let period = reading.period(.weekly, for: target), period.start <= reading.at,
                          period.end.timeIntervalSince(handled) > QuotaExhaustionTracker.resetCycleToleranceSeconds {
                    // Only a confirmed replacement can sign a still-future
                    // boundary. Keep that signature, but pair by the new
                    // week's start. Value-only recoveries never enter here.
                    boundaries[.weekly] = period.start
                }
            }
            if cycles[.fiveHour] != nil, let key = reading.samples[.fiveHour]?.key,
               let end = QuotaWindowObservation.previousEnd(key, in: prior), end <= reading.at {
                boundaries[.fiveHour] = end
            }
            event.crossed = boundaries
        }
        return [event]
    }

    static func antigravity(
        _ snapshot: AntigravityQuotaSnapshot,
        resets: [(group: String, window: AntigravityQuotaSnapshot.Window, remaining: Decimal, nextReset: Date)]
    ) -> [Self] {
        guard !resets.isEmpty else { return [] }
        return [ResetAutoWakeupTarget.antigravityGemini, .antigravityClaudeGPT].compactMap { target in
            let reading = WakeupReading(snapshot, for: target)
            var cycles: [WakeupWindow: String] = [:]
            for reset in resets {
                let window: WakeupWindow = reset.window == .weekly ? .weekly : .fiveHour
                guard reading.samples[window]?.key == reset.group else { continue }
                cycles[window] = "reset:\(reset.nextReset.timeIntervalSince1970)"
            }
            return cycles.isEmpty ? nil : .init(target: target, reading: reading, cycles: cycles)
        }
    }

    func discoversActivation(_ window: WakeupWindow, in fresh: WakeupReading?) -> Bool {
        // A rolling full target or an unchanged old target with new usage
        // is not a newly established time.
        if crossed != nil {
            guard let peer = fresh?.samples[window], peer.anchored,
                  peer.resetAt != reading.samples[window]?.resetAt else { return false }
        }
        guard canDiscoverPeer, let primary = resetWindows.first,
              let origin = boundary(for: primary) ?? (crossed == nil ? fresh?.period(primary, for: target)?.start : nil),
              let period = fresh?.period(window, for: target) else { return false }
        return abs(period.start.timeIntervalSince(origin)) <= 60
    }

    func summary(_ fresh: WakeupReading?, peerResetKnown: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日 HH:mm"
        let reporting = WakeupWindow.allCases.filter { window in
            if resetWindows.contains(window) { return true }
            // A confirmed reset that failed the round check isn't a new activation.
            return !peerResetKnown && discoversActivation(window, in: fresh)
        }
        return reporting.map { window in
            let sample = unconfirmed.contains(window) ? nil : fresh?.samples[window]
            let label = window == .weekly ? "下次周重置 " : (reporting.count == 1 ? "5 小时下次刷新 " : "5 小时刷新 ")
            return label + (sample?.resetAt.map(formatter.string(from:)) ?? "暂未返回时间")
        }.joined(separator: " · ")
    }
}
