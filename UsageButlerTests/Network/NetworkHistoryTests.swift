import Darwin
import Foundation
import XCTest
@testable import UsageButlerCore
import UsageButlerDomain
@testable import UsageButlerInfrastructure
@testable import UsageButlerUI

final class HistoryMinuteTests: XCTestCase {
    func testAllIntegerBoundariesRoundTripWithoutFloatingConversion() {
        for bytes: UInt64 in [0, 1, (1 << 53) - 1, (1 << 53) + 1, UInt64(Int64.max), UInt64(Int64.max) + 1, .max] {
            let value = HistoryMinute(upload: bytes, download: 0, durationNanoseconds: 1_000_000_000,
                firstMillisecond: -500, lastMillisecond: 500, quality: [.minuteBoundary])
            XCTAssertEqual(value.encoded.count, 56)
            XCTAssertEqual(HistoryMinute(encoded: value.encoded), value)
            XCTAssertEqual(value.totals.upload, bytes); XCTAssertEqual(value.totals.download, 0)
            XCTAssertEqual(value.totals.uploadObservedMicroseconds, 1_000_000)
        }
        XCTAssertNil(HistoryMinute(encoded: Data(repeating: 0, count: 55)))
    }
    func testDirectionOverflowDoesNotEraseOtherDirectionOrBecomeZero() {
        var a = HistoryMinute(upload: .max, download: 3, durationNanoseconds: 1_000_000_000, firstMillisecond: 0, lastMillisecond: 1000)
        a.merge(.init(upload: 1, download: 5, durationNanoseconds: 1_000_000_000, firstMillisecond: 1000, lastMillisecond: 2000))
        XCTAssertNil(a.totals.upload); XCTAssertEqual(a.totals.download, 8)
        XCTAssertTrue(a.quality.contains(.uploadOverflow)); XCTAssertFalse(a.quality.contains(.downloadOverflow))
        var total = HistoryTotals(); total.merge(a.totals)
        total.merge(HistoryMinute(upload: 10, download: 1, durationNanoseconds: 1_000_000_000,
            firstMillisecond: 2000, lastMillisecond: 3000).totals)
        XCTAssertNil(total.upload); XCTAssertEqual(total.download, 9)
    }
    func testUnknownPartialAndKnownZeroHaveDifferentCoverage() {
        var minute = HistoryMinute(upload: nil, download: 0, durationNanoseconds: 1_000_000_000, firstMillisecond: 0, lastMillisecond: 1000)
        XCTAssertNil(minute.totals.upload); XCTAssertEqual(minute.totals.download, 0)
        minute.merge(.init(upload: 0, download: 1, durationNanoseconds: 1_000_000_000, firstMillisecond: 1000, lastMillisecond: 2000))
        XCTAssertEqual(minute.totals.upload, 0); XCTAssertEqual(minute.uploadMicroseconds, 1_000_000)
        XCTAssertTrue(minute.quality.contains(.uploadGap)); XCTAssertEqual(minute.downloadMicroseconds, 2_000_000)
    }
    func testPeakIsNotAverageAndPartialMinuteIsNotFullCoverage() {
        var minute = HistoryMinute(upload: 100_000, download: 1, durationNanoseconds: 1_000_000_000, firstMillisecond: 0, lastMillisecond: 1000)
        for index in 1..<59 {
            minute.merge(.init(upload: 0, download: 1, durationNanoseconds: 1_000_000_000,
                firstMillisecond: Int32(index * 1000), lastMillisecond: Int32((index + 1) * 1000)))
        }
        XCTAssertEqual(minute.peakUpload, 100_000); XCTAssertEqual(minute.uploadMicroseconds, 59_000_000)
        XCTAssertNotEqual(minute.peakUpload, Double(minute.upload) / 59)
    }
    func testRetentionAgeDoesNotInventPowerOffTimeOrUseWallClock() {
        var clock = HistoryRetentionClock()
        clock.advance(.init(boot: "a", continuousNanoseconds: 1_000_000_000))
        clock.advance(.init(boot: "a", continuousNanoseconds: 101_000_000_000))
        XCTAssertEqual(clock.ageSeconds, 100)
        clock.advance(.init(boot: "b", continuousNanoseconds: 900_000_000_000))
        XCTAssertEqual(clock.ageSeconds, 100); XCTAssertTrue(clock.conservative)
        clock.advance(.init(boot: "b", continuousNanoseconds: 905_000_000_000))
        XCTAssertEqual(clock.ageSeconds, 105)
        clock.advance(.init(boot: "b", continuousNanoseconds: 1))
        XCTAssertEqual(clock.ageSeconds, 105)
    }
    func testActivityThresholdGapBelowRateAndRuleEvidence() {
        var activity = HistoryActivityAccumulator()
        let rule = HistoryUploadRule(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for second in 1...4 { activity.accept(app: 1, segment: 1, upload: 1024, end: start.addingTimeInterval(Double(second)), seconds: 1, rule: rule) }
        XCTAssertTrue(activity.drainChanges().isEmpty)
        activity.accept(app: 1, segment: 1, upload: nil, end: start.addingTimeInterval(5), seconds: 1, rule: rule)
        activity.accept(app: 1, segment: 1, upload: 1_048_576, end: start.addingTimeInterval(6), seconds: 1, rule: rule)
        let large = activity.drainChanges(); XCTAssertEqual(large.count, 1); XCTAssertEqual(large.first?.kind, "large")
        XCTAssertEqual(large.first?.start, start.addingTimeInterval(5)); XCTAssertEqual(large.first?.rule, rule)
        activity.assign(large[0].key, id: 12)
        activity.accept(app: 1, segment: 1, upload: 0, end: start.addingTimeInterval(7), seconds: 1, rule: rule)
        let closed = activity.drainChanges(); XCTAssertEqual(closed.first?.reason, "observed-zero")
        XCTAssertEqual(closed.first?.databaseID, 12)
    }
}

private func assertHistoryExportPeaks(_ result: HistoryQueryResult, upload: Double?, download: Double?,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
    let data = try NetworkHistoryExport.encode(result, now: result.range.end)
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
    let sections = [("applications", result.applications.map(\.totals)),
                    ("curve", result.curve.map(\.totals)), ("utcDays", result.days.map(\.totals))]
    for (section, sourceTotals) in sections {
        let rows = try XCTUnwrap(root[section] as? [[String: Any]], file: file, line: line)
        XCTAssertEqual(rows.count, 1, section, file: file, line: line)
        let row = try XCTUnwrap(rows.first, file: file, line: line)
        let totals = try XCTUnwrap(row["totals"] as? [String: Any], file: file, line: line)
        let source = try XCTUnwrap(sourceTotals.first, file: file, line: line)
        for (direction, expected, bytes, samples) in [("Upload", upload, source.upload, source.uploadSamples),
                                                     ("Download", download, source.download, source.downloadSamples)] {
            let peak = try XCTUnwrap(totals["sampledPeak\(direction)BytesPerSecond"], file: file, line: line)
            let message = "\(section).\(direction)"
            if let expected {
                let number = try XCTUnwrap(peak as? NSNumber, message, file: file, line: line)
                XCTAssertEqual(number.doubleValue.bitPattern, expected.bitPattern, message, file: file, line: line)
            } else {
                XCTAssertTrue(peak is NSNull, message, file: file, line: line)
            }
            let prefix = direction.lowercased()
            XCTAssertEqual(totals["\(prefix)Samples"] as? String, String(samples), message, file: file, line: line)
            if let bytes {
                XCTAssertEqual(totals["\(prefix)Bytes"] as? String, String(bytes), message, file: file, line: line)
            } else {
                XCTAssertTrue(totals["\(prefix)Bytes"] is NSNull, message, file: file, line: line)
            }
        }
    }
}

final class NetworkHistoryExportTests: XCTestCase {
    private func result(_ totals: HistoryTotals) -> HistoryQueryResult {
        let start = Date(timeIntervalSince1970: 1_699_920_000), end = start.addingTimeInterval(60)
        return .init(range: .init(start: start, end: end),
            applications: [.init(id: 1, identity: .init(key: "synthetic", name: "Synthetic", evidence: .executable), totals: totals)],
            totalApplications: 1, page: 0,
            curve: [.init(id: 0, start: start, end: end, totals: totals, segments: 1)],
            days: [.init(day: start, totals: totals)], events: [], coverage: .init())
    }
    func testEachDirectionExportsUnknownZeroAndFractionalPositiveInEverySummary() throws {
        for upload: UInt64? in [nil, 0, 1] {
            for download: UInt64? in [nil, 0, 7] {
                let totals = HistoryMinute(upload: upload, download: download, durationNanoseconds: 3_000_000_000,
                    firstMillisecond: 0, lastMillisecond: 3000).totals
                XCTAssertEqual(totals.uploadSamples, upload == nil ? 0 : 1)
                XCTAssertEqual(totals.downloadSamples, download == nil ? 0 : 1)
                try assertHistoryExportPeaks(result(totals), upload: upload.map { Double($0) / 3 },
                    download: download.map { Double($0) / 3 })
            }
        }
    }
    func testObservedPeakRemainsNumericWhenByteTotalOverflows() throws {
        var minute = HistoryMinute(upload: .max, download: 0, durationNanoseconds: 1_000_000_000,
            firstMillisecond: 0, lastMillisecond: 1000)
        minute.merge(.init(upload: 1, download: nil, durationNanoseconds: 1_000_000_000,
            firstMillisecond: 1000, lastMillisecond: 2000))
        XCTAssertNil(minute.totals.upload); XCTAssertEqual(minute.totals.uploadSamples, 2)
        XCTAssertEqual(minute.totals.downloadSamples, 1)
        try assertHistoryExportPeaks(result(minute.totals), upload: Double(UInt64.max), download: 0)
    }
}

private final class HistoryTestAge: @unchecked Sendable {
    private let lock = NSLock()
    private var sample = HistoryAgeSample(boot: "history-test", continuousNanoseconds: 1_000_000_000)
    func read() -> HistoryAgeSample { lock.lock(); defer { lock.unlock() }; return sample }
    func set(_ seconds: UInt64, boot: String = "history-test") {
        lock.lock(); defer { lock.unlock() }; sample = .init(boot: boot, continuousNanoseconds: seconds * 1_000_000_000)
    }
}

@MainActor
final class NetworkHistoryStoreTests: XCTestCase {
    private let day: TimeInterval = 1_699_920_000 // UTC midnight, minute aligned.
    func testExactEditedThresholdOnlyAffectsFutureActivityAndPreservesRecordedRule() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        let old = HistoryUploadRule(largeBytes: 1_048_577, sustainedSeconds: 5.5, sustainedBytesPerSecond: 1_536)
        try await store.setUploadRule(old)
        try await store.accept(frame(1, at: day + 1, upload: old.largeBytes)); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60))
        let before = try await query.query(range: range)
        let first = try XCTUnwrap(before.events.first); XCTAssertEqual(first.rule, old)
        var fields = HistoryUploadRuleFields(old); fields.sustainedSeconds = "6.25"
        let edited = try XCTUnwrap(fields.parsedRule); XCTAssertEqual(edited.largeBytes, old.largeBytes)
        try await store.setUploadRule(edited)
        try await store.accept(frame(2, at: day + 2, upload: 1_048_576)); try await store.flush()
        let below = try await query.query(range: range); XCTAssertEqual(below.events.count, 1)
        try await store.accept(frame(3, at: day + 3, upload: 1)); try await store.flush()
        let next = try await query.query(range: range)
        XCTAssertEqual(next.events.count, 2)
        let retained = try XCTUnwrap(next.events.first { $0.id == first.id })
        XCTAssertEqual(retained.rule, old); XCTAssertEqual(retained.bytes, first.bytes)
        XCTAssertEqual(retained.endReason, "rule-changed")
        XCTAssertEqual(next.events.first { $0.id != first.id }?.rule, edited)
        fields.largeMiB = "1.5"; let changedMiB = try XCTUnwrap(fields.parsedRule)
        try await store.setUploadRule(changedMiB)
        try await store.accept(frame(4, at: day + 4, upload: 1_572_863)); try await store.flush()
        let belowNew = try await query.query(range: range); XCTAssertEqual(belowNew.events.count, 2)
        try await store.accept(frame(5, at: day + 5, upload: 1)); try await store.flush()
        let final = try await query.query(range: range)
        XCTAssertEqual(final.events.count, 3)
        XCTAssertEqual(final.events.first { $0.rule == changedMiB }?.bytes, 1_572_864)
        XCTAssertEqual(final.events.first { $0.id == first.id }?.rule, old)
        try await store.close()
    }
    private func directory() throws -> URL {
        // XCTest's working directory may be /tmp. Keep generated databases in
        // this source worktree instead of depending on a process-global path.
        let result = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/background-history-0.5.0/test-databases/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return result
    }
    #if DEBUG
    func testSystemTmpAliasRejectsOldFoundationPathAndOpensCanonicalHistory() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("UsageButler-HistoryAliasTests-" + UUID().uuidString, isDirectory: true)
        let contents = root.appendingPathComponent("Validation.app/Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let info = ["CFBundleIdentifier": "io.github.obisoldbee.UsageButler.Validation.TmpAliasTest",
                    "CFBundlePackageType": "APPL", "CFBundleExecutable": "Validation"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: contents.deletingLastPathComponent()))
        let oldDirectory = bundle.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("HistoryValidationData", isDirectory: true)
        let data = try BackgroundNetworkLocation.directory(bundle: bundle)
        XCTAssertTrue(oldDirectory.path.hasPrefix("/tmp/"))
        XCTAssertTrue(data.path.hasPrefix("/private/tmp/"))
        let store = try NetworkHistoryStore(directory: data)
        try await store.close()
        // Reproduce the rejected old route against the exact same SQLite file.
        XCTAssertThrowsError(try HistoryDatabase(path: oldDirectory.appendingPathComponent("history-v1.sqlite"), readOnly: true)) {
            XCTAssertEqual($0 as? NetworkHistoryError, .sqlite(14))
        }
    }
    func testValidationBundleAliasKeepsDataAtCanonicalParentAndRejectsDataSymlink() async throws {
        let root = try directory(), fm = FileManager.default
        let parent = root.appendingPathComponent("actual", isDirectory: true)
        let bundleURL = parent.appendingPathComponent("Validation.app", isDirectory: true)
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "io.github.obisoldbee.UsageButler.Validation.AliasTest",
                    "CFBundlePackageType": "APPL", "CFBundleExecutable": "Validation"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: parent)
        let bundle = try XCTUnwrap(Bundle(url: alias.appendingPathComponent("Validation.app")))
        let data = try BackgroundNetworkLocation.directory(bundle: bundle)
        XCTAssertEqual(data.path, parent.resolvingSymlinksInPath().appendingPathComponent("HistoryValidationData").path)
        let store = try NetworkHistoryStore(directory: data)
        try await store.close()
        try fm.removeItem(at: data)
        let otherData = root.appendingPathComponent("other-data", isDirectory: true)
        try fm.createDirectory(at: otherData, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: data, withDestinationURL: otherData)
        XCTAssertEqual(try BackgroundNetworkLocation.directory(bundle: bundle).path, data.path)
        XCTAssertThrowsError(try NetworkHistoryStore(directory: data)) {
            XCTAssertEqual($0 as? NetworkHistoryError, .unsafePath)
        }
    }
    #endif
    private func frame(_ sequence: UInt64, at: TimeInterval, upload: UInt64?, download: UInt64? = 0,
                       session: String = "source-a", name: String = "Synthetic", key: String = "synthetic",
                       duration: UInt64 = 1_000_000_000, start: TimeInterval? = nil) -> ProcessNetworkSettlement {
        .init(session: session, sequence: sequence,
            start: .init(timeIntervalSince1970: start ?? at - Double(duration) / 1e9), end: .init(timeIntervalSince1970: at),
            monotonicEnd: sequence * 1_000_000_000, durationNanoseconds: duration, complete: true, lostFrames: 0,
            applications: [.init(identity: .init(key: key, name: name, evidence: .executable),
                                 upload: upload, download: download, uploadIssue: nil, downloadIssue: nil)])
    }
    func testActualSQLiteFullRollsBackAndReaderPreservesCommittedPrefix() async throws {
        let store = try NetworkHistoryStore(directory: directory(), configuration: .init(pageLimit: 32))
        var rejected = false
        for sequence in 1...200 {
            do { try await store.accept(frame(UInt64(sequence), at: day + Double(sequence), upload: 3, key: String(repeating: "k", count: 1000) + "-\(sequence)")); try await store.flush() }
            catch { XCTAssertEqual(error as? NetworkHistoryError, .sqlite(13)); rejected = true; break }
        }
        XCTAssertTrue(rejected)
        let coverage = await store.coverage(); XCTAssertEqual(coverage.issue, "history.sqlite.13")
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        let integrity = try read.statement("PRAGMA quick_check"); XCTAssertTrue(try integrity.next()); XCTAssertEqual(integrity.text(0), "ok")
        XCTAssertGreaterThan(try read.scalar("SELECT count(*) FROM buckets"), 0); read.close()
        do { try await store.close(); XCTFail("failed close must not claim flush") } catch {}
    }
    func testPinnedReaderCannotGrowWALPastPrecommitBudget() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        let reader = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        try reader.execute("BEGIN"); _ = try reader.scalar("SELECT count(*) FROM buckets")
        var failed = false, maximumWAL: Int64 = 0
        for sequence in 1...32 {
            let end = day + Double(sequence)
            let apps = (0..<256).map { id in
                ProcessNetworkSettlement.Application(identity: .init(key: "a-\(id)", name: String(repeating: "x", count: 900) + "-\(sequence)-\(id)", evidence: .executable), upload: 1, download: 0, uploadIssue: nil, downloadIssue: nil)
            }
            do {
                try await store.accept(.init(session: "wal-pressure", sequence: UInt64(sequence), start: .init(timeIntervalSince1970: end-1), end: .init(timeIntervalSince1970: end), monotonicEnd: UInt64(sequence)*1_000_000_000, durationNanoseconds: 1_000_000_000, complete: true, lostFrames: 0, applications: apps))
                try await store.flush()
            } catch { XCTAssertEqual(error as? NetworkHistoryError, .capacity); failed = true }
            maximumWAL = max(maximumWAL, (await store.coverage()).walBytes)
            if failed { break }
        }
        XCTAssertTrue(failed); XCTAssertGreaterThan(maximumWAL, 8*1_048_576); XCTAssertLessThanOrEqual(maximumWAL, 16*1_048_576)
        try reader.execute("ROLLBACK"); reader.close()
        do { try await store.close(); XCTFail("capacity failure remains visible") } catch {}
    }
    func testExpiredIdentityCatalogueIsReclaimedAcrossManySessions() async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), configuration: .init(catalogueLimit: 3, retentionDays: 14), clock: age.read)
        for i in 0..<8 {
            age.set(UInt64(i*15*86400 + 1))
            try await store.accept(frame(1, at: day + Double(i*15*86400+1), upload: 7, session: "source-\(i)", key: "application-\(i)"))
            try await store.flush()
        }
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM applications"), 1)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM sessions"), 1)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM segments WHERE age<0"), 0)
        read.close(); try await store.close()
    }
    func testExactCommitReplayRestartAndSecondWriterRefusal() async throws {
        let directory = try directory(), age = HistoryTestAge()
        let store = try NetworkHistoryStore(directory: directory, clock: age.read)
        XCTAssertThrowsError(try NetworkHistoryStore(directory: directory)) { XCTAssertEqual($0 as? NetworkHistoryError, .alreadyRunning) }
        let first = frame(1, at: day + 1, upload: (1 << 53) + 1, download: 0)
        try await store.accept(first); try await store.accept(first)
        try await store.accept(frame(2, at: day + 2, upload: 2, download: nil)); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 3600))
        let result = try await query.query(range: range)
        XCTAssertEqual(result.applications.first?.totals.upload, (1 << 53) + 3)
        XCTAssertEqual(result.applications.first?.totals.download, 0)
        XCTAssertEqual(result.applications.first?.totals.uploadSamples, 2)
        XCTAssertEqual(result.applications.first?.totals.downloadSamples, 1)
        try await store.close()
        let reopened = try NetworkHistoryStore(directory: directory, clock: age.read)
        try await reopened.accept(first); try await reopened.flush()
        let again = try await query.query(range: range)
        XCTAssertEqual(again.applications, result.applications)
        XCTAssertFalse(again.coverage.recoveredUncleanSession)
        try await reopened.close()
    }
    func testQueryUsesOnlyCommittedTransactionAndImmutableIdentity() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 3600))
        try await store.accept(frame(1, at: day + 1, upload: 1))
        let before = try await query.query(range: range); XCTAssertTrue(before.applications.isEmpty)
        try await store.accept(frame(2, at: day + 2, upload: 2, name: "Renamed")); try await store.flush()
        let result = try await query.query(range: range)
        XCTAssertEqual(result.applications.first?.identity.name, "Renamed")
        XCTAssertEqual(result.applications.first?.identitySnapshotCount, 2)
        XCTAssertEqual(result.applications.first?.totals.upload, 3)
        XCTAssertEqual(result.applications.count, 1)
        let raw = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertEqual(try raw.scalar("SELECT count(*) FROM applications"), 2); raw.close()
        try await store.close()
    }
    func testIdentityReturnUsesLastObservationInsideRangeAcrossSessionsAndHours() async throws {
        let dir = try directory(), store = try NetworkHistoryStore(directory: dir)
        try await store.accept(frame(1, at: day + 1, upload: 11, name: "A"))
        try await store.accept(frame(2, at: day + 3601, upload: 13, name: "B"))
        try await store.close()
        let reopened = try NetworkHistoryStore(directory: dir)
        try await reopened.accept(frame(1, at: day + 7201, upload: 17, session: "source-b", name: "A"))
        try await reopened.flush()
        let query = NetworkHistoryQuery(databaseURL: reopened.databaseURL)
        let all = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 10800)))
        XCTAssertEqual(all.applications.first?.identity.name, "A")
        XCTAssertEqual(all.applications.first?.totals.upload, 41)
        XCTAssertEqual(all.applications.first?.identitySnapshotCount, 2)
        let middle = try await query.query(range: .init(start: .init(timeIntervalSince1970: day + 3600), end: .init(timeIntervalSince1970: day + 7200)))
        XCTAssertEqual(middle.applications.first?.identity.name, "B")
        XCTAssertEqual(middle.applications.first?.totals.upload, 13)
        let raw = try HistoryDatabase(path: reopened.databaseURL, readOnly: true)
        XCTAssertEqual(try raw.scalar("SELECT count(*) FROM applications"), 2)
        raw.close(); try await reopened.close()
    }
    func testIdentityReturnWithinMinuteAndAfterWallClockRollback() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        try await store.accept(frame(1, at: day + 10, upload: 11, name: "A"))
        try await store.accept(frame(2, at: day + 20, upload: 13, name: "B"))
        try await store.accept(frame(3, at: day + 5, upload: 17, name: "A"))
        try await store.flush()
        let result = try await NetworkHistoryQuery(databaseURL: store.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(result.applications.first?.identity.name, "A")
        XCTAssertEqual(result.applications.first?.totals.upload, 41)
        try await store.close()
    }
    func testLegacyReadOnlyDoesNotMigrateAndMigrationDoesNotInventOrder() async throws {
        let dir = try directory(), store = try NetworkHistoryStore(directory: dir)
        try await store.accept(frame(1, at: day + 1, upload: 11, name: "A"))
        try await store.accept(frame(2, at: day + 61, upload: 13, name: "B"))
        try await store.accept(frame(3, at: day + 121, upload: 17, name: "A"))
        try await store.close()
        let legacy = try HistoryDatabase(path: store.databaseURL)
        try legacy.execute("ALTER TABLE buckets DROP COLUMN last_observation; ALTER TABLE hours DROP COLUMN last_observation; DELETE FROM metadata WHERE key='observation-order'; PRAGMA user_version=1;")
        let payloads = try legacy.statement("SELECT hex(payload) FROM buckets ORDER BY segment,app,minute")
        var original: [String] = []
        while try payloads.next() { original.append(payloads.text(0)) }
        try legacy.checkpoint(); legacy.close()
        let before = try Data(contentsOf: store.databaseURL)
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 180))
        let old = try await query.query(range: range)
        XCTAssertEqual(old.applications.first?.identityOrder, .legacyUnverified)
        XCTAssertEqual(old.applications.first?.totals.upload, 41)
        XCTAssertEqual(try Data(contentsOf: store.databaseURL), before)
        let migrated = try NetworkHistoryStore(directory: dir)
        let unchanged = try await query.query(range: range)
        XCTAssertEqual(unchanged.applications.first?.identityOrder, .legacyUnverified)
        let check = try HistoryDatabase(path: migrated.databaseURL, readOnly: true)
        XCTAssertEqual(try check.scalar("PRAGMA user_version"), 2)
        XCTAssertEqual(try check.scalar("SELECT count(*) FROM buckets WHERE last_observation IS NOT NULL"), 0)
        let after = try check.statement("SELECT hex(payload) FROM buckets ORDER BY segment,app,minute")
        var preserved: [String] = []
        while try after.next() { preserved.append(after.text(0)) }
        XCTAssertEqual(preserved, original); check.close()
        try await migrated.accept(frame(1, at: day + 61, upload: 19, session: "new-source", name: "C"))
        try await migrated.flush()
        let new = try await query.query(range: range)
        XCTAssertEqual(new.applications.first?.identity.name, "C")
        XCTAssertEqual(new.applications.first?.identityOrder, .observed)
        XCTAssertEqual(new.applications.first?.totals.upload, 60)
        let oldOnly = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(oldOnly.applications.first?.identityOrder, .legacyUnverified)
        try await migrated.close()
    }
    func testPartialHourEdgesAndCurveDoNotDoubleCount() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        for sequence in 1...125 {
            try await store.accept(frame(UInt64(sequence), at: day + Double(sequence * 60), upload: UInt64(sequence)))
        }
        try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day + 3 * 60), end: .init(timeIntervalSince1970: day + 123 * 60))
        let result = try await query.query(range: range)
        XCTAssertEqual(result.applications.first?.totals.upload, UInt64((3..<123).reduce(0, +)))
        let detail = try await query.query(range: range, applicationID: result.applications[0].id)
        XCTAssertEqual(detail.curve.count, 120)
        XCTAssertEqual(detail.curve.compactMap { $0.totals.upload }.reduce(0, +), result.applications.first?.totals.upload)
        try await store.close()
    }
    func testWallJumpDoesNotChargeAnIntervalAndDoesNotDeleteNotExpiredData() async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), configuration: .init(retentionDays: 14), clock: age.read)
        try await store.accept(frame(1, at: day + 1, upload: 10)); try await store.flush()
        age.set(2)
        try await store.accept(frame(2, at: day + 30 * 86_400, upload: 900, start: day + 1)); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let old = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(old.applications.first?.totals.upload, 10)
        let new = try await query.query(range: .init(start: .init(timeIntervalSince1970: day + 30 * 86_400), end: .init(timeIntervalSince1970: day + 30 * 86_400 + 60)))
        XCTAssertNil(new.applications.first?.totals.upload)
        XCTAssertTrue(new.applications.first?.totals.quality.contains(.clockChanged) == true)
        try await store.close()
    }
    func testRetentionUsesContinuousAgeAndReportsTrimmed() async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), configuration: .init(retentionDays: 14), clock: age.read)
        try await store.accept(frame(1, at: day + 1, upload: 10)); try await store.flush()
        age.set(15 * 86_400)
        try await store.accept(frame(1, at: day + 15 * 86_400 + 1, upload: 20, session: "source-b")); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let old = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertTrue(old.applications.isEmpty); XCTAssertTrue(old.coverage.retentionTrimmed)
        try await store.close()
    }
    func testRetentionSliceIsBoundedAndTombstoneSurvivesReopen() async throws {
        let dir = try directory(), age = HistoryTestAge(), original = try NetworkHistoryStore(directory: dir, configuration: .init(retentionDays: 14), clock: age.read)
        for n in 1...3 { try await original.accept(frame(UInt64(n), at: day + Double(n), upload: 7, key: "app-\(n)")) }
        try await original.close()
        let fixture = try HistoryDatabase(path: original.databaseURL)
        try fixture.execute("""
        CREATE TEMP TABLE seed AS SELECT payload FROM buckets LIMIT 1;
        DELETE FROM buckets;
        WITH RECURSIVE n(v) AS (VALUES(0) UNION ALL SELECT v+1 FROM n WHERE v<2399)
        INSERT INTO buckets SELECT 1,1+v/800,v%800,(SELECT payload FROM seed),1 FROM n;
        """)
        try fixture.checkpoint(); fixture.close()
        age.set(15 * 86_400)
        let store = try NetworkHistoryStore(directory: dir, configuration: .init(retentionDays: 14), clock: age.read)
        try await store.accept(frame(1, at: day + 15*86400 + 1, upload: 19, session: "new", key: "new"))
        try await store.flush()
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM buckets WHERE segment=1"), 2400 - 2048)
        XCTAssertTrue(try HistorySchema.metadata(read).retiredSegments?.contains(1) == true)
        read.close()
        let expired = try await NetworkHistoryQuery(databaseURL: store.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 86400)))
        XCTAssertTrue(expired.applications.isEmpty)
        try await store.close()
        let reopened = try NetworkHistoryStore(directory: dir, configuration: .init(retentionDays: 14), clock: age.read)
        try await reopened.maintain()
        let after = try HistoryDatabase(path: reopened.databaseURL, readOnly: true)
        XCTAssertEqual(try after.scalar("SELECT count(*) FROM segments WHERE age<0"), 0)
        XCTAssertEqual(try after.scalar("SELECT count(*) FROM applications"), 1)
        after.close(); try await reopened.close()
    }
    func testExpiredCatalogueSlotsAreReclaimedBeforeAdmittingNewIdentity() async throws {
        let dir = try directory(), age = HistoryTestAge()
        let original = try NetworkHistoryStore(directory: dir, configuration: .init(catalogueLimit: 4, retentionDays: 14), clock: age.read)
        for n in 1...4 { try await original.accept(frame(UInt64(n), at: day + Double(n), upload: 7, key: "app-\(n)")) }
        try await original.close()
        let fixture = try HistoryDatabase(path: original.databaseURL)
        try fixture.execute("""
        CREATE TEMP TABLE seed AS SELECT payload FROM buckets LIMIT 1;
        DELETE FROM buckets;
        WITH RECURSIVE n(v) AS (VALUES(0) UNION ALL SELECT v+1 FROM n WHERE v<3999)
        INSERT INTO buckets SELECT 1,1+v/1000,v%1000,(SELECT payload FROM seed),1 FROM n;
        """)
        try fixture.checkpoint(); fixture.close(); age.set(15*86400)
        let store = try NetworkHistoryStore(directory: dir, configuration: .init(catalogueLimit: 4, retentionDays: 14), clock: age.read)
        try await store.accept(frame(1, at: day + 15*86400 + 1, upload: 19, session: "new", key: "new"))
        try await store.flush()
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertLessThanOrEqual(try read.scalar("SELECT count(*) FROM applications"), 4)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM buckets WHERE segment=1"), 1952)
        read.close()
        let result = try await NetworkHistoryQuery(databaseURL: store.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day + 15*86400), end: .init(timeIntervalSince1970: day + 15*86400 + 60)))
        XCTAssertEqual(result.applications.first?.totals.upload, 19)
        try await store.maintain(); let coverage = await store.coverage(); XCTAssertNil(coverage.issue)
        try await store.close()
    }
    func testRetirementPreservesLiveIdentityAndActivityAndDoesNotReuseRetiredSegmentID() async throws {
        let dir = try directory(), age = HistoryTestAge()
        let store = try NetworkHistoryStore(directory: dir, configuration: .init(catalogueLimit: 4, retentionDays: 14), clock: age.read)
        for n in 1...4 { try await store.accept(frame(UInt64(n), at: day + Double(n), upload: 7, key: "app-\(n)")) }
        try await store.flush(); age.set(13*86400)
        try await store.accept(frame(1, at: day + 13*86400 + 1, upload: 200_000_000, session: "retained", key: "app-1"))
        try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let liveRange = HistoryRange(start: .init(timeIntervalSince1970: day + 13*86400), end: .init(timeIntervalSince1970: day + 13*86400 + 60))
        let before = try await query.query(range: liveRange)
        let event = try XCTUnwrap(before.events.first)
        age.set(15*86400)
        try await store.accept(frame(1, at: day + 15*86400 + 1, upload: 19, session: "new", key: "new"))
        try await store.flush()
        let after = try await query.query(range: liveRange)
        XCTAssertEqual(after.applications.first?.totals, before.applications.first?.totals)
        XCTAssertEqual(after.events.first?.applicationID, event.applicationID)
        XCTAssertEqual(after.events.first?.name, event.name); XCTAssertEqual(after.events.first?.rule, event.rule)
        XCTAssertEqual(after.events.first?.bytes, event.bytes)
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertLessThanOrEqual(try read.scalar("SELECT count(*) FROM applications"), 4)
        XCTAssertLessThanOrEqual(try read.scalar("SELECT count(*) FROM sessions"), 4)
        read.close(); try await store.close()
    }
    func testSameSessionExpirationCannotReactivateAnOlderSegment() async throws {
        let dir = try directory(), age = HistoryTestAge(), store = try NetworkHistoryStore(directory: dir, configuration: .init(retentionDays: 14), clock: age.read)
        try await store.accept(frame(1, at: day + 1, upload: 11))
        try await store.accept(frame(2, at: day + 86401, upload: 13)); try await store.flush()
        age.set(15*86400)
        // Same session and same UTC day as the second expired segment.
        try await store.accept(frame(3, at: day + 86402, upload: 17)); try await store.flush()
        let result = try await NetworkHistoryQuery(databaseURL: store.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 2*86400)))
        XCTAssertEqual(result.applications.first?.totals.upload, 17)
        let read = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM segments WHERE age>=0"), 1)
        XCTAssertGreaterThan(try read.scalar("SELECT max(id) FROM segments"), 2)
        read.close(); try await store.close()
    }
    func testPrivateFilesAndSQLLookingIdentityAreData() async throws {
        let directory = try directory(), store = try NetworkHistoryStore(directory: directory)
        try await store.accept(frame(1, at: day + 1, upload: 1, key: "'; DROP TABLE buckets; --")); try await store.flush()
        for url in [directory, store.databaseURL] {
            let attr = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attr[.posixPermissions] as? NSNumber)?.intValue, url == directory ? 0o700 : 0o600)
        }
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(result.applications.first?.identity.key, "'; DROP TABLE buckets; --")
        try await store.close()
    }
    func testCapacityRollsBackAndReportsErrorInsteadOfLosingOlderCommittedData() async throws {
        let store = try NetworkHistoryStore(directory: directory(), configuration: .init(catalogueLimit: 1))
        try await store.accept(frame(1, at: day + 1, upload: 7)); try await store.flush()
        do { try await store.accept(frame(2, at: day + 2, upload: 8, name: "Second")); XCTFail("expected capacity") }
        catch { XCTAssertEqual(error as? NetworkHistoryError, .capacity) }
        let coverage = await store.coverage(); XCTAssertEqual(coverage.issue, "history.capacity")
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(result.applications.first?.totals.upload, 7)
        do { try await store.close() } catch { XCTAssertEqual(error as? NetworkHistoryError, .capacity) }
    }
    func testRejectsSymlinkAndUnsupportedSchemaWithoutReplacingData() async throws {
        let directory = try directory(), target = directory.appendingPathComponent("target")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("history-v1.sqlite"), withDestinationURL: target)
        XCTAssertThrowsError(try NetworkHistoryStore(directory: directory))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched")
        let other = try self.directory(), path = other.appendingPathComponent("history-v1.sqlite")
        let db = try HistoryDatabase(path: path); try db.execute("PRAGMA user_version=99"); db.close()
        XCTAssertThrowsError(try NetworkHistoryStore(directory: other)) { XCTAssertEqual($0 as? NetworkHistoryError, .unsupportedSchema) }
    }
    func testMalformedCheckpointIsCorruptionAndNeverReplayedAsZero() async throws {
        let directory = try directory(), store = try NetworkHistoryStore(directory: directory)
        try await store.accept(frame(1, at: day + 1, upload: 7)); try await store.close()
        let db = try HistoryDatabase(path: store.databaseURL)
        try db.execute("UPDATE sessions SET sequence='not-an-integer'"); db.close()
        let reopened = try NetworkHistoryStore(directory: directory)
        do { try await reopened.accept(frame(1, at: day + 1, upload: 7)); XCTFail("corrupt checkpoint must fail") }
        catch { XCTAssertEqual(error as? NetworkHistoryError, .corrupt) }
        do { try await reopened.close() } catch {}
    }
    func testCheckpointBusyIsSoftPressureAndRecoversAfterRealReaderReleases() throws {
        let directory = try directory(), path = directory.appendingPathComponent("read-contention.sqlite")
        let writer = try HistoryDatabase(path: path)
        try writer.execute("CREATE TABLE synthetic(id INTEGER PRIMARY KEY, value BLOB); INSERT INTO synthetic VALUES(1,zeroblob(4096))")
        let reader = try HistoryDatabase(path: path, readOnly: true)
        try reader.execute("BEGIN"); XCTAssertEqual(try reader.scalar("SELECT count(*) FROM synthetic"), 1)
        try writer.execute("INSERT INTO synthetic VALUES(2,zeroblob(4096))")
        XCTAssertFalse(try writer.checkpoint(allowBusy: true))
        try writer.execute("INSERT INTO synthetic VALUES(3,zeroblob(4096))")
        try reader.execute("ROLLBACK"); reader.close()
        XCTAssertTrue(try writer.checkpoint(allowBusy: true))
        XCTAssertEqual(try writer.scalar("SELECT count(*) FROM synthetic"), 3); writer.close()
    }
    func testTenThousandUnknownFrameIdentitiesDoNotExhaustApplicationCatalogue() async throws {
        let store = try NetworkHistoryStore(directory: directory(), configuration: .init(catalogueLimit: 4))
        for sequence in 1...10_000 {
            let known = frame(UInt64(sequence), at: day + Double(sequence), upload: 7)
            let unknown = ProcessNetworkSettlement.Application(identity: .init(key: "unknown-session-\(sequence)-91",
                name: "Unknown", evidence: .unknown), upload: nil, download: nil,
                uploadIssue: "members-changed", downloadIssue: "members-changed")
            try await store.accept(.init(session: known.session, sequence: known.sequence, start: known.start,
                end: known.end, monotonicEnd: known.monotonicEnd, durationNanoseconds: known.durationNanoseconds,
                complete: true, lostFrames: 0, applications: known.applications + [unknown]))
        }
        try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 10_020)))
        XCTAssertEqual(result.applications.count, 1); XCTAssertEqual(result.applications.first?.totals.upload, 70_000)
        XCTAssertEqual(result.coverage.unattributedSamples, 10_000)
        let db = try HistoryDatabase(path: store.databaseURL, readOnly: true)
        XCTAssertEqual(try db.scalar("SELECT count(*) FROM applications"), 1); db.close()
        let status = await store.coverage(); XCTAssertNil(status.issue); try await store.close()
    }
    func testEventCapacityNeverStopsBaseMinuteHistory() async throws {
        let store = try NetworkHistoryStore(directory: directory(), configuration: .init(eventLimit: 1))
        try await store.setUploadRule(.init(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024))
        try await store.accept(frame(1, at: day + 1, upload: 1_048_576))
        try await store.accept(frame(2, at: day + 2, upload: 0))
        try await store.accept(frame(3, at: day + 3, upload: 1_048_576)); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertTrue(result.coverage.eventsTruncated); XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.applications.first?.totals.upload, 2_097_152)
        let status = await store.coverage(); XCTAssertNil(status.issue); try await store.close()
    }
    func testMidnightActivityBoundaryPreservesNewEventAfterOldSegmentExpires() async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), configuration: .init(retentionDays: 14), clock: age.read)
        try await store.setUploadRule(.init(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024))
        try await store.accept(frame(1, at: day + 86_399, upload: 1_048_576))
        try await store.accept(frame(2, at: day + 86_400, upload: 1_048_576)); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        var result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day + 86_340), end: .init(timeIntervalSince1970: day + 86_460)))
        XCTAssertEqual(result.events.count, 2)
        XCTAssertTrue(result.events.contains { $0.endReason == "utc-day-boundary" })
        age.set(14 * 86_400 + 10)
        try await store.accept(frame(1, at: day + 15 * 86_400 + 1, upload: 1_048_576, session: "new-source")); try await store.flush()
        result = try await query.query(range: .init(start: .init(timeIntervalSince1970: day + 15 * 86_400), end: .init(timeIntervalSince1970: day + 15 * 86_400 + 60)))
        XCTAssertEqual(result.events.count, 1); XCTAssertEqual(result.events.first?.bytes, 1_048_576)
        try await store.close()
    }
    func testStableIdentityChangesKeepOneActivityAndOneExportAliasAndPagedTotals() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        try await store.setUploadRule(.init(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024))
        try await store.accept(frame(1, at: day + 1, upload: 600_000, name: "Old name"))
        try await store.accept(frame(2, at: day + 2, upload: 600_000, name: "New name")); try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60))
        let result = try await query.query(range: range)
        XCTAssertEqual(result.applications.count, 1); XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events[0].bytes, 1_200_000)
        XCTAssertEqual(result.events[0].applicationKey, result.applications[0].identity.key)
        XCTAssertNotEqual(result.events[0].applicationID, result.applications[0].id)
        let export = try NetworkHistoryExport.encode(result)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: export) as? [String: Any])
        let apps = try XCTUnwrap(decoded["applications"] as? [[String: Any]])
        let events = try XCTUnwrap(decoded["events"] as? [[String: Any]])
        XCTAssertEqual(apps[0]["alias"] as? String, events[0]["application"] as? String)
        XCTAssertFalse(String(decoding: export, as: UTF8.self).contains("Old name"))
        XCTAssertFalse(String(decoding: export, as: UTF8.self).contains("New name"))
        let selected = try await query.query(range: range, applicationID: result.applications[0].id)
        let secondPage = try await query.query(range: range, applicationID: result.applications[0].id, page: 1, context: selected.contract?.context)
        XCTAssertEqual(secondPage.applications[0].totals.upload, 1_200_000)
        XCTAssertTrue(secondPage.events.isEmpty)
        try await store.close()
    }
    func testIsolatedStoreQueryExportPreservesUnknownZeroAndPositivePeaksPerDirection() async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), clock: age.read)
        var samples: [(key: String, upload: UInt64?, download: UInt64?)] = []
        for upload: UInt64? in [nil, 0, 1] {
            for download: UInt64? in [nil, 0, 7] {
                samples.append(("synthetic-\(samples.count)", upload, download))
            }
        }
        for sequence in 1...2 {
            let baseline = sequence == 1
            let applications = samples.map { sample in
                ProcessNetworkSettlement.Application(identity: .init(key: sample.key, name: sample.key, evidence: .executable),
                    upload: baseline ? nil : sample.upload, download: baseline ? nil : sample.download,
                    uploadIssue: nil, downloadIssue: nil)
            }
            try await store.accept(.init(session: "export-peaks", sequence: UInt64(sequence),
                start: baseline ? nil : .init(timeIntervalSince1970: day + 11),
                end: .init(timeIntervalSince1970: day + (baseline ? 11 : 14)),
                monotonicEnd: baseline ? 1_000_000_000 : 4_000_000_000,
                durationNanoseconds: baseline ? 0 : 3_000_000_000, complete: true, lostFrames: 0, applications: applications))
        }
        try await store.flush()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60))
        for sample in samples {
            let result = try await query.query(range: range, applicationKey: sample.key)
            let totals = try XCTUnwrap(result.applications.first?.totals)
            XCTAssertEqual(totals.upload, sample.upload); XCTAssertEqual(totals.download, sample.download)
            XCTAssertEqual(totals.uploadSamples, sample.upload == nil ? 0 : 1)
            XCTAssertEqual(totals.downloadSamples, sample.download == nil ? 0 : 1)
            XCTAssertNil(result.coverage.issue)
            try assertHistoryExportPeaks(result, upload: sample.upload.map { Double($0) / 3 },
                download: sample.download.map { Double($0) / 3 })
        }
        try await store.close()
    }
    func testFrozenPagesContainEveryUnknownAndObservedZeroApplicationExactlyOnce() async throws {
        let uploads: [UInt64?] = Array(repeating: nil, count: 65) + Array(repeating: 0, count: 65)
        try await verifyFrozenPages(uploads: uploads, expectedIndices: Array(65..<130) + Array(0..<65))
    }
    func testFrozenPagesOrderExactPositiveBytesThenZeroThenUnknownWithStableIdentityTies() async throws {
        let uploads: [UInt64?] = Array(repeating: nil, count: 40) + Array(repeating: 0, count: 40)
            + Array(repeating: 17, count: 30) + Array(repeating: (1 << 53) + 1, count: 20)
        try await verifyFrozenPages(uploads: uploads,
            expectedIndices: Array(110..<130) + Array(80..<110) + Array(40..<80) + Array(0..<40))
    }
    private func verifyFrozenPages(uploads: [UInt64?], expectedIndices: [Int]) async throws {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), clock: age.read)
        func key(_ index: Int) -> String { String(format: "synthetic-%03d", index) }
        // Insert in the opposite order to stable keys; database IDs must not
        // determine ties, including after the representative identity changes.
        for sequence in 1...2 {
            let baseline = sequence == 1
            let applications = uploads.indices.reversed().map { index in
                ProcessNetworkSettlement.Application(identity: .init(key: key(index), name: key(index), evidence: .executable),
                    upload: baseline ? nil : uploads[index], download: baseline ? nil : 3, uploadIssue: nil, downloadIssue: nil)
            }
            try await store.accept(.init(session: "frozen-sort", sequence: UInt64(sequence),
                start: baseline ? nil : .init(timeIntervalSince1970: day + 11),
                end: .init(timeIntervalSince1970: day + Double(sequence + 10)), monotonicEnd: UInt64(sequence) * 1_000_000_000,
                durationNanoseconds: baseline ? 0 : 1_000_000_000, complete: true, lostFrames: 0, applications: applications))
        }
        try await store.accept(frame(3, at: day + 13, upload: 0, download: 0, session: "frozen-sort",
            name: "Renamed synthetic application", key: key(125)))
        try await store.close()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60))
        let expectedKeys = expectedIndices.map(key)
        for round in 0..<20 {
            var keys: [String] = [], context: HistoryQueryContext?
            for page in 0..<3 {
                let result = try await query.query(range: range, page: page, context: context)
                context = result.contract?.context
                XCTAssertEqual(result.totalApplications, 130); XCTAssertEqual(result.applications.count, page == 2 ? 2 : 64)
                for row in result.applications {
                    let index = try XCTUnwrap(Int(row.identity.key.suffix(3)))
                    XCTAssertEqual(row.totals.upload, uploads[index]); XCTAssertEqual(row.totals.download, 3)
                    XCTAssertEqual(row.totals.uploadSamples, uploads[index] == nil ? 0 : index == 125 ? 2 : 1)
                    if index == 125 {
                        XCTAssertEqual(row.identity.name, "Renamed synthetic application")
                        XCTAssertEqual(row.identitySnapshotCount, 2)
                    }
                }
                keys += result.applications.map(\.identity.key)
            }
            XCTAssertEqual(Set(keys).count, 130, "Round \(round): no duplicate or missing applications")
            XCTAssertEqual(keys, expectedKeys, "Round \(round): exact direction semantics and deterministic ties")
        }
    }
}


