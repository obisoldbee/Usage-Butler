import Foundation
import Darwin
import SQLite3
import XCTest
import UsageButlerCore
import UsageButlerDomain
import UsageButlerUI
@testable import UsageButlerProviders

private actor SQLiteFixtureHTTP: GrokBotHTTPTransport {
    private(set) var requestCount = 0
    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        try GrokBotHTTPClient.validate(request)
        requestCount += 1
        let raw = request.url!.path == GrokBotHTTPClient.Endpoint.identity.rawValue
            ? #"{"sub":"user_SQLITE_FAKE"}"#
            : #"{"availability":"available","weeklyIncludedStatus":{"status":"metered"},"weeklyIncludedUsage":{"usedCents":25,"budgetCents":100}}"#
        return (Data(raw.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor final class CursorSQLiteSessionReaderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_792_022_400)
    private var homes: [URL] = []
    override func tearDownWithError() throws { for home in homes { try FileManager.default.removeItem(at: home) }; homes = [] }
    private func fixture(value: Data, blob: Bool = false) throws -> (URL, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ub-grok-synthetic-" + UUID().uuidString).resolvingSymlinksInPath()
        homes.append(home)
        let dbURL = home.appendingPathComponent(CursorSQLiteSessionReader.relativePath)
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath:home.path)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK); defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value); INSERT INTO ItemTable VALUES ('unrelated-secret', 'DO_NOT_READ');", nil, nil, nil), SQLITE_OK)
        var stmt: OpaquePointer?; XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', ?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        value.withUnsafeBytes { bytes in
            if blob { sqlite3_bind_blob(stmt, 1, bytes.baseAddress, Int32(value.count), transient) }
            else { sqlite3_bind_text(stmt, 1, bytes.baseAddress?.assumingMemoryBound(to:CChar.self), Int32(value.count), transient) }
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: dbURL.path)
        return (home, dbURL)
    }
    private func token(subject: String = "user_SQLITE_FAKE") -> String {
        let payload = try! JSONSerialization.data(withJSONObject: ["sub":"auth0|" + subject, "exp":now.addingTimeInterval(3600).timeIntervalSince1970])
        return "e30." + payload.base64EncodedString().replacingOccurrences(of:"+", with:"-").replacingOccurrences(of:"/", with:"_").replacingOccurrences(of:"=", with:"") + ".FAKE"
    }
    private func reader(_ home: URL) -> CursorSQLiteSessionReader { let date = now; return .init(home:home, now:{ date }) }
    func testLargeDatabaseReadsOnlySessionWithoutChangingSource() async throws {
        let (home, url) = try fixture(value: Data(token().utf8))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO ItemTable VALUES ('large-unrelated-history', zeroblob(135266304))", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertGreaterThan((before[.size] as! NSNumber).intValue, 128 * 1024 * 1024)
        let session = try await reader(home).load()
        XCTAssertEqual(session?.subject, "user_SQLITE_FAKE")
        let date = now, http = SQLiteFixtureHTTP()
        let adapter = GrokBotProviderAdapter(reader: reader(home), client: .init(transport: http), now: { date })
        await adapter.setAccessEnabled(true)
        _ = await adapter.prepareForRead(retaining: nil)
        let association = await adapter.quotaCacheAssociation()
        guard case let .success(data) = await adapter.read(scope: .provider) else {
            return XCTFail("Large source must reach the production adapter read and final session check")
        }
        XCTAssertEqual(data.grokBotUsage?.shared?.weeklyStatus, .metered)
        let afterRead = await adapter.quotaCacheAssociation()
        XCTAssertNotNil(association)
        XCTAssertTrue(association?.matches(try XCTUnwrap(afterRead)) == true)
        let count = await http.requestCount
        XCTAssertEqual(count, 2)
        await adapter.shutdown()
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(before[.size] as? NSNumber, after[.size] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        for suffix in ["-journal", "-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + suffix))
        }
    }
    func testTEXTIsReadOnlySingleKeyAndCreatesNoJournalOrSidecars() async throws {
        let (home, url) = try fixture(value:Data(token().utf8))
        let before = try Data(contentsOf:url)
        let session = try await reader(home).load()
        XCTAssertEqual(session?.subject,"user_SQLITE_FAKE")
        XCTAssertEqual(try Data(contentsOf:url),before)
        for suffix in ["-journal","-wal","-shm"] { XCTAssertFalse(FileManager.default.fileExists(atPath:url.path+suffix)) }
    }
    func testUTF8BLOBAndUTF16LEBLOBAreDecodedWithoutNullTruncation() async throws {
        for value in [Data(token().utf8), token().data(using:.utf16LittleEndian)!] {
            let (home,_) = try fixture(value:value,blob:true)
            let session = try await reader(home).load(); XCTAssertEqual(session?.subject,"user_SQLITE_FAKE")
        }
    }
    func testInvalidBlobAndOverlargeTokenFailClosed() async throws {
        for value in [Data([255,255,255]),Data("not-a-jwt".utf8),Data(repeating:65,count:65_537)] {
            let (home,_) = try fixture(value:value,blob:true)
            do { _ = try await reader(home).load(); XCTFail("Invalid source must fail") } catch {}
        }
    }
    func testSymlinkDatabaseIsRejected() async throws {
        let (home,url) = try fixture(value:Data(token().utf8)); let moved = url.deletingLastPathComponent().appendingPathComponent("original")
        try FileManager.default.moveItem(at:url,to:moved); try FileManager.default.createSymbolicLink(at:url,withDestinationURL:moved)
        do { _ = try await reader(home).load(); XCTFail("Symlink must fail") } catch { XCTAssertEqual(error as? GrokBotReadError,.unsafeFile) }
    }
    func testWorldWritableDatabaseIsRejectedWithoutChangingPermissions() async throws {
        let (home,url) = try fixture(value:Data(token().utf8)); try FileManager.default.setAttributes([.posixPermissions:0o666],ofItemAtPath:url.path)
        do { _ = try await reader(home).load(); XCTFail("Unsafe mode must fail") } catch { XCTAssertEqual(error as? GrokBotReadError,.unsafeFile) }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as! NSNumber).intValue,0o666)
        try await assertAdapterFailure(home, code: .permissionDenied, title: "无法读取 Cursor 会话")
    }
    func testActiveWALIsObservedWithoutImmutableFallback() async throws {
        let (home,url) = try fixture(value:Data(token().utf8))
        var db:OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path,&db),SQLITE_OK); defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;",nil,nil,nil),SQLITE_OK)
        let mainBefore = try Data(contentsOf: url)
        XCTAssertEqual(sqlite3_exec(db,"UPDATE ItemTable SET value='\(token(subject: "user_WAL_FAKE"))' WHERE key='cursorAuth/accessToken';",nil,nil,nil),SQLITE_OK)
        let session = try await reader(home).load(); XCTAssertEqual(session?.subject,"user_WAL_FAKE")
        XCTAssertEqual(try Data(contentsOf: url), mainBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath:url.path+"-wal"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:url.path+"-shm"))
    }
    func testExclusiveLockReturnsSafeFailureAndKeepsDatabase() async throws {
        let (home,url) = try fixture(value:Data(token().utf8))
        var db:OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path,&db),SQLITE_OK); defer { sqlite3_exec(db,"ROLLBACK",nil,nil,nil);sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"BEGIN EXCLUSIVE",nil,nil,nil),SQLITE_OK)
        do { _ = try await reader(home).load(); XCTFail("Locked source must fail") } catch { XCTAssertEqual(error as? GrokBotReadError,.databaseUnavailable) }
        XCTAssertTrue(FileManager.default.fileExists(atPath:url.path))
    }

    private func assertAdapterFailure(_ home: URL, code: FailureCode, title: String) async throws {
        let date = now, http = SQLiteFixtureHTTP()
        let adapter = GrokBotProviderAdapter(reader: reader(home), client: .init(transport: http), now: { date })
        await adapter.setAccessEnabled(true)
        _ = await adapter.prepareForRead(retaining: nil)
        guard case let .failure(failure) = await adapter.read(scope: .provider) else { return XCTFail("Unsafe source must fail") }
        XCTAssertEqual(failure.code, code)
        XCTAssertEqual(ProviderPresentation.failure(failure.code, for: adapter.id).title, title)
        let count = await http.requestCount
        XCTAssertEqual(count, 0)
        let association = await adapter.quotaCacheAssociation()
        XCTAssertNil(association)
        guard case .unknown = await adapter.authenticationAfterRead() else { return XCTFail("Local access failure must preserve unknown authentication") }
        await adapter.shutdown()
    }

    func testCorruptLargeAndEmptyFilesFailClosed() async throws {
        for large in [false, true] {
            let (home, url) = try fixture(value: Data(token().utf8))
            try Data(repeating: 0x41, count: 64).write(to: url)
            if large {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 135266304)
                try handle.close()
            }
            do { _ = try await reader(home).load(); XCTFail("Corrupt source must fail") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
            try await assertAdapterFailure(home, code: .localSourceUnavailable, title: "无法读取本机 Cursor 会话")
            try Data().write(to: url)
            do { _ = try await reader(home).load(); XCTFail("Empty source must fail") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .unsafeFile) }
        }
    }

    func testGroupWritableAndSymlinkParentsAreRejected() async throws {
        let (home, url) = try fixture(value: Data(token().utf8))
        let parent = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: parent.path)
        do { _ = try await reader(home).load(); XCTFail("Writable parent must fail") }
        catch { XCTAssertEqual(error as? GrokBotReadError, .unsafeFile) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        let moved = parent.deletingLastPathComponent().appendingPathComponent("originalStorage")
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        do { _ = try await reader(home).load(); XCTFail("Symlink parent must fail") }
        catch { XCTAssertEqual(error as? GrokBotReadError, .unsafeFile) }
    }

    func testUnsafeOrMissingWALSidecarsAreRejected() async throws {
        for suffix in ["-wal", "-shm"] {
            let (home, url) = try fixture(value: Data(token().utf8))
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; UPDATE ItemTable SET value=value", nil, nil, nil), SQLITE_OK)
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: sidecar.path)
            do { _ = try await reader(home).load(); XCTFail("Unsafe WAL sidecar must fail") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar.path)
            let moved = URL(fileURLWithPath: sidecar.path + ".original")
            try FileManager.default.moveItem(at: sidecar, to: moved)
            do { _ = try await reader(home).load(); XCTFail("Missing WAL sidecar must fail") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
            try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: moved)
            do { _ = try await reader(home).load(); XCTFail("Symlink WAL sidecar must fail") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
            try FileManager.default.removeItem(at: sidecar)
            try FileManager.default.moveItem(at: moved, to: sidecar)
        }
    }

    func testTokenLimitRemainsIndependentOfDatabaseSize() async throws {
        for length in [32_768, 32_769] {
            let value = token() + String(repeating: "A", count: length - token().utf8.count)
            let (home, _) = try fixture(value: Data(value.utf8))
            do {
                let session = try await reader(home).load()
                XCTAssertEqual(length, 32_768)
                XCTAssertEqual(session?.subject, "user_SQLITE_FAKE")
                XCTAssertEqual(String(describing: session!), "[redacted Cursor session]")
            } catch {
                XCTAssertEqual(length, 32_769)
                XCTAssertEqual(error as? GrokBotReadError, .invalidSession)
            }
        }
    }

    func testExpensiveViewIsInterruptedByQueryDeadline() async throws {
        let (home, url) = try fixture(value: Data(token().utf8))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            DROP TABLE ItemTable;
            CREATE VIEW ItemTable AS WITH RECURSIVE numbers(n) AS
              (VALUES(1) UNION ALL SELECT n+1 FROM numbers WHERE n<1000000000)
              SELECT CAST(n AS TEXT) AS key, 'unused' AS value FROM numbers;
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let start = DispatchTime.now().uptimeNanoseconds
        do { _ = try await reader(home).load(); XCTFail("Unbounded view must be interrupted") }
        catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000, 2)
    }

    func testOversizedViewOutputAndSchemaFailWithinSQLiteLengthBudget() async throws {
        for expression in ["printf('%.*c', 65537, 'A')", "'" + String(repeating: "A", count: 65_537) + "'"] {
            let (home, url) = try fixture(value: Data(token().utf8))
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "DROP TABLE ItemTable; CREATE VIEW ItemTable AS SELECT 'cursorAuth/accessToken' AS key, \(expression) AS value", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            do { _ = try await reader(home).load(); XCTFail("Oversized view must fail inside SQLite") }
            catch { XCTAssertEqual(error as? GrokBotReadError, .databaseUnavailable) }
        }
    }
}
