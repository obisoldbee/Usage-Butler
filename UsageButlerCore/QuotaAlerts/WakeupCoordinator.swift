import Combine
import Foundation
import UsageButlerDomain

public struct WakeupReceipt: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case replied = "已回复"
        case skipped = "已跳过（已有实际用量）"
        case timeout = "超时"
        case failed = "失败"
    }
    public enum Delivery: String, Codable, Sendable {
        case accepted = "已接受"
        case failed = "失败"
        case unavailable = "未配置飞书"
        case unsent = "未发送"
        case uncertain = "结果未确认"
    }
    public let id: UUID
    public let timestamp: Date
    public let target: ResetAutoWakeupTarget
    public var trigger: String
    public let model: String
    public let state: State
    public let summary: String
    public let elapsed: Int
    public var anchor: String
    public var delivery: Delivery
}

public struct WakeupDiagnostic: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let target: ResetAutoWakeupTarget
    public let failure: WakeupFailure
}

/// Keep the spending fence independent of the bounded UI history. No best-effort
/// defaults write may authorize a billable call. On a corrupt ledger fail closed.
struct WakeupLedger {
    let url: URL

    enum Decision {
        case duplicate, merged(UUID), start(WakeupTrigger)
    }

    private struct Batch: Codable {
        let id: UUID
        let first: WakeupWindow
        let arrived: Date
        let observed: Date
        // Optional for older ledgers. Never infer a crossed boundary from
        // a missing field, and keep the existing per-window signatures.
        let boundary: Date?
        let keys: [WakeupWindow: String]?
        let periods: [WakeupWindow: WakeupReading.Period]?
        let revision: String
        let account: String

        enum Relation { case same, independent, unknown }

        func relation(to event: WakeupTrigger, window: WakeupWindow, reversed: Bool) -> Relation {
            // A lost endpoint alone neither establishes a new period nor
            // proves a full reset. Bound this case by both clocks in reserve.
            // Earlier ledgers retained reported MiniMax periods and the
            // Antigravity fixed windows, but not Codex's crossed boundary.
            let legacy = event.target == .openAICodex ? nil : periods?[first]?.start
            guard let boundary = boundary ?? legacy, let next = event.boundary(for: window) else { return .unknown }
            if abs(next.timeIntervalSince(boundary)) > 60 { return .independent }
            let sample = event.reading
            for (w, value) in sample.samples {
                if let prior = keys?[w], prior != sample.comparisonKey(value, for: event.target) {
                    return .independent
                }
            }
            // Both Codex trackers have already validated the crossing. A
            // missing next target on either read does not undo that evidence.
            if event.crossed != nil { return .same }
            let earlier = reversed ? window : first
            let later = reversed ? first : window
            func period(_ w: WakeupWindow, before: Bool) -> WakeupReading.Period? {
                before != reversed ? periods?[w] : sample.period(w, for: event.target)
            }
            guard let origin = period(earlier, before: true), let current = period(earlier, before: false),
                  let peer = period(later, before: false) else { return .unknown }
            let last = max(observed, sample.at)
            guard origin.matches(current), origin.end > last else { return .independent }
            guard let prior = period(later, before: true) else { return .unknown }
            if prior.matches(peer) { return .same }
            return prior.key == peer.key && prior.end <= last && abs(peer.start.timeIntervalSince(prior.end)) <= 60
                ? .same : .independent
        }
    }

