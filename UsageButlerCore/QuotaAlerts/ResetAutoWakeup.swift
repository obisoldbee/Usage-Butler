import Foundation

public enum ResetAutoWakeupTarget: String, CaseIterable, Codable, Identifiable, Sendable {
    case openAICodex, miniMaxGeneral, antigravityGemini, antigravityClaudeGPT
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .openAICodex: "OpenAI Codex"
        case .miniMaxGeneral: "MiniMax 通用"
        case .antigravityGemini: "Antigravity · Gemini 模型"
        case .antigravityClaudeGPT: "Antigravity · Claude 和 GPT 模型"
        }
    }

    var notificationName: String {
        switch self {
        case .openAICodex: "Codex"
        case .miniMaxGeneral: "MiniMax"
        case .antigravityGemini: "Antigravity Gemini"
        case .antigravityClaudeGPT: "Antigravity Claude 和 GPT"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAICodex: "gpt-6-luna"
        case .miniMaxGeneral: "MiniMax-M3.1-Flash"
        case .antigravityGemini: "gemini-4-carbon"
        case .antigravityClaudeGPT: "claude-sonnet-5-5"
        }
    }
}

public enum WakeupWindow: String, Codable, CaseIterable, Sendable {
    case fiveHour, weekly
    public var title: String { self == .fiveHour ? "五小时重置" : "每周重置" }
}

public struct WakeupSelection: Codable, Equatable, Sendable {
    public var windows: Set<WakeupWindow> = []
    public var model: String { didSet { windowOnly = false } }
    public var effort: String? { didSet { windowOnly = false } }
    // An explicit choice stays visible even if a subsequent catalog omits it.
    public var selectedByUser = false
    // nil is a previously saved choice whose provenance is unknown.
    private var windowOnly: Bool? = true
    fileprivate var canSuggest: Bool { windowOnly == true && !selectedByUser }

    public init(_ target: ResetAutoWakeupTarget) {
        model = target.defaultModel
        effort = target == .miniMaxGeneral ? nil : "low"
    }

    public var label: String { model + (effort.map { "（\($0)）" } ?? "") }

    public mutating func choose(_ value: String, for target: ResetAutoWakeupTarget, in catalog: WakeupCatalog) {
        guard WakeupCatalog.isModelID(value) else { return }
        let changed = value != model
        model = value
        selectedByUser = true
        guard changed else { return }
        if target == .miniMaxGeneral { effort = nil; return }
        // A missing directory is not evidence against the previous level.
        guard catalog.models(for: target).contains(model),
              target != .openAICodex || !catalog.usesCodexPresets else { return }
        let available = catalog.efforts(for: model, target: target)
        if !available.contains(effort ?? "") {
            effort = available.contains("low") ? "low" : available.first
        }
    }
}

public struct WakeupPreferences: Equatable, Codable, Sendable {
    public enum Timeout: Int, Codable, CaseIterable, Sendable {
        case thirty = 30
        case fortyFive = 45
        case sixty = 60
    }
    public static let key = "usageButler.resetWakeup.preferences.v1"
    public static let defaultPrompt = "不要思考直接回复 ok。"
    public var enabled = false
    public var prompt = defaultPrompt
    public var timeout = Timeout.thirty
    private var choices: [String: WakeupSelection] = [:]

    public init() {}

    public subscript(_ target: ResetAutoWakeupTarget) -> WakeupSelection {
        get { choices[target.rawValue] ?? .init(target) }
        set { choices[target.rawValue] = newValue }
    }

    /// Offer an unconfigured group a compatible starting point. Only the
    /// user's acceptance can insert this selection into stored preferences.
    public func suggestedSelection(for target: ResetAutoWakeupTarget, in catalog: WakeupCatalog) -> WakeupSelection? {
        guard target == .antigravityGemini || target == .antigravityClaudeGPT,
              self[target].canSuggest, catalog.antigravityFailure == nil,
              !catalog.models(for: target).contains(target.defaultModel),
              let first = catalog.models(for: target).first else { return nil }
        var choice = self[target]
        let levels = catalog.efforts(for: first, target: target)
        choice.model = first
        choice.effort = levels.contains("low") ? "low" : levels.first
        choice.selectedByUser = true
        return catalog.nativeID(choice, for: target) == nil ? nil : choice
    }

    public var effectivePrompt: String {
        let line = prompt.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty || line.utf8.contains(0) ? Self.defaultPrompt : line
    }

    public static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
            var value = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        value.prompt = value.effectivePrompt
        for target in ResetAutoWakeupTarget.allCases {
            let item = value[target]
            guard WakeupCatalog.isModelID(item.model),
                item.effort.map(WakeupCatalog.levels.contains) ?? true
            else {
                value[target] = .init(target)
                continue
            }
            if target == .miniMaxGeneral, item.effort != nil { value[target].effort = nil }
            if target == .openAICodex && item.effort == nil { value[target].effort = "low" }
        }
        return value
    }

    public func save(_ defaults: UserDefaults) {
        var copy = self
        copy.prompt = effectivePrompt
        for target in ResetAutoWakeupTarget.allCases where !WakeupCatalog.isModelID(copy[target].model) {
            var saved = Self.load(defaults)[target]
            saved.windows = copy[target].windows
            copy[target] = saved
        }
        if let data = try? JSONEncoder().encode(copy) { defaults.set(data, forKey: Self.key) }
    }
}

