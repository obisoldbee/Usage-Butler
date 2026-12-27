import SwiftUI
import UsageButlerCore

struct WakeupSettingsView: View {
    @ObservedObject var model: WakeupCoordinator
    @AppStorage(ProviderPreferenceKey.openAIEnabled) private var codex = true
    @AppStorage(ProviderPreferenceKey.miniMaxEnabled) private var miniMax = true
    @AppStorage(AntigravityQuotaRefresh.enabledKey) private var agy = false
    @AppStorage(ProviderPreferenceKey.quotaAlertsEnabled) private var alerts = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Toggle("重置后自动唤醒", isOn: $model.preferences.enabled)
                    .toggleStyle(.switch).font(.headline)
                    .accessibilityIdentifier("wakeup.enabled")
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                Button("刷新本机模型") { Task { await model.refreshCatalog(force: true) } }
                    .disabled(model.loading)
            }
            Text("已勾选的额度触发「已重置」提醒后，才可能调用本机 CLI 并消耗额度。后台固定标准速度，不加速。实际时间以复查为准，不能保证锁定。即使仅手动刷新，自动唤醒成功后仍复查一次，本轮原缺时间仍缺时最多再查一次。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text("唤醒提示词")
                TextField(WakeupPreferences.defaultPrompt, text: $model.promptText)
                    .textFieldStyle(.roundedBorder).lineLimit(1)
                    .accessibilityLabel("唤醒提示词")
                    .onSubmit { model.savePrompt() }
                    .accessibilityIdentifier("wakeup.prompt")
                if model.hasPendingPrompt {
                    Button("保存") { model.savePrompt() }
                    Button("取消") { model.cancelPrompt() }
                }
                Picker("超时上限", selection: $model.preferences.timeout) {
                    ForEach(WakeupPreferences.Timeout.allCases, id: \.self) { t in
                        Text("\(t.rawValue) 秒").tag(t)
                    }
                }.fixedSize()
            }
            if model.hasPendingPrompt {
                Text("提示词未保存。自动唤醒仍使用已保存的内容，测试前请保存或取消。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("提示词保存在本机，实际调用时发给对应模型。授权和原会话持续有效时，自动唤醒的脱敏回复摘要和复查时间会发至该飞书会话。请勿输入敏感信息。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("使用本机 CLI 当前账号。外部换号可能无法识别，可能消耗新账号额度并把结果发到原会话。换号前请关闭自动唤醒，切换后确认登录并重新查额，再决定是否启用。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !alerts {
                Label("额度提醒已关闭，开启后才会自动唤醒。", systemImage: "bell.slash")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("触发窗口与模型").font(.headline)
                Spacer()
                Text("测试唤醒独立于自动开关，实际调用模型才可能消耗额度。结果仅在本机显示。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(ResetAutoWakeupTarget.allCases) { target in
                WakeupCard(model: model, target: target, enabled: enabled(target))
            }
            Divider()
            Text("最近唤醒记录").font(.headline)
            if model.history.isEmpty {
                Text("暂无唤醒记录。这里会保留最近 20 条结果。").foregroundStyle(.secondary)
            } else {
                ForEach(model.history) { item in
                    WakeupHistoryRow(item: item)
                    Divider()
                }
            }
        }
        .task { await model.refreshCatalog() }
        .onDisappear { model.cancelPrompt() }
    }

    private func enabled(_ target: ResetAutoWakeupTarget) -> Bool {
        switch target {
        case .openAICodex: codex
        case .miniMaxGeneral: miniMax
        case .antigravityGemini, .antigravityClaudeGPT: agy
        }
    }
}

private struct WakeupCard: View {
    @ObservedObject var model: WakeupCoordinator
    let target: ResetAutoWakeupTarget
    let enabled: Bool
    @State private var modelDraft: String?
    @FocusState private var editingModel: Bool