    private func read() throws -> [String: [String]] {
        if !FileManager.default.fileExists(atPath: url.path) { return [:] }
        return try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: url))
    }

    private func save(_ values: [String: [String]]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(values).write(to: url, options: .atomic)
    }

    private func batchKey(_ event: WakeupTrigger) -> String { "pair." + event.target.rawValue }
    private static func account(_ event: WakeupTrigger) -> String {
        (event.grant?.account ?? "") + event.reading.scope
    }

    private static func batch(_ event: WakeupTrigger, first window: WakeupWindow,
                              id: UUID, grant: WakeupGrant) -> Batch {
        let periods = Dictionary(uniqueKeysWithValues: WakeupWindow.allCases.compactMap { w in
            event.reading.period(w, for: event.target).map { (w, $0) }
        })
        return Batch(id: id, first: window, arrived: event.arrived ?? event.reading.at,
                          observed: event.reading.at, boundary: event.boundary(for: window),
                          keys: event.reading.samples.mapValues { event.reading.comparisonKey($0, for: event.target) },
                          periods: event.crossed == nil ? periods : nil,
                          revision: grant.revision, account: Self.account(event))
    }

    private static func ordered(_ elapsed: TimeInterval, _ observed: TimeInterval) -> Bool {
        ((0...60).contains(elapsed) && (0...60).contains(observed))
            || ((-60..<0).contains(elapsed) && (-60..<0).contains(observed))
    }

    static func withinRound(_ event: WakeupTrigger, arrived: Date, observed: Date) -> Bool {
        ordered(arrived.timeIntervalSince(event.arrived ?? event.reading.at), observed.timeIntervalSince(event.reading.at))
    }

    // Use exactly the purchase ledger's two clocks and period comparison, but
    // do not reserve a signature or schedule a job for a report-only window.
    static func sameRound(_ event: WakeupTrigger, _ peer: WakeupTrigger) -> Bool {
        let arrival = peer.arrived ?? peer.reading.at
        guard let first = event.resetWindows.first, let other = peer.resetWindows.first, first != other,
              let grant = event.grant, event.reading.source == peer.reading.source,
              withinRound(event, arrived: arrival, observed: peer.reading.at) else { return false }
        let origin = batch(event, first: first, id: UUID(), grant: grant)
        return origin.relation(to: peer, window: other, reversed: arrival < origin.arrived) == .same
    }

    /// Arm only at actual launch authorization. A skipped or revoked window
    /// cannot take the next window's spending opportunity.
    func arm(_ event: WakeupTrigger, id: UUID) throws {
        var values = try read()
        let key = batchKey(event)
        values[key] = nil
        if event.cycles.count == 1, let window = event.cycles.keys.first, let grant = event.grant {
            let batch = Self.batch(event, first: window, id: id, grant: grant)
            values[key] = [String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)]
        }
        try save(values)
    }

    func reserve(_ event: WakeupTrigger, mergingOnly: UUID? = nil) throws -> Decision {
        var values = try read()
        let account = Self.account(event)
        func key(_ window: WakeupWindow) -> String {
            event.target.rawValue + "." + window.rawValue + (account.isEmpty ? "" : "." + account)
        }
        var trigger = event
        trigger.cycles = event.cycles.filter { window, signature in
            !(values[key(window)] ?? []).contains { QuotaExhaustionTracker.isSameCycle($0, signature) }
        }
        guard !trigger.cycles.isEmpty else { return .duplicate }
        var decision = Decision.start(trigger)
        let batchKey = batchKey(event)
        if let raw = values[batchKey]?.first, trigger.cycles.count == 1,
           let window = trigger.cycles.keys.first {
            let batch = try JSONDecoder().decode(Batch.self, from: Data(raw.utf8))
            let elapsed = (event.arrived ?? event.reading.at).timeIntervalSince(batch.arrived)
            let observed = event.reading.at.timeIntervalSince(batch.observed)
            // A first-channel attempt can finish out of order. Reorder only
            // when both independent stamps agree about the earlier event.
            if batch.first != window, batch.account == account, batch.revision == event.grant?.revision,
               Self.ordered(elapsed, observed), mergingOnly == nil || mergingOnly == batch.id {
                switch batch.relation(to: trigger, window: window, reversed: elapsed < 0) {
                case .same:
                    decision = .merged(batch.id)
                    values[batchKey] = nil
                case .unknown:
                    // Respect the first paid attempt without declaring a full
                    // reset. Only the observed signature is fenced against replay.
                    decision = .duplicate
                case .independent: break
                }
            }
        }
        if mergingOnly != nil, case .start = decision { return .duplicate }
        for (window, signature) in trigger.cycles {
            let k = key(window)
            values[k] = [signature] + (values[k] ?? []).prefix(63)
        }
        try save(values)
        return decision
    }
}