extension NetworkHistoryStoreTests {
    private func browsingStore(positive: Bool = true) async throws -> (UsageButlerInfrastructure.NetworkHistoryStore, UsageButlerInfrastructure.NetworkHistoryQuery, HistoryRange, HistoryTestAge) {
        let age = HistoryTestAge(), store = try NetworkHistoryStore(directory: directory(), configuration: .init(retentionDays: 14), clock: age.read)
        try await store.setUploadRule(.init(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024))
        for sequence in 1...2 {
            let applications: [ProcessNetworkSettlement.Application] = (0..<65).map { index in
                let identity = ProcessNetworkApplicationIdentity(key: String(format: "browse-%03d", index),
                    name: index == 64 ? "Exited Needle" : "Same Name", bundleID: "example.browse.\(index)",
                    installationPath: "/synthetic/apps/\(index)", evidence: .executable)
                let bytes: UInt64? = sequence == 1 ? nil : positive ? UInt64(1_048_576 + (64 - index) * 1_024) : 0
                return .init(identity: identity, upload: bytes, download: sequence == 1 ? nil : 0, uploadIssue: nil, downloadIssue: nil)
            }
            try await store.accept(.init(session: "browsing", sequence: UInt64(sequence),
                start: sequence == 1 ? nil : .init(timeIntervalSince1970: day + 11),
                end: .init(timeIntervalSince1970: day + Double(sequence + 10)),
                monotonicEnd: UInt64(sequence) * 1_000_000_000, durationNanoseconds: sequence == 1 ? 0 : 1_000_000_000,
                complete: true, lostFrames: 0, applications: applications))
        }
        try await store.flush()
        return (store, NetworkHistoryQuery(databaseURL: store.databaseURL),
            .init(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)), age)
    }
    private func expectChanged(_ query: UsageButlerInfrastructure.NetworkHistoryQuery, range: HistoryRange, context: HistoryQueryContext?, kind: String? = nil,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await query.query(range: range, page: 1, eventKind: kind, context: context); XCTFail("must invalidate, never mix pages", file: file, line: line) }
        catch { XCTAssertEqual(error as? HistoryQueryFailure, .changed, file: file, line: line) }
    }
    func testApplicationRankMoveInvalidatesBeforeReturningNextPage() async throws {
        let (store, query, range, _) = try await browsingStore()
        let first = try await query.query(range: range, eventKind: "sustained")
        XCTAssertEqual(first.applications.count, 64); XCTAssertEqual(first.contract?.totalEvents, 0)
        try await store.accept(frame(3, at: day + 13, upload: 2_097_152, session: "browsing", name: "Exited Needle", key: "browse-064")); try await store.flush()
        await expectChanged(query, range: range, context: first.contract?.context, kind: "sustained")
        let fresh = try await query.query(range: range, eventKind: "sustained")
        let tail = try await query.query(range: range, page: 1, eventKind: "sustained", context: fresh.contract?.context)
        let keys = (fresh.applications + tail.applications).map(\.identity.key)
        XCTAssertEqual(keys.first, "browse-064"); XCTAssertEqual(keys.count, 65); XCTAssertEqual(Set(keys).count, 65)
        XCTAssertNotEqual(fresh.contract?.context.id, first.contract?.context.id)
        try await store.close()
    }
    func testOngoingActivityLastMoveInvalidatesWithoutChangingApplicationOrderOrEventMembership() async throws {
        let (store, query, range, _) = try await browsingStore()
        let first = try await query.query(range: range)
        let tail = try await query.query(range: range, page: 1, context: first.contract?.context)
        let event = try XCTUnwrap(tail.events.first)
        try await store.accept(frame(3, at: day + 13, upload: 1, session: "browsing", name: event.name, key: event.applicationKey)); try await store.flush()
        await expectChanged(query, range: range, context: first.contract?.context)
        let fresh = try await query.query(range: range)
        let newTail = try await query.query(range: range, page: 1, context: fresh.contract?.context)
        XCTAssertEqual((fresh.applications + newTail.applications).map(\.identity.key), (first.applications + tail.applications).map(\.identity.key))
        XCTAssertEqual(Set((fresh.events + newTail.events).map(\.id)), Set((first.events + tail.events).map(\.id)))
        XCTAssertEqual(fresh.events.first?.id, event.id)
        XCTAssertGreaterThan(try XCTUnwrap(fresh.events.first?.end), event.end)
        try await store.close()
    }
    func testNewEventAndRetentionDeletionInvalidateExistingContext() async throws {
        for deletion in [false, true] {
            let (store, query, range, age) = try await browsingStore()
            let first = try await query.query(range: range)
            if deletion {
                age.set(15 * 86_400)
                try await store.accept(frame(1, at: day + 15 * 86_400 + 1, upload: 1, session: "retention-new", key: "outside"))
            } else {
                try await store.accept(frame(3, at: day + 13, upload: 0, session: "browsing", key: "browse-000"))
                try await store.accept(frame(4, at: day + 14, upload: 1_048_576, session: "browsing", key: "browse-000"))
            }
            try await store.flush()
            await expectChanged(query, range: range, context: first.contract?.context)
            let fresh = try await query.query(range: range)
            XCTAssertEqual(fresh.contract?.totalEvents, deletion ? 0 : 66)
            XCTAssertEqual(fresh.totalApplications, deletion ? 0 : 65)
            try await store.close()
        }
    }
    func testRepresentativeValueAndUnrelatedWritesDoNotInvalidateStableMembers() async throws {
        let (store, query, range, _) = try await browsingStore()
        let first = try await query.query(range: range)
        let initialTail = try await query.query(range: range, page: 1, context: first.contract?.context)
        let oldID = try XCTUnwrap(initialTail.applications.first?.id)
        // New representative and observed zero do not change app/event members or ordering.
        try await store.accept(frame(3, at: day + 13, upload: 0, session: "browsing", name: "Renamed Needle", key: "browse-064")); try await store.flush()
        let renamed = try await query.query(range: range, page: 1, context: first.contract?.context)
        XCTAssertEqual(renamed.contract?.context, first.contract?.context)
        XCTAssertEqual(renamed.applications.first?.identity.name, "Renamed Needle"); XCTAssertNotEqual(renamed.applications.first?.id, oldID)
        // A committed write outside the absolute range is not a global invalidation counter.
        try await store.accept(frame(4, at: day + 121, upload: 3, session: "browsing", key: "unrelated")); try await store.flush()
        let unrelated = try await query.query(range: range, page: 1, context: first.contract?.context)
        XCTAssertEqual(unrelated.contract?.context, first.contract?.context)
        XCTAssertEqual(unrelated.totalApplications, 65); XCTAssertEqual(unrelated.contract?.totalEvents, 65)
        try await store.close()
    }
    func testContextExpiryRestartScopeBindingAndReadOnlyReopen() async throws {
        let (store, _, range, _) = try await browsingStore(positive: false)
        let clock = HistoryTestAge(), query = NetworkHistoryQuery(databaseURL: store.databaseURL, now: { clock.read().continuousNanoseconds })
        let first = try await query.query(range: range); let context = try XCTUnwrap(first.contract?.context)
        XCTAssertLessThan(try JSONEncoder().encode(context).count, 512)
        try await store.close()
        // Closed writer: the same executor can still validate and read another page.
        let tail = try await query.query(range: range, page: 1, context: context)
        XCTAssertEqual(tail.applications.count, 1)
        for request in [HistoryQueryRequest(range: range, page: 1, eventKind: "large", context: context),
                        .init(range: range, page: 1, search: "Needle", context: context),
                        .init(range: range, applicationKey: "browse-064", page: 1, context: context)] {
            do { _ = try await query.query(request); XCTFail("scope cannot reuse prior context") }
            catch { XCTAssertEqual(error as? HistoryQueryFailure, .changed) }
        }
        clock.set(602)
        do { _ = try await query.query(range: range, page: 1, context: context); XCTFail("expired") }
        catch { XCTAssertEqual(error as? HistoryQueryFailure, .expired) }
        let restarted = NetworkHistoryQuery(databaseURL: store.databaseURL)
        do { _ = try await restarted.query(range: range, page: 1, context: context); XCTFail("executor generation") }
        catch { XCTAssertEqual(error as? HistoryQueryFailure, .expired) }
        let refreshed = try await restarted.query(range: range)
        XCTAssertEqual(refreshed.totalApplications, 65); XCTAssertNotEqual(refreshed.contract?.context.id, context.id)
    }
    func testSearchAcrossAllPagesAndStableKeyDetailWithPrivateExportScope() async throws {
        let (store, query, range, _) = try await browsingStore()
        try await store.close() // no running processes/source: these are historical apps
        let first = try await query.query(range: range)
        XCTAssertFalse(first.applications.contains { $0.identity.key == "browse-064" })
        for search in ["nEeDlE", "example.browse.64", "/synthetic/apps/64"] {
            let found = try await query.query(range: range, search: search)
            XCTAssertEqual(found.applications.map(\.identity.key), ["browse-064"])
            XCTAssertTrue(found.events.allSatisfy { $0.applicationKey == "browse-064" })
        }
        let sameNames = try await query.query(range: range, search: "Same Name")
        let event = try XCTUnwrap(sameNames.events.first)
        let detail = try await query.query(range: range, applicationKey: event.applicationKey, eventKind: "large", search: "Same Name")
        XCTAssertEqual(detail.applications.map(\.identity.key), [event.applicationKey])
        XCTAssertTrue(detail.events.allSatisfy { $0.applicationKey == event.applicationKey })
        let data = try NetworkHistoryExport.encode(detail), text = String(decoding: data, as: UTF8.self)
        for privateText in ["Same Name", "browse-", "/synthetic/", "example.browse"] { XCTAssertFalse(text.contains(privateText)) }
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let scope = try XCTUnwrap(root["queryScope"] as? [String: Any])
        XCTAssertEqual(scope["searchApplied"] as? Bool, true); XCTAssertEqual(scope["eventType"] as? String, "large")
        XCTAssertEqual(scope["applicationSelection"] as? String, "selected")
        XCTAssertEqual(scope["selectedApplicationAlias"] as? String, "app-1")
        XCTAssertEqual(scope["totalEvents"] as? Int, detail.contract?.totalEvents)
        XCTAssertTrue((scope["utcDays"] as? String)?.contains("independent of page and event type") == true)
        XCTAssertEqual(root["schemaVersion"] as? Int, 2)
        let missing = try await query.query(range: range, search: "No Such Application")
        XCTAssertEqual(missing.totalApplications, 0); XCTAssertEqual(missing.contract?.scope.search, "No Such Application")
        let cleared = try await query.query(range: range)
        XCTAssertEqual(cleared.range, range); XCTAssertEqual(cleared.totalApplications, 65)
    }
    func testTwoApplicationsWith65EventsAnd65ApplicationsWithNoEventsPageFilterAndExport() async throws {
        let store = try NetworkHistoryStore(directory: directory())
        try await store.setUploadRule(.init(largeBytes: 1_048_576, sustainedSeconds: 5, sustainedBytesPerSecond: 1024))
        for sequence in 1...130 {
            try await store.accept(frame(UInt64(sequence), at: day + Double(sequence), upload: sequence.isMultiple(of: 2) ? 0 : 1_048_576,
                key: sequence <= 128 ? "first" : "second"))
        }
        try await store.close()
        let query = NetworkHistoryQuery(databaseURL: store.databaseURL)
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 180))
        let first = try await query.query(range: range)
        XCTAssertEqual(first.totalApplications, 2); XCTAssertEqual(first.contract?.totalEvents, 65)
        let second = try await query.query(range: range, page: 1, context: first.contract?.context)
        XCTAssertEqual(second.totalApplications, 2); XCTAssertTrue(second.applications.isEmpty); XCTAssertEqual(second.events.count, 1)
        let back = try await query.query(range: range, context: first.contract?.context)
        XCTAssertEqual(back.applications, first.applications); XCTAssertEqual(back.events, first.events)
        let filtered = try await query.query(range: range, eventKind: "sustained")
        XCTAssertEqual(filtered.totalApplications, 2); XCTAssertEqual(filtered.contract?.totalEvents, 0)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: NetworkHistoryExport.encode(second)) as? [String: Any])
        let scope = try XCTUnwrap(root["queryScope"] as? [String: Any])
        XCTAssertEqual(scope["returnedApplications"] as? Int, 0); XCTAssertEqual(scope["returnedEvents"] as? Int, 1)
        XCTAssertEqual(scope["totalEvents"] as? Int, 65); XCTAssertEqual(root["totalApplications"] as? Int, 2)
        XCTAssertFalse(second.days.isEmpty)
        let (noEventsStore, noEventsQuery, noEventsRange, _) = try await browsingStore(positive: false)
        try await noEventsStore.close()
        let page0 = try await noEventsQuery.query(range: noEventsRange)
        let page1 = try await noEventsQuery.query(range: noEventsRange, page: 1, context: page0.contract?.context)
        XCTAssertEqual(page1.totalApplications, 65); XCTAssertEqual(page1.applications.count, 1)
        XCTAssertEqual(page1.contract?.totalEvents, 0); XCTAssertTrue(page1.events.isEmpty)
    }
}