    private var selection: WakeupSelection { model.preferences[target] }
    private var busy: Bool { model.running.contains(target) }
    private var supportsEffort: Bool { target != .miniMaxGeneral }
    private var models: [String] { model.catalog.models(for: target) }
    private var efforts: [String] { model.catalog.efforts(for: selection.model, target: target) }
    private var proposedModel: String {
        (modelDraft ?? selection.model).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func setModel(_ value: String) {
        modelDraft = nil
        model.preferences[target].choose(value, for: target, in: model.catalog)
    }

    private func commitModel() {
        guard modelDraft != nil else { return }
        setModel(proposedModel)
    }

    private func selected(_ window: WakeupWindow) -> Binding<Bool> {
        Binding(
            get: { selection.windows.contains(window) },
            set: { new in
                if new {
                    model.preferences[target].windows.insert(window)
                } else {
                    model.preferences[target].windows.remove(window)
                }
            })
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 14) {
                    Text(target.title).fontWeight(.semibold)
                    if !enabled { Text("当前来源未启用").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    ForEach(WakeupWindow.allCases, id: \.self) { window in
                        Toggle(window.title, isOn: selected(window)).toggleStyle(.checkbox)
                    }
                }
                HStack(spacing: 10) {
                    Text("模型")
                    HStack(spacing: 3) {
                        TextField("模型 ID", text: Binding(
                            get: { modelDraft ?? selection.model }, set: { modelDraft = $0 }))
                            .textFieldStyle(.roundedBorder).lineLimit(1)
                            .accessibilityLabel(target.title + "模型")
                            .focused($editingModel)
                            .onSubmit { commitModel() }
                            .onChange(of: editingModel) { if !$0 { commitModel() } }
                            .onDisappear { commitModel() }
                        Menu {
                            ForEach(models, id: \.self) { name in
                                Button {
                                    setModel(name)
                                } label: {
                                    if selection.model == name {
                                        Label(name, systemImage: "checkmark")
                                    } else {
                                        Text(name)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuIndicator(.hidden).fixedSize().disabled(models.isEmpty)
                        .accessibilityLabel("选择" + target.title + "模型")
                    }
                    Text("推理强度")
                    if supportsEffort && !efforts.isEmpty {
                        Picker(
                            "推理强度",
                            selection: Binding(
                                get: { selection.effort ?? "" },
                                set: { level in
                                    model.preferences[target].effort = level
                                    model.preferences[target].selectedByUser = true
                                })
                        ) {
                            if let saved = selection.effort, !efforts.contains(saved) {
                                Text(saved).tag(saved).disabled(true)
                            } else if selection.effort == nil {
                                Text("未设置").tag("").disabled(true)
                            }
                            ForEach(efforts, id: \.self) { Text($0).tag($0) }
                        }.labelsHidden().frame(width: 108)
                    } else {
                        Picker("推理强度", selection: .constant(0)) {
                            Text(!supportsEffort ? "不支持" : selection.effort ?? (models.isEmpty ? "未读取" : "不可用")).tag(0)
                        }.labelsHidden().disabled(true).frame(width: 108)
                    }
                    Button(busy ? "唤醒中…" : "测试唤醒") {
                        commitModel()
                        model.test(target)
                    }
                    .disabled(model.hasPendingPrompt || busy || model.loading || !WakeupCatalog.isModelID(proposedModel))
                    .accessibilityIdentifier("wakeup.test." + target.rawValue)
                }
                if target == .miniMaxGeneral {
                    hint("当前周期按通用额度计算。周额度为无限时，不会触发每周唤醒。")
                } else if target == .openAICodex && !model.canInvokeAutomatically(target) {
                    if model.catalog.usesCodexPresets {
                        hint("未读到有效模型缓存。预设仅供选择，自动调用已暂停。请刷新本机目录，或手动测试当前组合（实际调用可能消耗额度）。")
                    } else {
                        hint("目录未确认所选模型和档位，自动调用已暂停。请刷新目录或改选可用组合。目录外的自定义模型也可手动测试（实际调用可能消耗额度），本次运行有效。")
                    }
                } else if target == .openAICodex && model.catalog.usesCodexPresets {
                    hint("当前组合已在本次运行中通过测试。预设仅供选择。")
                } else if target != .openAICodex, let error = model.catalog.antigravityFailure, !model.loading {
                    hint("无法读取本机模型（\(error.rawValue)）。请检查 agy 后刷新。")
                } else if let suggestion = model.preferences.suggestedSelection(for: target, in: model.catalog),
                          !model.loading, modelDraft == nil {
                    Button("采用本组建议：\(suggestion.label)") { model.preferences[target] = suggestion }
                        .controlSize(.small)
                } else if target != .openAICodex && !model.canInvokeAutomatically(target) && !model.loading {
                    hint("本机目录未确认此模型和档位。已保留配置，请刷新或改选该组可用组合。")
                }
                if let feedback = model.feedback[target] {
                    Text(feedback).font(.callout).textSelection(.enabled)
                }
            }.padding(7)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wakeup." + target.rawValue)
    }

    private func hint(_ value: String) -> some View {
        Text(value).font(.caption).foregroundStyle(.secondary)
    }
}

private struct WakeupHistoryRow: View {
    let item: WakeupReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(item.timestamp, format: .dateTime.month().day().hour().minute().second())
                    .monospacedDigit().foregroundStyle(.secondary)
                Text(item.target.title).fontWeight(.medium)
                Text(item.trigger)
                Spacer()
                Text(item.state.rawValue).foregroundStyle(color)
            }
            Text([item.model, item.summary, item.anchor].filter { !$0.isEmpty }.joined(separator: " · "))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text("耗时 \(item.elapsed) ms · 二次飞书 \(item.delivery.rawValue)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var color: Color {
        switch item.state {
        case .replied: .green
        case .skipped: .secondary
        case .failed, .timeout: .orange
        }
    }
}

struct WakeupDiagnostics: View {
    @ObservedObject var model: WakeupCoordinator
    var body: some View {
        if !model.diagnostics.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("自动唤醒").font(.headline)
                ForEach(model.diagnostics) { event in
                    HStack {
                        Text(event.timestamp, format: .dateTime.month().day().hour().minute())
                        Text(event.target.title)
                        Text(event.failure.rawValue)
                    }
                }
                Divider()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
