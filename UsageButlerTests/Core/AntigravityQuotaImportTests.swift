import Foundation
import UsageButlerCore
import XCTest

final class AntigravityQuotaImportTests: XCTestCase {
    func testObservedEnvelopePreservesIndependentModelPoolsAndNormalizesResetTimes() throws {
        let importedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try AntigravityQuotaSnapshot.parse(sample, importedAt: importedAt)

        XCTAssertEqual(snapshot.importedAt, importedAt)
        XCTAssertEqual(snapshot.groups.map(\.name), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(snapshot.groups.map(\.id), snapshot.groups.map(\.name))
        XCTAssertEqual(snapshot.groups[0].buckets.map(\.window), [.weekly, .fiveHour])
        XCTAssertEqual(snapshot.groups[1].buckets.map(\.id), ["3p-weekly", "3p-5h"])
        XCTAssertEqual(snapshot.groups[0].buckets[0].remainingFraction, Decimal(string: "0.8568608165"))
        XCTAssertEqual(snapshot.groups[0].buckets[1].remainingFraction, 1)
        XCTAssertEqual(snapshot.groups[1].buckets[0].remainingFraction, 0)
        XCTAssertNil(snapshot.groups[1].buckets[1].remainingFraction)
        let utc = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-25T11:31:39Z"))
        XCTAssertEqual(snapshot.groups[0].buckets[0].resetAt, utc)
        let fractional = try XCTUnwrap(snapshot.groups[0].buckets[1].resetAt)
        XCTAssertEqual(fractional.timeIntervalSince(utc), 0.125, accuracy: 0.001)
        XCTAssertNil(snapshot.groups[1].buckets[0].resetAt)
        XCTAssertNil(snapshot.groups[1].buckets[1].resetAt)
    }

    func testStoredSnapshotDropsRawMetadataAndCanBeRestored() throws {
        let snapshot = try AntigravityQuotaSnapshot.parse(sample)
        let data = try JSONEncoder().encode(snapshot)
        let storedText = String(decoding: data, as: UTF8.self)

        XCTAssertFalse(storedText.contains("private-session"))
        XCTAssertFalse(storedText.contains("private-person"))
        XCTAssertFalse(storedText.contains("remote result"))
        XCTAssertEqual(try JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: data), snapshot)
    }

    func testRejectsModelTurnsAndOtherCommandsEvenWhenTheyReturnJSON() {
        for (old, new) in [
            ("\"SUCCESS\"", "\"ERROR\""),
            ("\"num_turns\": 0", "\"num_turns\": 1"),
            ("\"num_turns\": 0,", ""),
            ("\"usage\"", "\"quota\"")
        ] {
            assertRejects(sample.replacingOccurrences(of: old, with: new), as: .invalidOutput)
        }
    }

    func testRejectsMalformedOrOutOfRangeReadingsInsteadOfDisplayingZero() {
        for invalid in ["-0.01", "1.01"] {
            assertRejects(sample.replacingOccurrences(of: "0.8568608165", with: invalid), as: .invalidQuota)
        }
        assertRejects(sample.replacingOccurrences(of: "0.8568608165", with: "\"0.85\""), as: .invalidOutput)
        assertRejects(sample.replacingOccurrences(of: "2026-11-25T11:31:39Z", with: "soon"), as: .invalidQuota)
        assertRejects(sample.replacingOccurrences(of: "\"status\"", with: "\"omitted\""), as: .invalidOutput)
        assertRejects("not JSON", as: .invalidOutput)
    }

    func testRejectsDuplicatesAndSkipsUnsupportedWindows() throws {
        assertRejects(sample.replacingOccurrences(of: "3p-5h", with: "gemini-5h"), as: .invalidQuota)
        assertRejects(sample.replacingOccurrences(of: "Claude and GPT models", with: "gemini models"), as: .invalidQuota)
        assertRejects(sample.replacingOccurrences(of: "\"5h\"", with: "\"weekly\""), as: .invalidQuota)

        let weeklyOnly = try AntigravityQuotaSnapshot.parse(sample.replacingOccurrences(of: "\"5h\"", with: "\"monthly\""))
        XCTAssertEqual(weeklyOnly.groups.map { $0.buckets.map(\.window) }, [[.weekly], [.weekly]])
        assertRejects(
            sample.replacingOccurrences(of: "\"5h\"", with: "\"monthly\"")
                .replacingOccurrences(of: "\"weekly\"", with: "\"yearly\""),
            as: .invalidQuota
        )
    }

    func testBoundsPastedOutputBeforeDecoding() {
        assertRejects(String(repeating: "a", count: 128 * 1024 + 1), as: .tooLarge)
    }

    private func assertRejects(
        _ text: String, as error: AntigravityQuotaSnapshot.ImportError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try AntigravityQuotaSnapshot.parse(text), file: file, line: line) {
            XCTAssertEqual($0 as? AntigravityQuotaSnapshot.ImportError, error, file: file, line: line)
        }
    }

    private let sample = """
    {
      "status": "SUCCESS",
      "num_turns": 0,
      "session_id": "private-session",
      "identity": "private-person",
      "command": {
        "name": "usage",
        "data": {
          "description": "remote result",
          "groups": [
            {"name": "Gemini Models", "buckets": [
              {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.8568608165,
               "reset_time": "2026-11-25T11:31:39Z"},
              {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1,
               "reset_time": "2026-11-25T19:31:39.125+08:00"}
            ]},
            {"name": "Claude and GPT models", "buckets": [
              {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0, "reset_time": null},
              {"id": "3p-5h", "window": "5h", "remaining_fraction": null}
            ]}
          ]
        }
      }
    }
    """
}
