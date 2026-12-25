import Foundation
import XCTest
import sqlcipher
import SwiftSignalKit
@testable import Postbox

/// A COMMIT that SQLite refuses is only logged, and the transaction completes all the same. Whoever has to know
/// whether an entry is on the disk asks `Transaction.afterCommit(of:)` (#372).
final class CommittedPreferencesTests: XCTestCase {
    private var queue: Queue!
    private var basePath: String!
    private var valueBox: SqliteValueBox?
    private var postbox: Postbox?

    private let key: ValueBoxKey = {
        let key = ValueBoxKey(length: 4)
        key.setInt32(0, value: 1001)
        return key
    }()

    override func setUp() {
        super.setUp()
        self.queue = Queue(name: "CommittedPreferencesTests")
        self.basePath = NSTemporaryDirectory() + "CommittedPreferencesTests-" + UUID().uuidString
        self.queue.sync {
            // On the disk, unlike PostboxFixture's: the refusal below is made over a second connection.
            self.valueBox = SqliteValueBox(basePath: self.basePath + "/db", queue: self.queue, isTemporary: false, isReadOnly: false, useCaches: true, removeDatabaseOnError: false, encryptionParameters: nil, upgradeProgress: { _ in })
        }
        self.postbox = Postbox(queue: self.queue, basePath: self.basePath, seedConfiguration: MessageHistoryTableFixture.makeSeedConfiguration(), valueBox: self.valueBox!, timestampForAbsoluteTimeBasedOperations: Int32(Date().timeIntervalSince1970), isMainProcess: true, isTemporary: false, tempDir: nil, useCaches: true)
    }

    override func tearDown() {
        let storageReady = DispatchSemaphore(value: 0)
        let disposable = self.postbox!.mediaBox.storageBox.totalSize().start(next: { _ in
            storageReady.signal()
        })
        let _ = storageReady.wait(timeout: .now() + 10.0)
        disposable.dispose()
        self.postbox = nil
        self.queue.sync {
            self.valueBox = nil
        }
        let _ = try? FileManager.default.removeItem(atPath: self.basePath)
        super.tearDown()
    }

    private func execute(_ sql: String) {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(self.basePath + "/db/db_sqlite", &handle), SQLITE_OK)
        sqlite3_busy_timeout(handle, 5000)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
        sqlite3_close(handle)
    }

    /// Writes the entry; answers whether it is on the disk, as told, and how many times it was told.
    private func write(_ text: String) -> [Bool] {
        let done = self.expectation(description: "written")
        var answers: [Bool] = []
        let _ = self.postbox!.transaction({ transaction -> Void in
            transaction.afterCommit(of: self.key) { answers.append($0) }
            transaction.setPreferencesEntry(key: self.key, value: PreferencesEntry(data: Data(text.utf8)))
        }).start(completed: {
            done.fulfill()
        })
        self.wait(for: [done], timeout: 10.0)
        return answers
    }

    private func read() -> String? {
        let done = self.expectation(description: "read")
        var data: Data?
        let _ = self.postbox!.transaction({ $0.getPreferencesEntry(key: self.key)?.data }).start(next: { data = $0 }, completed: {
            done.fulfill()
        })
        self.wait(for: [done], timeout: 10.0)
        return data.map { String(decoding: $0, as: UTF8.self) }
    }

    func testARefusedCommitIsToldAndForgotten() {
        XCTAssertEqual(self.write("one"), [true])

        // The write rolls the transaction back, as SQLite does on a full disk, so there is nothing to COMMIT.
        self.execute("CREATE TRIGGER refuse BEFORE INSERT ON t35 BEGIN SELECT RAISE(ROLLBACK, 'refused'); END")
        XCTAssertEqual(self.write("two"), [false])
        XCTAssertEqual(self.read(), "one", "the memory of the table outlived the refused COMMIT")

        self.execute("DROP TRIGGER refuse")
        XCTAssertEqual(self.write("three"), [true])
        XCTAssertEqual(self.read(), "three")
    }

    /// A full disk may also cost one write and not the transaction: the COMMIT goes through, and the version the
    /// memory is held to with it.
    func testAWriteRefusedInACommittedTransactionIsToldAndForgotten() {
        XCTAssertEqual(self.write("one"), [true])

        self.execute("CREATE TRIGGER refuse BEFORE INSERT ON t35 BEGIN SELECT RAISE(ABORT, 'refused'); END")
        XCTAssertEqual(self.write("two"), [false])
        XCTAssertEqual(self.read(), "one", "the memory of the table outlived the refused write")

        self.execute("DROP TRIGGER refuse")
        XCTAssertEqual(self.write("three"), [true])
        XCTAssertEqual(self.read(), "three")
    }

    func testAnOpenTransactionIsNotTheDisk() {
        self.queue.sync {
            XCTAssertTrue(self.valueBox!.isOutsideTransaction)
            self.valueBox!.begin()
            XCTAssertFalse(self.valueBox!.isOutsideTransaction)
            self.valueBox!.commit()
            XCTAssertTrue(self.valueBox!.isOutsideTransaction)
        }
    }
}
