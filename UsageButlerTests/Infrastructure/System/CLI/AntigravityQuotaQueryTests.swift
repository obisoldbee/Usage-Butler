import XCTest
import UsageButlerCore
import UsageButlerDomain
@testable import UsageButlerInfrastructure

final class AntigravityQuotaQueryTests: XCTestCase {
    private actor FakeProcessClient: ChildProcessClient {
        private(set) var requests: [ChildProcessRequest] = []
        private var responses: [Result<ChildProcessOutput, ProviderFailure>]

        init(_ responses: [Result<ChildProcessOutput, ProviderFailure>]) {
            self.responses = responses
        }

        func run(_ request: ChildProcessRequest) async -> Result<ChildProcessOutput, ProviderFailure> {
            requests.append(request)
            return responses.removeFirst()
        }

        func shutdown() async {}
    }

    private let sample = """
        {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
            {"name":"Gemini Models","buckets":[
                {"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-11-25T11:31:39Z"}
            ]}
        ]}}}
        """

    func testRefreshRunsOnlyTheVersionProbeAndOneBoundedUsageRequest() async throws {
        let client = FakeProcessClient([success("1.5.16\n"), success(sample)])
        let query = makeQuery(client)

        let snapshot = try await query.refresh()
        XCTAssertEqual(snapshot.groups.first?.buckets.first?.remainingFraction, Decimal(0.5))
        XCTAssertEqual(snapshot.groups.first?.buckets.first?.window, .fiveHour)

        let requests = await client.requests
        XCTAssertEqual(requests.map(\.arguments), [
            ["--version"],
            ["--settings", #"{"disableSlashCommands":false}"#, "-p", "/usage", "--output-format", "json"]
        ])
        XCTAssertTrue(requests.allSatisfy {
            $0.executableURL.path == "/fixture/agy" && $0.standardInput == nil
        })
        let usage = try XCTUnwrap(requests.last)
        XCTAssertEqual(Set(usage.environment.keys), ["HOME", "LANG", "LC_CTYPE", "PATH"])
        XCTAssertEqual(usage.limits.timeout, .seconds(25))
        XCTAssertEqual(usage.limits.standardOutputByteLimit, 128 * 1024)
        XCTAssertGreaterThan(usage.limits.standardErrorByteLimit, 0)
    }

    func testUntrustedCLIIsNeverLaunched() async {
        let client = FakeProcessClient([])
        let query = makeQuery(client, trusted: false)

        await assertFailure(.untrustedCLI, query: query)
        let launches = await client.requests
        XCTAssertTrue(launches.isEmpty)
    }

    func testOldUnknownAndPrereleaseVersionsNeverSubmitSlashInput() async {
        for version in ["1.1.10", "1.1.11-beta.1", "2.0.0", "invalid"] {
            let client = FakeProcessClient([success(version)])
            let query = makeQuery(client)

            await assertFailure(.unsupportedVersion, query: query)
            let launches = await client.requests
            XCTAssertEqual(launches.map(\.arguments), [["--version"]])
        }
    }

    func testTimeoutDoesNotRetryTheQuery() async {
        let client = FakeProcessClient([
            success("1.1.11"),
            .failure(.init(code: .timedOut, retryClass: .backoff, userMessageKey: "test",
                           diagnosticCode: "test.process.timeout", recovery: .retry))
        ])
        let query = makeQuery(client)

        await assertFailure(.timedOut, query: query)
        let launches = await client.requests
        XCTAssertEqual(launches.count, 2)
    }

    func testNonQuotaModelResponseDoesNotBecomeASnapshot() async {
        let client = FakeProcessClient([
            success("1.5.16"),
            success(sample.replacingOccurrences(of: "\"num_turns\":0", with: "\"num_turns\":1"))
        ])
        let query = makeQuery(client)

        await assertFailure(.invalidQuota, query: query)
        let launches = await client.requests
        XCTAssertEqual(launches.count, 2)
    }

    private func makeQuery(_ client: FakeProcessClient, trusted: Bool = true) -> AntigravityQuotaQuery {
        AntigravityQuotaQuery(
            processClient: client,
            locate: { URL(fileURLWithPath: "/fixture/agy", isDirectory: false) },
            validateSignature: { _ in trusted },
            homeDirectoryURL: URL(fileURLWithPath: "/fixture/home", isDirectory: true)
        )
    }

    private func success(_ text: String) -> Result<ChildProcessOutput, ProviderFailure> {
        .success(ChildProcessOutput(termination: .exited(code: 0), standardOutput: Data(text.utf8),
                                    redactedStandardError: Data()))
    }

    private func assertFailure(_ expected: AntigravityQuotaQuery.QueryError, query: AntigravityQuotaQuery,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await query.refresh()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as AntigravityQuotaQuery.QueryError {
            XCTAssertEqual(failure, expected, file: file, line: line)
        } catch {
            XCTFail("Expected a typed Antigravity query error", file: file, line: line)
        }
    }
}