private final class EngineQueryGate: @unchecked Sendable {
    let entered: XCTestExpectation
    private let condition = NSCondition()
    private var released = false
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func read() -> UInt64 {
        condition.lock(); defer { condition.unlock() }
        if !released { entered.fulfill() }
        while !released { condition.wait() }
        return 1_000_000_000
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}
private final class EngineQuerySource: ProcessNetworkSource, @unchecked Sendable {
    let id: CaptureSessionID
    let pair = AsyncStream<ProcessNetworkFrame>.makeStream()
    private let lock = NSLock(); private var stops = 0
    init(_ id: CaptureSessionID) { self.id = id }
    func events() -> AsyncStream<ProcessNetworkFrame> { pair.stream }
    private func stopped() { lock.lock(); stops += 1; lock.unlock() }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }
    func stop() async { stopped(); pair.continuation.finish() }
    func emit() {
        pair.continuation.yield(.init(envelope: .init(sessionID: id, sequence: 1,
            occurredAt: Date(timeIntervalSince1970: 1_699_920_030), monotonicOccurredAt: .init(nanoseconds: 1_000_000_000)),
            processes: [], complete: true))
    }
}
private final class EngineQuerySourceFactory: @unchecked Sendable {
    private let lock = NSLock(); private var values: [EngineQuerySource] = []
    var sources: [EngineQuerySource] { lock.lock(); defer { lock.unlock() }; return values }
    func make(_ id: CaptureSessionID) -> EngineQuerySource {
        lock.lock(); defer { lock.unlock() }; let source = EngineQuerySource(id); values.append(source); return source
    }
}