/// Directory entries retain the exact native ID. Only advertised agy pairs can execute.
public struct WakeupCatalog: Equatable, Sendable {
    public static let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    private struct Entry: Equatable, Sendable {
        let family: String
        let effort: String?
        let nativeID: String
    }
    private var entries: [ResetAutoWakeupTarget: [Entry]] = [:]
    public enum CodexDirectory: Equatable, Sendable { case absent, damaged, loaded }
    public private(set) var codexDirectory: CodexDirectory
    private var listedCodexIDs = Set<String>()
    public var usesCodexPresets: Bool { codexDirectory != .loaded }

    func explicitlyDenies(_ choice: WakeupSelection) -> Bool {
        listedCodexIDs.contains(choice.model) && nativeID(choice, for: .openAICodex) == nil
    }
    public let antigravityFailure: WakeupFailure?

    mutating func replaceCodex(from source: Self) {
        entries[.openAICodex] = source.entries[.openAICodex]
        codexDirectory = source.codexDirectory
        listedCodexIDs = source.listedCodexIDs
    }

    public static func isModelID(_ value: String) -> Bool {
        value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}\z"#, options: .regularExpression) != nil
            && !value.lowercased().contains("persistent")
            && !value.lowercased().hasPrefix("sk-")
    }

    public init(codex: Data? = nil, antigravity: String = "", antigravityFailure: WakeupFailure? = nil) {
        self.antigravityFailure = antigravityFailure
        codexDirectory = codex == nil ? .absent : .damaged
        var openAI: [Entry] = []
        if let codex, let root = try? JSONSerialization.jsonObject(with: codex) as? [String: Any],
            let models = root["models"] as? [[String: Any]]
        {
            codexDirectory = .loaded
            for row in models {
                guard let id = row["slug"] as? String, Self.isModelID(id) else { continue }
                listedCodexIDs.insert(id)
                guard row["visibility"] as? String == "list", let levels = row["supported_reasoning_levels"] as? [Any]
                else { continue }
                for item in levels {
                    guard let level = item as? String ?? (item as? [String: Any])?["effort"] as? String,
                        Self.levels.contains(level)
                    else { continue }
                    openAI.append(.init(family: id, effort: level, nativeID: id))
                }
            }
        }
        entries[.openAICodex] =
            usesCodexPresets
            ? ["gpt-6-luna", "gpt-6-astra", "gpt-6-sol"].flatMap { id in
                ["low", "medium", "high", "xhigh", "max"].map { Entry(family: id, effort: $0, nativeID: id) }
            } : openAI
        entries[.miniMaxGeneral] = ["MiniMax-M3.1-Flash", "MiniMax-M3"].map {
            Entry(family: $0, effort: nil, nativeID: $0)
        }
        for line in antigravity.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[1].isEmpty else { continue }
            let id = String(fields[0])
            guard Self.isModelID(id) else { continue }
            let target: ResetAutoWakeupTarget
            if id.hasPrefix("gemini-") {
                target = .antigravityGemini
            } else if id.hasPrefix("claude-") || id.hasPrefix("gpt-") {
                target = .antigravityClaudeGPT
            } else {
                continue
            }
            let level = Self.levels.first { id.hasSuffix("-" + $0) }
            let family = level.map { String(id.dropLast($0.count + 1)) } ?? id
            entries[target, default: []].append(.init(family: family, effort: level, nativeID: id))
        }
    }

    public func models(for target: ResetAutoWakeupTarget) -> [String] {
        var seen = Set<String>()
        return entries[target, default: []].compactMap { seen.insert($0.family).inserted ? $0.family : nil }
    }

    public func efforts(for model: String, target: ResetAutoWakeupTarget) -> [String] {
        guard target != .miniMaxGeneral else { return [] }
        let matching = entries[target, default: []].filter { $0.family == model }
        if matching.isEmpty { return target == .openAICodex ? Self.levels : [] }
        return Self.levels.filter { level in matching.contains { $0.effort == level } }
    }

    public func nativeID(_ choice: WakeupSelection, for target: ResetAutoWakeupTarget) -> String? {
        guard Self.isModelID(choice.model) else { return nil }
        switch target {
        case .miniMaxGeneral: return choice.model
        case .openAICodex:
            guard !usesCodexPresets, models(for: target).contains(choice.model),
                  efforts(for: choice.model, target: target).contains(choice.effort ?? "") else { return nil }
            return choice.model
        case .antigravityGemini, .antigravityClaudeGPT:
            guard antigravityFailure == nil else { return nil }
            return entries[target]?.first { $0.family == choice.model && $0.effort == choice.effort }?.nativeID
        }
    }
}

public struct WakeupRequest: Sendable {
    public let target: ResetAutoWakeupTarget
    public let model: String
    public let effort: String?
    public let prompt: String
    public let timeout: WakeupPreferences.Timeout
    /// Checked after all CLI preflight work, immediately before spawning the model.
    public let authorize: @MainActor @Sendable () async -> Bool

    public init(
        target: ResetAutoWakeupTarget, model: String, effort: String?, prompt: String,
        timeout: WakeupPreferences.Timeout,
        authorize: @escaping @MainActor @Sendable () async -> Bool = { true }
    ) {
        self.target = target
        self.model = model
        self.effort = effort
        self.prompt = prompt
        self.timeout = timeout
        self.authorize = authorize
    }
}

public enum WakeupFailure: String, Error, Codable, Sendable {
    case missing = "CLI 缺失"
    case untrusted = "CLI 签名或版本未通过验证"
    case model = "模型或推理强度不可用"
    case authentication = "认证失效"
    case nonzero = "非零退出"
    case empty = "空回复"
    case timeout = "超时"
    case storage = "无法保存去重标记"
    case directory = "无法创建临时目录"
    case cancelled = "已取消"
}

public protocol QuotaResetWakeupRunner: Sendable {
    func run(_ request: WakeupRequest) async -> Result<String, WakeupFailure>
}