@MainActor
public final class WakeupCoordinator: ObservableObject {
    public typealias Read = @MainActor (ResetAutoWakeupTarget) async -> WakeupReading?
    public typealias Notify = @MainActor (QuotaAlertPayload, String) async -> WakeupReceipt.Delivery
    private static let historyKey = "usageButler.resetWakeup.history.v1"
    private let journal: (any ProviderDiagnosticRecording)?

    @Published public var preferences: WakeupPreferences {
        didSet {
            for target in ResetAutoWakeupTarget.allCases where
                oldValue.enabled != preferences.enabled || oldValue[target] != preferences[target]
                    || oldValue.effectivePrompt != preferences.effectivePrompt || oldValue.timeout != preferences.timeout {
                grants.invalidate(target)
                if oldValue[target].model != preferences[target].model || oldValue[target].effort != preferences[target].effort {
                    tested[target] = nil
                }
            }
            preferences.save(defaults)
        }
    }
    @Published public private(set) var catalog = WakeupCatalog() {
        didSet {
            if let proof = tested[.openAICodex], catalog.explicitlyDenies(proof.choice) {
                tested[.openAICodex] = nil
            }
        }
    }
    @Published public private(set) var loading = false
    @Published public private(set) var history: [WakeupReceipt]
    @Published public private(set) var diagnostics: [WakeupDiagnostic]
    @Published public private(set) var running = Set<ResetAutoWakeupTarget>()
    @Published public private(set) var feedback: [ResetAutoWakeupTarget: String] = [:]
    nonisolated let grants: WakeupGrants
    private var tested: [ResetAutoWakeupTarget: (choice: WakeupSelection, generation: UInt64)] = [:]
    private let defaults: UserDefaults
    private let ledger: WakeupLedger
    private let runners: [ResetAutoWakeupTarget: any QuotaResetWakeupRunner]
    private let load: @Sendable () async -> WakeupCatalog
    private let codexOnly: (@Sendable () async -> WakeupCatalog)?
    private let current: Read
    public typealias ReadPermit = @Sendable (WakeupReading?) -> Bool
    public typealias GuardedRead = @MainActor (ResetAutoWakeupTarget, @escaping ReadPermit) async -> WakeupReading?
    private let refresh: GuardedRead
    private let now: @Sendable () -> Date
    public struct DeliveryCheck: Sendable {
        fileprivate let rejected: @MainActor @Sendable () -> Void
        fileprivate let check: @MainActor @Sendable (Bool) async -> Bool
        public func recordRejection() async { await rejected() }
        public func preflight() async -> Bool { await check(false) }
        public func callAsFunction() async -> Bool { await check(true) }
    }
    public typealias GuardedNotify = @MainActor (QuotaAlertPayload, String, DeliveryCheck) async -> WakeupReceipt.Delivery
    private let notify: GuardedNotify
    private let pause: @Sendable (Duration) async -> Void
    private var catalogTask: Task<Void, Never>?
    private var jobs: [ResetAutoWakeupTarget: Task<Void, Never>] = [:]
    private struct Job {
        let trigger: WakeupTrigger?
        let destination: String?
        let grant: WakeupGrant
        let choice: WakeupSelection
        let prompt: String
        let timeout: WakeupPreferences.Timeout
    }
    private var pending: [ResetAutoWakeupTarget: [Job]] = [:]
    private var stopped = false