extension NetworkHistoryStoreTests {
    func testReopeningOldEnabledHistoryNeedsCurrentMasterAndIndependentConsent() async throws {
        for (master, independent) in [(false, true), (true, false), (true, true)] {
            let (old, _, range, age) = try await browsingStore(positive: false)
            try await old.setCollectionDesired(true)
            let directory = old.databaseURL.deletingLastPathComponent()
            try await old.close()
            let store = try NetworkHistoryStore(directory: directory, configuration: .init(retentionDays: 14), clock: age.read)
            let retained = await store.collectionIsDesired()
            XCTAssertTrue(retained)
            let factory = EngineQuerySourceFactory()
            let collector = ProcessNetworkCollector(settle: { try await store.accept($0) },
                                                    makeSource: { factory.make($0) })
            let engine = BackgroundNetworkEngine(store: store, collector: collector,
                query: .init(databaseURL: store.databaseURL), executableSHA256: "synthetic")
            let suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(master, forKey: NetworkPreferenceKey.collectionEnabled)
            defaults.set(independent, forKey: NetworkPreferenceKey.backgroundEnabled)
            await engine.start(resumeAuthorized: NetworkPreferenceKey.allowsBackgroundCollection(defaults))
            var query = BackgroundNetworkRequest(.query)
            query.range = range
            let response = await engine.handle(query)
            print("old database master=\(master) saved=\(independent) starts=\(factory.sources.count)")
            XCTAssertEqual(factory.sources.count, master && independent ? 1 : 0)
            XCTAssertEqual(response.history?.totalApplications, 65)
            await engine.shutdown(disable: false)
        }
    }

