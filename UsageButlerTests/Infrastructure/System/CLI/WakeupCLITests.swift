import Darwin
import Foundation
import UsageButlerDomain
import XCTest

@testable import UsageButlerCore
@testable import UsageButlerInfrastructure

final class WakeupCLITests: XCTestCase {
    private actor Stub: ChildProcessClient {
        var requests: [ChildProcessRequest] = []
        var version = "1.6.4"
        private var versionGate: TestClock?
        private var mmxOutput: String?
        private var next: [String: Result<ChildProcessOutput, ProviderFailure>] = [:]
        func failNext(_ command: String, _ code: FailureCode) {
            next[command] = .failure(.init(code: code, retryClass: .never, userMessageKey: "fixture",
                                           diagnosticCode: "fixture", recovery: nil))
        }
        func nextModels(_ text: String = "", code: Int32 = 0, stderr: String = "") {
            next["models"] = .success(.init(termination: .exited(code: code), standardOutput: Data(text.utf8),
                                             redactedStandardError: Data(stderr.utf8)))
        }
        func blockVersion(using clock: TestClock) { versionGate = clock }
        func setPrint(_ text: String, code: Int32) {
            next["--print=" + WakeupPreferences.defaultPrompt] = .success(.init(
                termination: .exited(code: code), standardOutput: Data(text.utf8), redactedStandardError: Data()))
        }
        func setMMX(_ output: String) { mmxOutput = output }
        var emptyDirectory = false
        func changeVersion(_ version: String) { self.version = version }
        func run(_ request: ChildProcessRequest) async -> Result<ChildProcessOutput, ProviderFailure> {
            requests.append(request)
            if let name = request.arguments.first, let override = next.removeValue(forKey: name) {
                return override
            }
            if let dir = request.isolatedWorkingDirectory {
                emptyDirectory = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) == []
            }
            let text: String
            switch request.arguments.first {
            case "--version":
                _ = await versionGate?.reading()
                text = version
            case "models": text = "gemini-4-carbon-low\tGemini\nclaude-sonnet-5-5-low\tClaude"
            case let arg? where arg.hasPrefix("--print="): text = #"{"status":"SUCCESS","response":"ok"}"#
            case "text":
                text = mmxOutput ?? #"{"content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"ok"}]}"#
            case "exec": text = "ok\n"
            default:
                return .failure(
                    .init(
                        code: .processFailed, retryClass: .never, userMessageKey: "fixture", diagnosticCode: "fixture",
                        recovery: nil))
            }
            return .success(
                .init(termination: .exited(code: 0), standardOutput: Data(text.utf8), redactedStandardError: Data()))
        }
        func shutdown() async {}
    }

    private func make(_ stub: Stub, trusted: Bool = true) throws -> WakeupCLI {
        let home = URL(fileURLWithPath: "/fixture/no-user")
        let agy = AntigravityQuotaQuery(
            processClient: stub, locate: { URL(fileURLWithPath: "/fixture/agy") },
            validateSignature: { _ in trusted }, homeDirectoryURL: home)
        let env = try MinimalChildEnvironmentBuilder().build(
            pathEntries: ["/fixture"], homeDirectoryURL: home,
            explicitProxyEnvironment: ["HTTPS_PROXY": "http://fixture.invalid:8888"])
        return WakeupCLI(
            codex: URL(fileURLWithPath: "/fixture/codex"), miniMax: URL(fileURLWithPath: "/fixture/mmx"),
            environment: env, agy: agy, process: stub)
    }

    private func command(_ target: ResetAutoWakeupTarget) -> WakeupRequest {
        let model = target.defaultModel + ([.antigravityClaudeGPT, .antigravityGemini].contains(target) ? "-low" : "")
        return .init(
            target: target, model: model, effort: "low", prompt: WakeupPreferences.defaultPrompt, timeout: .fortyFive)
    }

    @MainActor private final class Scenario {
        let suite = "io.github.obisoldbee.WakeupGate." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults: UserDefaults
        var latest: WakeupReading?
        var checks = 0
        var notifications: [QuotaAlertPayload] = []

        init() {
            defaults = UserDefaults(suiteName: suite)!
            for key in [ProviderPreferenceKey.quotaAlertsEnabled, ProviderPreferenceKey.miniMaxEnabled,
                        AntigravityQuotaRefresh.enabledKey] {
                defaults.set(true, forKey: key)
            }
        }
        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        func model(_ cli: WakeupCLI, _ target: ResetAutoWakeupTarget) -> WakeupCoordinator {
            latest = reading(false)
            let coordinator = WakeupCoordinator(
                defaults: defaults, ledgerURL: root.appendingPathComponent("ledger"),
                runners: [target: cli], load: { await cli.catalog() }, current: { _ in self.latest },
                refresh: { _ in self.checks += 1; return nil },
                notify: { payload, _ in self.notifications.append(payload); return .accepted },
                now: { Date(timeIntervalSince1970: 1_800_000_000) }, pause: { _ in })
            coordinator.preferences.enabled = true
            coordinator.preferences[target].windows = [.weekly]
            return coordinator
        }
        func reading(_ used: Bool) -> WakeupReading {
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            return .init(at: date.addingTimeInterval(used ? 5 : 0),
                samples: [.weekly: .init(remaining: used ? 97 : 100, resetAt: date.addingTimeInterval(604800), key: "wk"),
                          .fiveHour: .init(remaining: 100, resetAt: nil, key: "5")])
        }
    }

    @MainActor
    func testDelayedAgyVersionRechecksOptInSelectedWindowAndLatestUseBeforePrint() async throws {
        enum Change: CaseIterable { case off, unchecked, switched, sourceOff, alertsOff, used, sourceCycle, windowCycle, alertsCycle, invalidated, noCurrent }
        for change in Change.allCases {
            let s = Scenario()
            defer { s.clean() }
            let target = ResetAutoWakeupTarget.antigravityGemini
            let stub = Stub()
            let model = s.model(try make(stub), target)
            await model.refreshCatalog()
            let gate = TestClock()
            await gate.blockNextReading()
            await stub.blockVersion(using: gate)
            model.receive([.init(target: target, reading: s.reading(false),
                                 cycles: [.weekly: "wk", .fiveHour: "hours"])], destination: "fixture")
            await gate.waitUntilReadingIsBlocked()
            switch change {
            case .off: model.preferences.enabled = false
            case .unchecked: model.preferences[target].windows = []
            case .switched: model.preferences[target].windows = [.fiveHour]
            case .sourceOff: s.defaults.set(false, forKey: AntigravityQuotaRefresh.enabledKey)
            case .alertsOff: s.defaults.set(false, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
            case .sourceCycle:
                s.defaults.set(false, forKey: AntigravityQuotaRefresh.enabledKey)
                s.defaults.set(true, forKey: AntigravityQuotaRefresh.enabledKey)
            case .windowCycle:
                let saved = model.preferences[target].windows
                model.preferences[target].windows = []
                model.preferences[target].windows = saved
            case .alertsCycle:
                s.defaults.set(false, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
                s.defaults.set(true, forKey: ProviderPreferenceKey.quotaAlertsEnabled)
            case .invalidated: model.invalidate()
            case .noCurrent: s.latest = nil
            case .used: s.latest = s.reading(true)
            }
            await gate.resumeReading()
            await model.drain()
            let seen = await stub.requests.compactMap(\.arguments.first)
            XCTAssertEqual(seen, ["--version", "models", "--version"], "\(change)")
            print("offline preflight \(change): arguments=\(seen) rechecks=\(s.checks)")
            XCTAssertEqual(model.history.map(\.state), change == .used ? [.skipped] : [])
            XCTAssertTrue(s.notifications.isEmpty)
            XCTAssertEqual(s.checks, 0)
            XCTAssertTrue(model.diagnostics.isEmpty)
        }
    }

    @MainActor
    func testMiniMaxNestedErrorsAndThinkingNeverStartSuccessfulRecheck() async throws {
        let target = ResetAutoWakeupTarget.miniMaxGeneral
        let s = Scenario()
        defer { s.clean() }
        let stub = Stub()
        let model = s.model(try make(stub), target)
        let invalid = [
            #"{"text":"ok","base_resp":[{"status_code":"1008"},null]}"#,
            #"{"text":"ok","base_resp":{"data":{"error":"failed"}}}"#,
            #"{"text":"ok","base_resp":{"data":{"status_code":"1008","error":"fixture-denied"}}}"#,
            #"{"base_resp":{"choices":[{"message":{"status":" FAILED "}}]},"text":"ok"}"#,
            #"{"content":[{"type":"text","text":"ok","base_resp":false}]}"#,
            #"{"text":"ok","base_resp":{"data":{"message":[null,{"error":"failed"}]}}}"#,
            #"{"choices":[{"message":[{"code":"401"},null]}],"text":"ok"}"#,
            #"{"data":[{"code":"401"},null],"text":"ok"}"#,
            #"{"data":{"choices":[{"message":[null,{"error":"failed"}]}],"text":"ok"}}"#,
            #"{"choices":[{"message":{"code":"401","text":"ok"}},null],"text":"ok"}"#,
            #"{"content":[null,{"type":"text","code":"400","text":"ok"}],"text":"ok"}"#,
            #"{"data":{"text":"ok","choices":[{"message":{"content":"ok"}},{"message":{"error":"denied"}}]}}"#,
            #"{"choices":[{"message":{"text":"ok","content":[{"error":"denied"},42]}}]}"#,
            #"{"base_resp":{"code":"quota_error"},"text":"ok"}"#,
            #"{"status":" failed ","text":"ok"}"#,
            #"{"choices":[{"message":{"base_resp":{"code":"401"},"text":"ok"}}]}"#,
            #"{"content":[{"type":"text","base_resp":{"success":false},"text":"ok"}]}"#,
            #"{"message":{"error":"failed","text":"ok"}}"#, #"{"type":"thinking","text":"x"}"#,
            #"{"code":"429","text":"ok"}"#,
            #"{"data":{"base_resp":{"status_code":"1008"},"content":"ok"}}"#,
            #"{"choices":[{"message":{"status_code":"401","content":"ok"}}]}"#,
            #"{"code":"model_error","content":"ok"}"#,
            #"{"choices":[{"message":{"role":"assistant","type":"thinking","text":"x"}}]}"#,
            #"{"data":{"message":{"success":false,"content":"ok"}}}"#,
            #"{"choices":[{"error":"failed","message":{"content":"ok"}}]}"#,
            #"{"content":[{"type":"text","error":"failed","text":"ok"}]}"#,
            #"{"message":{"type":"tool_result","text":"not assistant"}}"#,
            #"{"role":"user","message":{"content":"not assistant"}}"#
        ]
        for (n, text) in invalid.enumerated() {
            await stub.setMMX(text)
            model.receive([.init(target: target, reading: s.reading(false), cycles: [.weekly: "\(n)"])],
                          destination: "fixture")
            await model.drain()
            XCTAssertEqual(model.history.first?.state, .failed, text)
            XCTAssertEqual(s.notifications.count, n + 1)
            let saved = try JSONEncoder().encode(model.history)
            let diagnostics = try JSONEncoder().encode(model.diagnostics)
            for output in [String(decoding: saved, as: UTF8.self), String(decoding: diagnostics, as: UTF8.self),
                           s.notifications.last?.bodyLines.joined() ?? ""] {
                XCTAssertFalse(output.contains("base_resp") || output.contains("quota_error") || output.contains("fixture-denied"))
            }
        }
        let runs = await stub.requests.filter { $0.arguments.first == "text" }.count
        XCTAssertEqual(runs, invalid.count)
        XCTAssertEqual(s.checks, 0)
        XCTAssertEqual(s.notifications.count, invalid.count)
        XCTAssertTrue(s.notifications.allSatisfy { $0.title.contains("失败") })
        XCTAssertTrue(s.notifications.allSatisfy {
            $0.bodyLines.joined().contains("可在设置中手动处理，测试唤醒实际调用模型才可能消耗额度")
        })
        let successes = s.notifications.filter { $0.title.contains("已回复") }.count
        XCTAssertEqual(successes, 0)
        print("offline mmx: inputs=\(invalid.count) runs=\(runs) notices=\(s.notifications.count) rechecks=\(s.checks) successes=\(successes)")
    }

    @MainActor
    func testBothAgyGroupsTrimOnlyStatusEdgesAndHonorErrors() async throws {
        for target in [ResetAutoWakeupTarget.antigravityGemini, .antigravityClaudeGPT] {
            let cases: [(String, Int32, Bool)] = [
                (#"{"status":" SUCCESS ","response":"ok"}"#, 0, true),
                (#"{"status":"\tSUCCESS\r\n","response":"ok"}"#, 0, true),
                (#"{"status":"SUCCESS","response":"ok"}"#, 0, true),
                (#"{"status":" FAILED ","response":"ok"}"#, 0, false),
                (#"{"status":" SUCCESS ","data":{"error":"bad"},"response":"ok"}"#, 0, false),
                (#"{"status":"SUCCESS","message":{"code":"401"},"response":"ok"}"#, 0, false),
                (#"{"status":[],"response":"ok"}"#, 0, false),
                (#"{"status":"success","response":"ok"}"#, 0, false),
                (#"{"status":"SUC CESS","response":"ok"}"#, 0, false),
                (#"{"status":"SUCCESS","response":"ok"}"#, 1, false),
                (#"{"status":" SUCCESS ","response":" "}"#, 0, false)
            ]
            let s = Scenario()
            defer { s.clean() }
            let stub = Stub()
            let model = s.model(try make(stub), target)
            for (n, item) in cases.enumerated() {
                let before = s.checks
                await stub.setPrint(item.0, code: item.1)
                model.receive([.init(target: target, reading: s.reading(false), cycles: [.weekly: "edge-\(n)"])],
                              destination: "fixture")
                await model.drain()
                let success = s.notifications.last?.title.contains("已回复") == true
                let runs = await stub.requests.filter { $0.arguments.first?.hasPrefix("--print=") == true }.count
                print("agy-edge", target, n, "runs", runs, "checks", s.checks - before,
                      "success", success, "notifications", s.notifications.count)
                XCTAssertEqual(runs, n + 1)
                XCTAssertEqual(s.notifications.count, n + 1)
                XCTAssertEqual(success, item.2)
                XCTAssertEqual(s.checks - before, item.2 ? 1 : 0)
            }
        }
    }

    @MainActor
    func testAgyDirectoryRecoversForNextCycleAndManualTestWithoutRestart() async throws {
        let s = Scenario()
        defer { s.clean() }
        let target = ResetAutoWakeupTarget.antigravityGemini
        let stub = Stub()
        let model = s.model(try make(stub), target)
        func reset(_ cycle: String) async {
            model.receive([.init(target: target, reading: s.reading(false), cycles: [.weekly: cycle])],
                          destination: "fixture")
            await model.drain()
        }
        await stub.failNext("models", .timedOut)
        await reset("first")
        XCTAssertEqual(model.history.first?.state, .timeout)
        XCTAssertEqual(model.catalog.antigravityFailure, .timeout)
        await reset("first")
        XCTAssertEqual(model.history.count, 1)
        await reset("next")
        XCTAssertEqual(model.history.first?.state, .replied)
        XCTAssertNil(model.catalog.antigravityFailure)
        await stub.nextModels(code: 1, stderr: "not logged in")
        await model.refreshCatalog(force: true)
        XCTAssertEqual(model.catalog.antigravityFailure, .authentication)
        model.test(target)
        await model.drain()
        XCTAssertEqual(model.history.first?.trigger, "手动测试")
        XCTAssertEqual(model.history.first?.state, .replied)
        XCTAssertNil(model.catalog.antigravityFailure)
        await model.refreshCatalog()
        let seen = await stub.requests.compactMap(\.arguments.first)
        XCTAssertEqual(seen.filter { $0 == "models" }.count, 4)
        XCTAssertEqual(seen.filter { $0.hasPrefix("--print=") }.count, 2)
        print("offline directory recovery: \(seen) history=\(model.history.map(\.state))")
    }

    @MainActor
    func testAgyReloadsOnlyWhenRequestedGroupIsEmptyOrDirectoryFailed() async throws {
        let s = Scenario()
        defer { s.clean() }
        let stub = Stub()
        let model = s.model(try make(stub), .antigravityClaudeGPT)
        await stub.failNext("models", .processFailed)
        await model.refreshCatalog()
        XCTAssertEqual(model.catalog.antigravityFailure, .nonzero)
        await stub.nextModels("gemini-4-carbon-low\tGemini")
        await model.refreshCatalog()
        XCTAssertEqual(model.catalog.models(for: .antigravityGemini), ["gemini-4-carbon"])
        XCTAssertTrue(model.catalog.models(for: .antigravityClaudeGPT).isEmpty)
        for _ in 0..<2 {
            model.test(.antigravityClaudeGPT)
            await model.drain()
            XCTAssertEqual(model.history.first?.state, .replied)
        }
        let calls = await stub.requests.filter { $0.arguments == ["models"] }.count
        XCTAssertEqual(calls, 3)
    }

    func testAgyDirectoryDistinguishesTimeoutAuthenticationExitAndVersionQueryFailure() async throws {
        let stub = Stub()
        let cli = try make(stub)
        let failures: [(FailureCode, WakeupFailure)] = [
            (.timedOut, .timeout), (.authenticationExpired, .authentication), (.authenticationRequired, .authentication),
            (.processFailed, .nonzero), (.missingExecutable, .missing), (.cancelled, .cancelled),
        ]
        for (code, expected) in failures {
            await stub.failNext("models", code)
            let directory = await cli.catalog()
            XCTAssertEqual(directory.antigravityFailure, expected, "\(code)")
        }
        let exits: [(String, WakeupFailure)] = [
            ("not authenticated", .authentication), ("deadline exceeded", .timeout), ("unknown error", .nonzero),
            ("Run agy login", .authentication), ("timeout", .timeout),
        ]
        for (message, expected) in exits {
            await stub.nextModels(code: 2, stderr: message)
            let directory = await cli.catalog()
            XCTAssertEqual(directory.antigravityFailure, expected, message)
        }
        await stub.failNext("--version", .processFailed)
        let queryFailed = await cli.catalog()
        XCTAssertEqual(queryFailed.antigravityFailure, .nonzero)
        let lookups = await stub.requests.filter { $0.arguments == ["models"] }
        XCTAssertEqual(lookups.count, failures.count + exits.count)
        XCTAssertTrue(lookups.allSatisfy { $0.nonZeroExitPolicy == .returnBoundedOutput })
    }

    func testLeadingDashPromptIsOneAgyPrintArgument() {
        let prompt = "--model other\n-x"
        for target in [ResetAutoWakeupTarget.antigravityGemini, .antigravityClaudeGPT] {
            let command = WakeupCLI.command(
                .init(target: target, model: target.defaultModel + "-low", effort: "low", prompt: prompt,
                      timeout: .thirty),
                executable: URL(fileURLWithPath: "/fixture/agy"), environment: [:],
                directory: URL(fileURLWithPath: "/fixture"))
            XCTAssertEqual(command.arguments.first, "--print=" + prompt)
            XCTAssertEqual(command.arguments.filter { $0 == "--model" }.count, 1)
            XCTAssertFalse(command.arguments.contains(prompt))
        }
    }

    func testErrorFieldRequiresMeaningfulContentAndNeverMasksOtherFailureFlags() {
        for target in [ResetAutoWakeupTarget.miniMaxGeneral, .antigravityGemini] {
            func reply(_ error: String, extra: String = "") -> Result<String, WakeupFailure> {
                let raw = #"{"text":"ok","error":\#(error)\#(extra)}"#
                return WakeupCLI.reply(
                    .init(termination: .exited(code: 0), standardOutput: Data(raw.utf8), redactedStandardError: Data()),
                    for: target)
            }
            for empty in ["null", "false", "[]", "{}", "\"\"", #""  \n\t""#] {
                XCTAssertEqual(reply(empty), .success("ok"), empty)
                XCTAssertEqual(reply(empty, extra: #","success":false"#), .failure(.nonzero), empty)
            }
            for error in ["true", #""failed""#, #"{"msg":"failed"}"#, #"["failed"]"#] {
                XCTAssertEqual(reply(error), .failure(.nonzero), error)
            }
        }
    }

    func testThreeCLIContractsUseResolvedPathsIsolatedCWDAndNoSpeedOrPersistent() async throws {
        let stub = Stub()
        let cli = try make(stub)
        _ = await cli.catalog()
        for target in ResetAutoWakeupTarget.allCases {
            let result = await cli.run(command(target))
            XCTAssertEqual(try result.get(), "ok")
            let last = await stub.requests.last
            let call = try XCTUnwrap(last)
            let dir = try XCTUnwrap(call.isolatedWorkingDirectory)
            let empty = await stub.emptyDirectory
            XCTAssertTrue(empty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
            XCTAssertEqual(call.limits.timeout, .seconds(45))
            XCTAssertFalse(
                call.arguments.contains {
                    ["--service-tier", "--speed", "fast", "priority", "persistent"].contains($0)
                })
            XCTAssertEqual(call.environment["HOME"], "/fixture/no-user")
            XCTAssertNil(call.environment["OPENAI_API_KEY"])
            switch target {
            case .openAICodex:
                XCTAssertEqual(call.executableURL.path, "/fixture/codex")
                XCTAssertEqual(call.environment["HTTPS_PROXY"], "http://fixture.invalid:8888")
                XCTAssertEqual(call.standardInput, Data(WakeupPreferences.defaultPrompt.utf8))
                XCTAssertEqual(
                    call.arguments,
                    [
                        "exec", "--ephemeral", "--ignore-user-config", "--ignore-rules",
                        "--disable", "hooks", "--disable", "plugins", "--disable", "shell_tool", "--disable",
                        "multi_agent_v2",
                        "--sandbox", "read-only", "--no-read-memories", "--no-subagents", "--web-search", "disabled",
                        "--skip-git-repo-check", "-C", dir.path, "-m", "gpt-6-luna", "--effort", "low", "-",
                    ])
            case .miniMaxGeneral:
                XCTAssertEqual(call.executableURL.path, "/fixture/mmx")
                XCTAssertEqual(
                    call.arguments,
                    [
                        "text", "chat", "--model", "MiniMax-M3.1-Flash", "--message",
                        "user:不要思考直接回复 ok。", "--max-tokens", "128", "--non-interactive", "--quiet", "--output", "json",
                        "--timeout", "45",
                    ])
            default:
                XCTAssertEqual(call.executableURL.path, "/fixture/agy")
                XCTAssertEqual(
                    call.arguments,
                    [
                        "--print=" + WakeupPreferences.defaultPrompt, "--output-format", "json",
                        "--print-timeout", "45s", "--disable-slash-commands", "--sandbox", "--model",
                        target.defaultModel + "-low",
                    ])
                XCTAssertNil(call.environment["HTTPS_PROXY"])
            }
        }
        let sequence = await stub.requests.compactMap(\.arguments.first)
        let prompt = "--print=" + WakeupPreferences.defaultPrompt
        XCTAssertEqual(sequence, ["--version", "models", "exec", "text", "--version", prompt, "--version", prompt])
    }

    func testUntrustedOrOldAgyCannotListOrInvoke() async throws {
        for trusted in [false, true] {
            let stub = Stub()
            await stub.changeVersion("1.0.0")
            let cli = try make(stub, trusted: trusted)
            let directory = await cli.catalog()
            XCTAssertTrue(directory.models(for: .antigravityGemini).isEmpty)
            let result = await cli.run(command(.antigravityGemini))
            XCTAssertEqual(result, .failure(.untrusted))
            let args = await stub.requests.map(\.arguments)
            XCTAssertEqual(args, trusted ? [["--version"]] : [])
        }
    }

    func testAgyMissingNativeEntryNeverGuessesAnID() async throws {
        let stub = Stub()
        let cli = try make(stub)
        _ = await cli.catalog()
        let result = await cli.run(
            .init(
                target: .antigravityGemini, model: "gemini-9-unknown-low",
                effort: "low", prompt: "fixture", timeout: .thirty))
        XCTAssertEqual(result, .failure(.model))
        let count = await stub.requests.count
        XCTAssertEqual(count, 2)
    }

    func testExitZeroStillRequiresARealReplyAndNoErrorEnvelope() {
        func output(_ text: String, code: Int32 = 0) -> ChildProcessOutput {
            .init(termination: .exited(code: code), standardOutput: Data(text.utf8), redactedStandardError: Data())
        }
        XCTAssertEqual(WakeupCLI.reply(output(" \n"), for: .openAICodex), .failure(.empty))
        for target in [ResetAutoWakeupTarget.openAICodex, .miniMaxGeneral] {
            for raw in ["42", "true", "false", "0"] {
                XCTAssertEqual(WakeupCLI.reply(output(raw), for: target), .success(raw))
            }
            for raw in ["{}", "[]", #"{"type":"thinking","text":"ok"}"#,
                        #"{"content":[{"type":"thinking","thinking":"ok"}]}"#] {
                if case .success = WakeupCLI.reply(output(raw), for: target) { XCTFail(raw) }
            }
        }
        XCTAssertEqual(WakeupCLI.reply(output("ok", code: 2), for: .openAICodex), .failure(.nonzero))
        XCTAssertEqual(
            WakeupCLI.reply(output(#"{"status":"ERROR","response":"unauthorized"}"#), for: .antigravityGemini),
            .failure(.authentication))
        XCTAssertEqual(
            WakeupCLI.reply(output(#"{"content":[{"type":"thinking","thinking":"secret"}]}"#), for: .miniMaxGeneral),
            .failure(.empty))
        XCTAssertEqual(WakeupCLI.reply(output(#"{"result":"ok"}"#), for: .antigravityClaudeGPT), .success("ok"))
    }

    func testMiniMaxQuietPlainAndJSONAssistantResponses() {
        for raw in [
            #"{"base_resp":{"status_code":0,"data":{"error":{},"code":"0"}},"text":"ok"}"#,
            #"{"base_resp":{"error":null,"status_code":"0"},"data":{"message":{"content":"ok"}}}"#,
            "  ok\n",
            #"{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"ok"}]}"#,
            #"{"choices":[{"message":{"role":"assistant","content":"ok"}}]}"#,
            #"{"type":"message","role":"assistant","content":[{"type":"text","text":"ok"}]}"#,
            #"{"data":{"message":{"role":"assistant","type":"message","content":"ok"}}}"#,
            #"{"data":{"content":[{"type":"text","text":"o"},{"type":"text","text":"k"}]}}"#,
        ] {
            let output = ChildProcessOutput(
                termination: .exited(code: 0), standardOutput: Data(raw.utf8), redactedStandardError: Data())
            XCTAssertEqual(WakeupCLI.reply(output, for: .miniMaxGeneral), .success("ok"))
        }
    }

    func testMiniMaxQuietNoJSONFallbackOnErrorsEmptyOrNonAssistant() {
        for raw in [
            "", " \n ", "{}", "[]", "null", #"{"error":{"code":4},"text":"ok"}"#,
            #"{"ok":false,"text":"ok"}"#, #"{"status":"FAILED","reply":"ok"}"#,
            #"{"base_resp":{"status_code":1004},"text":"ok"}"#, #"{"role":"user","content":"ok"}"#,
            #"{"content":[{"type":"text","text":" "}]}"#, #"{"data":{"error":"failure","text":"ok"}}"#,
            #"{"request":{"messages":[{"content":"ok"}]}}"#, #"{"broken""#,
        ] {
            let output = ChildProcessOutput(
                termination: .exited(code: 0), standardOutput: Data(raw.utf8), redactedStandardError: Data())
            if case .success = WakeupCLI.reply(output, for: .miniMaxGeneral) { XCTFail(raw) }
        }
        let output = ChildProcessOutput(
            termination: .exited(code: 2), standardOutput: Data("ok".utf8), redactedStandardError: Data())
        XCTAssertEqual(WakeupCLI.reply(output, for: .miniMaxGeneral), .failure(.nonzero))
    }

    func testWakeupDiagnosticSharesJournalRetentionAndContainsOnlyTypedFailure() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/diagnostic-wakeup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let event = WakeupDiagnostic(id: UUID(), timestamp: Date(), target: .antigravityClaudeGPT, failure: .timeout)
        await ProviderDiagnosticJournal(directory: root).record(.init(wakeup: event))
        let reopened = ProviderDiagnosticJournal(directory: root)
        let saved = await reopened.snapshot()
        XCTAssertEqual(saved.state, .ready)
        XCTAssertEqual(saved.events.first?.wakeup?.failure, .timeout)
        XCTAssertEqual(saved.events.first?.wakeup?.target, .antigravityClaudeGPT)
        let disk = try String(
            contentsOf: root.appendingPathComponent(ProviderDiagnosticJournal.fileName), encoding: .utf8)
        XCTAssertFalse(disk.contains("prompt"))
        XCTAssertFalse(disk.contains("stderr"))
        let aged = await reopened.snapshot(now: Date().addingTimeInterval(8 * 86400))
        XCTAssertTrue(aged.events.isEmpty)
    }

    func testProcessLaunchAuthorizationIsEnforcedBeforeSpawning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let client: any ChildProcessClient = OneShotChildProcessClient()
        let marker = root.appendingPathComponent("started")
        let request = ChildProcessRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/touch"), arguments: ["started"],
            environment: ["PATH": "/usr/bin:/bin"], standardInput: nil,
            limits: .init(timeout: .seconds(2), standardOutputByteLimit: 128,
                          standardErrorByteLimit: 128, lineLimit: 10), isolatedWorkingDirectory: root)
        let denied = await client.run(request, authorizedBy: { false })
        guard case .failure(let failure) = denied else { return XCTFail("Unapproved execution") }
        XCTAssertEqual(failure.code, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let permitted = await client.run(request, authorizedBy: { true })
        XCTAssertEqual(try permitted.get().termination, .exited(code: 0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        await client.shutdown()
    }

    func testIsolatedDeadlineKillsOwnedShellAndItsSleepChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = OneShotChildProcessClient()
        let request = ChildProcessRequest(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; /bin/sleep 4 & echo $! > child; wait"],
            environment: ["PATH": "/usr/bin:/bin"], standardInput: nil,
            limits: .init(
                timeout: .milliseconds(400), standardOutputByteLimit: 128, standardErrorByteLimit: 128, lineLimit: 10),
            isolatedWorkingDirectory: root)
        let start = ContinuousClock.now
        let result = await client.run(request)
        guard case .failure(let error) = result else { return XCTFail("Missing deadline") }
        XCTAssertEqual(error.code, .timedOut)
        let text = try String(contentsOf: root.appendingPathComponent("child"), encoding: .utf8)
        let child = try XCTUnwrap(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<40 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        let count = await client.activeProcessCountForTesting()
        XCTAssertEqual(count, 0)
    }
}