    public init(
        defaults: UserDefaults, ledgerURL: URL,
        runners: [ResetAutoWakeupTarget: any QuotaResetWakeupRunner],
        load: @escaping @Sendable () async -> WakeupCatalog,
        codexOnly: (@Sendable () async -> WakeupCatalog)? = nil,
        current: @escaping Read = { _ in nil }, refresh: @escaping Read = { _ in nil },
        notify: @escaping Notify,
        guardedNotify: GuardedNotify? = nil,
        guardedRefresh: GuardedRead? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        journal: (any ProviderDiagnosticRecording)? = nil,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        grants = WakeupGrants(defaults)
        self.defaults = defaults
        ledger = .init(url: ledgerURL)
        self.runners = runners
        self.load = load
        self.codexOnly = codexOnly
        self.current = current
        self.refresh = guardedRefresh ?? { target, _ in await refresh(target) }
        self.now = now
        self.notify = guardedNotify ?? { payload, destination, permitted in
            guard await permitted() else { return .unsent }
            return await notify(payload, destination)
        }
        self.journal = journal
        self.pause = pause
        preferences = .load(defaults)
        let receipts =
            defaults.data(forKey: Self.historyKey).flatMap {
                try? JSONDecoder().decode([WakeupReceipt].self, from: $0)
            } ?? []
        history = Array(receipts.prefix(20))
        diagnostics = []
    }

    public func updateDiagnostics(from events: [ProviderDiagnosticEvent]) {
        diagnostics = events.reversed().compactMap(\.wakeup)
    }

    public func refreshCatalog(force: Bool = false) async {
        guard !stopped else { return }
        if let catalogTask {
            await catalogTask.value
            return
        }
        guard force || catalog.antigravityFailure != nil || catalog.models(for: .antigravityGemini).isEmpty
            || catalog.models(for: .antigravityClaudeGPT).isEmpty else { return }
        let task = Task { [weak self, load] in
            let result = await load()
            guard let self, !self.stopped else { return }
            self.catalog = result
            self.loading = false
            self.catalogTask = nil
        }
        catalogTask = task
        loading = true
        await task.value
    }

    @Published private var promptDraft: String?

    public var promptText: String {
        get { promptDraft ?? preferences.prompt }
        set { promptDraft = newValue == preferences.prompt ? nil : newValue }
    }

    public var hasPendingPrompt: Bool { promptDraft != nil }

    public func savePrompt() {
        guard let draft = promptDraft else { return }
        var edited = preferences
        edited.prompt = draft
        preferences.prompt = edited.effectivePrompt
        promptDraft = nil
    }

    public func cancelPrompt() { promptDraft = nil }

    public func test(_ target: ResetAutoWakeupTarget) {
        guard !hasPendingPrompt, !stopped, jobs[target] == nil else { return }
        feedback[target] = nil
        schedule(target, trigger: nil, destination: nil)
    }

    public func invalidate(_ provider: ProviderID? = nil, newAccount: Bool = false) {
        if provider == nil { grants.invalidateAll(); tested.removeAll(); return }
        guard provider == .openAI || provider == .miniMax else { return }
        let target: ResetAutoWakeupTarget = provider == .openAI ? .openAICodex : .miniMaxGeneral
        grants.invalidate(target, newAccount: newAccount)
        tested[target] = nil
    }

    public func canInvokeAutomatically(_ target: ResetAutoWakeupTarget) -> Bool {
        nativeID(preferences[target], for: target, manual: false) != nil
    }

    private func nativeID(_ choice: WakeupSelection, for target: ResetAutoWakeupTarget, manual: Bool) -> String? {
        if let native = catalog.nativeID(choice, for: target) { return native }
        let proof = tested[target]
        guard target == .openAICodex, !catalog.explicitlyDenies(choice),
              WakeupCatalog.isModelID(choice.model),
              let effort = choice.effort, WakeupCatalog.levels.contains(effort),
              manual || (proof?.choice.model == choice.model && proof?.choice.effort == effort
                         && proof?.generation == grants.snapshot(target).continuity)
        else { return nil }
        return choice.model
    }