    func testActualEngineBusyQueryDoesNotBlockStatusOrCollectorAndNextSearchSucceeds() async throws {
        let (store, _, range, _) = try await browsingStore(positive: false)
        let gate = EngineQueryGate(expectation(description: "query executor entered")), factory = EngineQuerySourceFactory()
        defer { gate.release() }
        let settled = expectation(description: "source settled while query running")
        let collector = ProcessNetworkCollector(settle: { try await store.accept($0); settled.fulfill() }, makeSource: { factory.make($0) })
        let query = UsageButlerInfrastructure.NetworkHistoryQuery(databaseURL: store.databaseURL, now: gate.read)
        let engine = BackgroundNetworkEngine(store: store, collector: collector, query: query, executableSHA256: "synthetic")
        let enabled = await engine.handle(.init(.enable)); XCTAssertNil(enabled.error)
        var first = BackgroundNetworkRequest(.query); first.range = range
        let running = Task { await engine.handle(first) }
        await fulfillment(of: [gate.entered], timeout: 2)
        var latest = BackgroundNetworkRequest(.query); latest.range = range; latest.search = "Needle"
        let busy = await engine.handle(latest); XCTAssertEqual(busy.error, "history.query-busy")
        let statusWhileBusy = await engine.handle(.init(.status)); XCTAssertNotNil(statusWhileBusy.status); XCTAssertNil(statusWhileBusy.error)
        let source = try XCTUnwrap(factory.sources.first); source.emit()
        await fulfillment(of: [settled], timeout: 2); try await store.flush()
        let sampling = await engine.handle(.init(.snapshot))
        XCTAssertEqual(sampling.snapshot?.sequence, 1); XCTAssertEqual(sampling.snapshot?.state, .active)
        XCTAssertEqual(factory.sources.count, 1); XCTAssertEqual(source.stopCount, 0)
        gate.release(); let completed = await running.value
        XCTAssertNil(completed.error); XCTAssertEqual(completed.history?.totalApplications, 65)
        let recovered = await engine.handle(latest)
        XCTAssertNil(recovered.error); XCTAssertEqual(recovered.history?.applications.map(\.identity.key), ["browse-064"])
        XCTAssertEqual(factory.sources.count, 1); XCTAssertEqual(source.stopCount, 0)
        await engine.shutdown(disable: false)
    }
}