    private func allowed(_ target: ResetAutoWakeupTarget, trigger: WakeupTrigger?) -> Bool {
        guard !stopped, !Task.isCancelled else { return false }
        guard let trigger else { return true }
        let grant = grants.snapshot(target)
        guard grant.covers(trigger.grant, windows: Set(trigger.cycles.keys)) else { return false }
        let sourceEnabled =
            switch target {
            case .openAICodex: defaults.object(forKey: ProviderPreferenceKey.openAIEnabled) as? Bool ?? true
            case .miniMaxGeneral: defaults.object(forKey: ProviderPreferenceKey.miniMaxEnabled) as? Bool ?? true
            case .antigravityGemini, .antigravityClaudeGPT: defaults.bool(forKey: AntigravityQuotaRefresh.enabledKey)
            }
        return sourceEnabled && (defaults.object(forKey: ProviderPreferenceKey.quotaAlertsEnabled) as? Bool ?? true)
            && preferences.enabled && preferences[target].windows.isSuperset(of: trigger.cycles.keys)
    }

    nonisolated func arrivalTime() -> Date { now() }

    nonisolated func bind(_ event: WakeupTrigger) -> WakeupTrigger {
        var copy = event
        copy.grant = event.grant ?? grants.snapshot(event.target)
        copy.arrived = event.arrived ?? now()
        if let same = grants.recheckedWindows(event.reading, for: event.target) {
            copy.excludeRechecked(same)
        }
        return copy
    }

    func receive(_ triggers: [WakeupTrigger], destination: String?) {
        for event in triggers {
            guard let selected = bind(event).selecting(preferences) else { continue }
            for trigger in selected.spendingRounds() where allowed(trigger.target, trigger: trigger) {
                schedule(trigger.target, trigger: trigger, destination: destination)
            }
        }
    }