extension NetworkHistoryStoreTests {
    func testPermanentHistoryKeepsWritingBeyondOld512MiBFileLimit() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try NetworkHistoryStore(directory: dir)
        try await original.accept(frame(1, at: day + 1, upload: 7))
        try await original.close()
        let setup = try HistoryDatabase(path: original.databaseURL)
        // Allocate actual SQLite pages in bounded transactions. This fixture
        // exercises the filesystem-size check without creating fake flow data.
        try setup.execute("PRAGMA cache_spill=ON; CREATE TABLE size_fixture(payload BLOB)")
        for _ in 0..<129 {
            try setup.execute("INSERT INTO size_fixture VALUES(zeroblob(4194304))")
        }
        try setup.checkpoint()
        XCTAssertGreaterThan(setup.sizes.database, 512 * 1_048_576)
        setup.close()
        let reopened = try NetworkHistoryStore(directory: dir)
        try await reopened.accept(frame(2, at: day + 61, upload: 11))
        try await reopened.flush()
        let coverage = await reopened.coverage()
        XCTAssertNil(coverage.issue)
        XCTAssertEqual(coverage.retentionDays, 0)
        try await reopened.close()
        let result = try await NetworkHistoryQuery(databaseURL: original.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 120)), applicationKey: "synthetic")
        XCTAssertEqual(result.applications.first?.totals.upload, 18)
        XCTAssertEqual(result.curve.map(\.totals.upload), [7, 11])
        XCTAssertEqual(result.coverage.retentionDays, 0)
    }
    func testDefaultHistorySurvivesYearsMaintenanceAndReopen() async throws {
        let dir = try directory(), age = HistoryTestAge()
        let original = try NetworkHistoryStore(directory: dir, clock: age.read)
        let initialCoverage = await original.coverage()
        XCTAssertEqual(initialCoverage.retentionDays, 0)
        try await original.accept(frame(1, at: day + 1, upload: 1_048_576))
        try await original.flush()
        let range = HistoryRange(start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60))
        let before = try await NetworkHistoryQuery(databaseURL: original.databaseURL).query(range: range)
        age.set(2 * 365 * 86_400)
        try await original.maintain()
        try await original.accept(frame(1, at: day + 2 * 365 * 86_400 + 1, upload: 19, session: "two-years-later"))
        try await original.close()
        let reopened = try NetworkHistoryStore(directory: dir, clock: age.read)
        try await reopened.maintain()
        let after = try await NetworkHistoryQuery(databaseURL: reopened.databaseURL).query(range: range, search: "")
        XCTAssertEqual(after.applications.first?.totals, before.applications.first?.totals)
        XCTAssertEqual(after.coverage.retentionDays, 0)
        XCTAssertFalse(after.coverage.retentionTrimmed)
        let read = try HistoryDatabase(path: reopened.databaseURL, readOnly: true)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM segments"), 2)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM buckets"), 2)
        read.close(); try await reopened.close()
    }
    func testPermanentPolicyStopsLegacyTombstoneDeletion() async throws {
        let dir = try directory(), age = HistoryTestAge()
        let original = try NetworkHistoryStore(directory: dir, clock: age.read)
        try await original.accept(frame(1, at: day + 1, upload: 17)); try await original.close()
        let setup = try HistoryDatabase(path: original.databaseURL)
        try setup.execute("UPDATE segments SET age=-1")
        try setup.checkpoint(); setup.close()
        age.set(60 * 86_400)
        let reopened = try NetworkHistoryStore(directory: dir, clock: age.read)
        try await reopened.maintain()
        let result = try await NetworkHistoryQuery(databaseURL: reopened.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)))
        XCTAssertEqual(result.applications.first?.totals.upload, 17)
        let read = try HistoryDatabase(path: reopened.databaseURL, readOnly: true)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM buckets"), 1)
        XCTAssertEqual(try read.scalar("SELECT count(*) FROM applications"), 1)
        read.close(); try await reopened.close()
    }
    func testCurrentRangeSearchDoesNotScanLifetimeIdentityCatalogue() async throws {
        let dir = try directory(), store = try NetworkHistoryStore(directory: dir)
        try await store.accept(frame(1, at: day + 1, upload: 31, name: "Current Needle")); try await store.close()
        let setup = try HistoryDatabase(path: store.databaseURL)
        try setup.execute("""
        WITH RECURSIVE n(v) AS (VALUES(1) UNION ALL SELECT v+1 FROM n WHERE v<9000)
        INSERT INTO applications(digest,stable,identity) SELECT 'historic-'||v,'historic-'||v,(SELECT identity FROM applications LIMIT 1) FROM n;
        """)
        try setup.checkpoint(); setup.close()
        let result = try await NetworkHistoryQuery(databaseURL: store.databaseURL).query(range: .init(
            start: .init(timeIntervalSince1970: day), end: .init(timeIntervalSince1970: day + 60)), search: "Needle")
        XCTAssertEqual(result.applications.first?.totals.upload, 31)
        XCTAssertEqual(result.totalApplications, 1)
    }
}