    private func schedule(_ target: ResetAutoWakeupTarget, trigger: WakeupTrigger?, destination: String?) {
        pending[target, default: []].append(Job(
            trigger: trigger, destination: destination, grant: trigger?.grant ?? grants.snapshot(target),
            choice: preferences[target], prompt: preferences.effectivePrompt, timeout: preferences.timeout))
        guard jobs[target] == nil else { return }
        running.insert(target)
        jobs[target] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let job = pending[target]?.first {
                pending[target]?.removeFirst()
                await execute(target, job: job)
            }
            running.remove(target)
            jobs[target] = nil
        }
    }

    func drain() async {
        for job in jobs.values { await job.value }
    }

    public func shutdown() async {
        stopped = true
        pending.removeAll()
        catalogTask?.cancel()
        for job in jobs.values { job.cancel() }
        await drain()
    }

    private func latest(_ trigger: WakeupTrigger) async -> WakeupReading? {
        guard allowed(trigger.target, trigger: trigger), let latest = await current(trigger.target),
              trigger.reading.isCurrent(Set(trigger.cycles.keys), at: now()),
              latest.isCurrent(Set(trigger.cycles.keys), at: now()),
              latest.matches(trigger.reading, windows: Set(trigger.cycles.keys)),
              allowed(trigger.target, trigger: trigger) else { return nil }
        return latest
    }

    private func used(_ event: WakeupTrigger, in latest: WakeupReading) -> Bool {
        event.cycles.keys.allSatisfy { latest.samples[$0]?.anchored == true }
    }

    private func mergeHistory(_ id: UUID, sibling: WakeupTrigger) {
        guard let index = history.firstIndex(where: { $0.id == id }) else { return }
        history[index].trigger = "全量重置"
        if history[index].state == .replied, let window = sibling.cycles.keys.first {
            let label = window == .weekly ? "下次周重置" : "5 小时"
            if !history[index].anchor.contains(label) {
                history[index].anchor += " · \(label) 暂未返回时间"
            }
        }
        persist()
    }

    // Only absorb a sibling if this job has actually crossed the launch gate.
    // The normal queue still handles skips, unrelated periods and other grants.
    private func includingPending(_ original: WakeupTrigger, id: UUID, fresh: WakeupReading? = nil,
                                  destination: String? = nil) async -> WakeupTrigger {
        var merged = original
        var candidates = pending[original.target]?.compactMap(\.trigger) ?? []
        if let fresh, original.target == .openAICodex, original.cycles.count == 1,
           let first = original.cycles.keys.first, original.boundary(for: first) != nil,
           grants.deliveryGeneration == original.grant?.delivery {
            // The first notification retains exclusive control of scheduling.
            // Only a verified peer covered by this fresh read may merge early.
            for peer in grants.announcements(for: original.target, destination: destination) {
                guard peer.reading.at > original.reading.at,
                      let window = peer.cycles.keys.first, window != first,
                      fresh.matches(peer.reading, windows: [window]) else { continue }
                candidates.append(peer)
            }
        }
        for sibling in candidates {
            guard sibling.grant == original.grant,
                  sibling.reading.source == original.reading.source,
                  allowed(sibling.target, trigger: sibling) else { continue }
            let windows = Set(sibling.cycles.keys)
            let verified = fresh?.matches(sibling.reading, windows: windows) == true
            if !verified, await latest(sibling) == nil { continue }
            guard case .merged = try? ledger.reserve(sibling, mergingOnly: id) else { continue }
            if !verified { merged.unconfirmed.formUnion(windows) }
            merged.resetWindows.formUnion(sibling.resetWindows)
            break
        }
        return merged
    }

    private func valid(_ job: Job, for target: ResetAutoWakeupTarget) -> Bool {
        allowed(target, trigger: job.trigger) && job.grant.revision == grants.snapshot(target).revision
            && preferences[target] == job.choice && preferences.effectivePrompt == job.prompt
            && preferences.timeout == job.timeout
    }

    private func execute(_ target: ResetAutoWakeupTarget, job: Job) async {
        let event = job.trigger, destination = job.destination
        guard valid(job, for: target) else { return }
        let id = UUID()
        var skip = false
        var failure: WakeupFailure?
        var selected = event
        if let event {
            guard let active = await latest(event) else { return }
            do {
                switch try ledger.reserve(event) {
                case .duplicate: return
                case .merged(let previous):
                    mergeHistory(previous, sibling: event)
                    return
                case .start(let narrowed): selected = narrowed
                }
            } catch { failure = .storage }
            if let selected, failure == nil { skip = used(selected, in: active) }
        }
        let trigger = selected
        if !skip && failure == nil && target != .miniMaxGeneral {
            if target == .openAICodex {
                if let codexOnly {
                    let local = await codexOnly()
                    guard !stopped else { return }
                    catalog.replaceCodex(from: local)
                }
            } else if catalog.antigravityFailure != nil || catalog.models(for: target).isEmpty {
                await refreshCatalog(force: true)
            }
            if let trigger {
                guard let active = await latest(trigger) else { return }
                skip = used(trigger, in: active)
            }
        }
        guard valid(job, for: target) else { return }
        let choice = job.choice
        let label = WakeupCatalog.isModelID(choice.model) ? choice.label : "无效模型"
        let prompt = job.prompt
        let start = ContinuousClock.now
        let timestamp = Date()
        var answer = ""
        if !skip, failure == nil {
            if let runner = runners[target], let native = nativeID(choice, for: target, manual: trigger == nil) {
                var revoked = false
                var storageFailed = false
                let request = WakeupRequest(
                    target: target, model: native, effort: choice.effort,
                    prompt: prompt, timeout: job.timeout
                ) { [weak self] in
                    guard let self else { return false }
                    if let trigger {
                        guard let active = await self.latest(trigger) else { revoked = true; return false }
                        skip = self.used(trigger, in: active)
                        guard !skip else { return false }
                    }
                    revoked = !self.valid(job, for: target)
                        || self.nativeID(choice, for: target, manual: trigger == nil) != native
                    guard !revoked else { return false }
                    if let trigger {
                        do { try self.ledger.arm(trigger, id: id) }
                        catch { storageFailed = true; return false }
                    }
                    return true
                }
                switch await runner.run(request) {
                case _ where revoked: return
                case _ where storageFailed: failure = .storage
                case _ where skip: break
                case .success(let text):
                    answer = Self.summary(text, prompt: prompt)
                    if answer.isEmpty { failure = .empty }
                case .failure(let error): failure = error
                }
            } else if runners[target] == nil {
                failure = .missing
            } else if target == .antigravityGemini || target == .antigravityClaudeGPT {
                failure = catalog.antigravityFailure ?? .model
            } else {
                failure = .model
            }
        }
        let duration = start.duration(to: .now).components
        let elapsed = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        guard valid(job, for: target) else { return }
        if let trigger, await latest(trigger) == nil { return }
        let status: WakeupReceipt.State =
            failure == .timeout ? .timeout : failure != nil ? .failed : skip ? .skipped : .replied
        if let failure {
            let event = WakeupDiagnostic(id: id, timestamp: timestamp, target: target, failure: failure)
            diagnostics =
                [event] + diagnostics.filter { $0.timestamp >= timestamp.addingTimeInterval(-604_800) }.prefix(199)
            await journal?.record(.init(wakeup: event))
        }
        if trigger == nil {
            guard valid(job, for: target) else { return }
            if status == .replied, target == .openAICodex, !catalog.explicitlyDenies(choice) {
                tested[target] = (choice, job.grant.continuity)
            }
            feedback[target] = "\(failure?.rawValue ?? "已回复 · " + answer) · \(elapsed) ms"
        }
        var anchor = ""
        var reporting = trigger
        if let trigger, status == .replied, allowed(target, trigger: trigger) {
            await pause(.seconds(2))
            do {
                var fresh = try await checkedRefresh(trigger)
                if trigger.needsAnotherRead(after: fresh, selected: job.choice.windows),
                   allowed(target, trigger: trigger) {
                    await pause(.seconds(3))
                    if let second = try await checkedRefresh(trigger) { fresh = second }
                }
                guard allowed(target, trigger: trigger) else { return }
                // Only coordinate the summary. Never stall the original call,
                // buy an unselected window, or wait for a channel callback.
                var peer: WakeupGrants.ResetFact?
                var peerResetKnown = false
                // The local receipt and any delivery use the same reset facts.
                if let fresh {
                    guard await latest(trigger) != nil else { return }
                    if let evidence = await grants.coveredPeer(of: trigger, through: fresh, destination: destination) {
                        peerResetKnown = target == .openAICodex
                        if case let .comparable(fact) = evidence, WakeupLedger.sameRound(trigger, fact.event) {
                            peer = fact
                            if grants.deliveryGeneration == trigger.grant?.delivery {
                                await fact.attempts.wait()
                            }
                            guard allowed(target, trigger: trigger) else { return }
                        }
                    }
                }
                reporting = await includingPending(trigger, id: id, fresh: fresh, destination: destination)
                if let peer, grants.snapshot(target).sameReportScope(as: peer.event.grant) {
                    reporting?.resetWindows.formUnion(peer.event.resetWindows)
                }
                anchor = reporting?.summary(fresh, peerResetKnown: peerResetKnown) ?? ""
            } catch { return }
        }
        if let trigger, !skip, status != .replied { reporting = await includingPending(trigger, id: id) }
        if let trigger, await latest(trigger) == nil { return }
        guard allowed(target, trigger: trigger) else { return }
        let kind = reporting.map { $0.resetWindows.count == 2 ? "全量重置" : $0.resetWindows.first?.title ?? "" } ?? "手动测试"
        let receipt = WakeupReceipt(
            id: id, timestamp: timestamp, target: target, trigger: kind,
            model: label, state: status, summary: failure?.rawValue ?? answer, elapsed: elapsed,
            anchor: anchor, delivery: .unsent)
        history = [receipt] + history.prefix(19)
        persist()
        guard let trigger, !skip, allowed(target, trigger: trigger) else { return }
        let delivered: WakeupReceipt.Delivery
        if let destination {
            let name = target.notificationName + " 自动唤醒"
            let payload: QuotaAlertPayload
            if let failure {
                let reason = failure == .timeout ? "超时未回复" : failure.rawValue
                payload = .init(title: name + "失败", bodyLines: ["模型 \(label) \(reason)，未能确认刷新时间。可在设置中手动处理，测试唤醒实际调用模型才可能消耗额度。"])
            } else {
                payload = .init(
                    title: name + "已回复",
                    bodyLines: ["模型 \(label)已回复：\(answer.prefix(40))", anchor])
            }
            let permitted = DeliveryCheck(rejected: { [weak self] in
                guard let self, let index = self.history.firstIndex(where: { $0.id == id }) else { return }
                self.history[index].delivery = .failed
                self.persist()
            }) { [weak self] handingOff in
                guard let self, await self.latest(trigger) != nil else { return false }
                let grant = self.grants.snapshot(target)
                guard grant.delivery == trigger.grant?.delivery,
                      grant.covers(trigger.grant, windows: Set(trigger.cycles.keys)),
                      let index = self.history.firstIndex(where: { $0.id == id }) else { return false }
                // The channel has verified the destination and is about to try
                // delivery. Repeated launch/retry checks are idempotent.
                if handingOff && self.history[index].delivery != .uncertain {
                    self.history[index].delivery = .uncertain
                    self.persist()
                }
                return true
            }
            guard grants.snapshot(target).delivery == trigger.grant?.delivery else { return }
            delivered = await notify(payload, destination, permitted)
        } else {
            delivered = .unavailable
        }
        if let index = history.firstIndex(where: { $0.id == id }) {
            history[index].delivery = delivered
            persist()
        }
    }

    private func checkedRefresh(_ trigger: WakeupTrigger) async throws -> WakeupReading? {
        guard await latest(trigger) != nil else { throw CancellationError() }
        let windows = Set(trigger.cycles.keys)
        let permit: ReadPermit = { [grants, now] live in
            guard let live, !Task.isCancelled,
                  grants.snapshot(trigger.target).covers(trigger.grant, windows: windows),
                  live.matches(trigger.reading, windows: windows) else { return false }
            let date = now()
            return trigger.reading.isCurrent(windows, at: date) && live.isCurrent(windows, at: date)
        }
        grants.beginCheck(trigger)
        defer { grants.endCheck(trigger.target) }
        guard let fresh = await refresh(trigger.target, permit) else { return nil }
        guard allowed(trigger.target, trigger: trigger), fresh.source == trigger.reading.source else {
            throw CancellationError()
        }
        guard fresh.at > trigger.reading.at else { return nil }
        guard fresh.matches(trigger.reading, windows: Set(trigger.cycles.keys)) else { throw CancellationError() }
        return fresh
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(history), forKey: Self.historyKey)
    }

    static func summary(_ text: String, prompt: String) -> String {
        func normalized(_ input: String) -> String {
            input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let value = normalized(text)
        let echo = normalized(prompt)
        // All ranges refer to the original normalized text. Replacing the
        // prompt first could erase the key that identifies a short secret.
        let patterns = [
            #"(?i)(?:["']?(?:access[_-]?token|refresh[_-]?token|token|secret|password|api[_-]?key|authorization|cookie)["']?\s*[:=]\s*)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?:Bearer\s+)?\S+)"#,
            #"(?i)(?:https?://|/Users/|sk-|Bearer\s+)\S+|[\w.+-]+@[\w.-]+|[A-Za-z0-9_-]{24,}"#
        ] + (echo.isEmpty ? [] : [NSRegularExpression.escapedPattern(for: echo)])
        let full = NSRange(value.startIndex..., in: value)
        var hidden = IndexSet()
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return "[已隐藏]" }
            for match in expression.matches(in: value, range: full) {
                hidden.insert(integersIn: match.range.location..<NSMaxRange(match.range))
            }
        }
        let safe = NSMutableString(string: value)
        for interval in hidden.rangeView.reversed() {
            safe.replaceCharacters(in: NSRange(interval), with: "[已隐藏]")
        }
        return String((safe as String).prefix(60))
    }
}
