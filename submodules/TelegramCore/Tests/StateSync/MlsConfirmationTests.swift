import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import MlsCore
import sqlcipher
@testable import TelegramApi
@testable import TelegramCore

/// The server forgets an invitation or a change to a group once this phone confirms it, so nothing is
/// confirmed before the state that holds it is on the disk (#361). Nor is it asked for anything that rests on
/// that state: it acts at once, and a phone that forgot what it asked for has no way back (#374). A COMMIT that
/// SQLite refuses is not on the disk either (#372). Real MLS on both sides, the real writer and Postbox, and a
/// scripted server.
final class MlsConfirmationTests: StateSyncTestCase {
    private static let getCommits = "mls.getCommits"
    private static let confirmCommits = "mls.confirmCommits"
    private static let getWelcomes = "mls.getWelcomes"
    private static let confirmWelcomes = "mls.confirmWelcomes"
    private static let publish = "mls.publishKeyPackages"
    private static let claimConversation = "mls.claimConversation"
    private static let membersOf = "mls.membersOf"
    private static let sendCommit = "mls.sendCommit"
    private static let editMessage = "messages.editMessage"
    private static let sendMessage = "messages.sendMessage"
    /// How long a confirmation that must not come is waited for.
    private static let silence = 2.0

    /// The device, its writer and its runtime are held for the life of the process, by account.
    private static var accounts: Int64 = 7_000_000

    private var account: PeerId!

    override func setUpWithError() throws {
        try super.setUpWithError()
        MlsConfirmationTests.accounts += 1
        self.account = StateSyncFixture.userPeerId(MlsConfirmationTests.accounts)
        self.retainedPostboxAtCloseReason = "MlsRuntime.instance keeps the Postbox of every account it has served"
        self.server.always(MlsConfirmationTests.confirmCommits, { _ in .result(Api.mls.Ok(ok: true)) })
        self.server.always(MlsConfirmationTests.confirmWelcomes, { _ in .result(Api.mls.Ok(ok: true)) })
        // A server that has never shown a key log, which the phone then does without.
        self.server.always("mls.getKeyLog", { _ in .error(code: 400, text: "METHOD_INVALID") })
    }

    // MARK: - What the phone starts from

    private func device(_ name: String) throws -> MlsIdentity {
        return try MlsIdentity(name: Data(name.utf8))
    }

    private func myDevice() throws -> MlsIdentity {
        return try self.device("\(self.account.id._internalGetInt64Value())/1")
    }

    private func store(_ state: Data, generation: Int64) {
        self.fixture.transaction { transaction in
            MlsDeviceState.save(transaction: transaction, state: state, generation: generation)
        }
    }

    /// This phone in a group with somebody else, saved and loaded, and a change to it waiting on the server.
    /// Answers with the state it was saved in and the group.
    private func inAGroupWithACommitWaiting() throws -> (state: Data, groupId: Data) {
        let other = try self.device("2/1")
        let me = try self.myDevice()
        let group = try MlsGroup.create(identity: other)
        let welcome = try group.addMembers(identity: other, keyPackages: [me.keyPackage()]).welcome
        try group.acceptCommit(identity: other)
        let epoch = try MlsGroup.join(identity: me, welcome: welcome).epoch
        let commit = try group.addMembers(identity: other, keyPackages: [self.device("3/1").keyPackage()]).commit

        let groupId = try group.id
        self.server.always(MlsConfirmationTests.getCommits, { _ in
            .result(Api.mls.Commits(commits: [Api.mls.Commit(
                id: 11, fromId: 2, groupId: Buffer(data: groupId), epoch: Int64(epoch), commit: Buffer(data: commit))]))
        })
        return (try self.savedAndLoaded(me), groupId)
    }

    /// This phone with an invitation waiting on the server. Answers with the state it was saved in and the group.
    private func withAnInvitationWaiting() throws -> (state: Data, groupId: Data) {
        let other = try self.device("2/1")
        let me = try self.myDevice()
        let group = try MlsGroup.create(identity: other)
        let welcome = try group.addMembers(identity: other, keyPackages: [me.keyPackage()]).welcome
        try group.acceptCommit(identity: other)

        self.server.always(MlsConfirmationTests.getWelcomes, { _ in
            .result(Api.mls.Welcomes(welcomes: [Api.mls.Welcome(
                id: 21, fromId: 2, peerId: 2, welcome: Buffer(data: welcome))]))
        })
        return (try self.savedAndLoaded(me), try group.id)
    }

    private func savedAndLoaded(_ me: MlsIdentity) throws -> Data {
        let state = try me.export()
        self.store(state, generation: 1)
        let _ = try mlsIdentity(postbox: self.fixture.postbox, accountPeerId: self.account)
        return state
    }

    // MARK: - Rounds

    private func collectCommits() -> Signal<Void, NoError> {
        return catchUpWithTheGroup(postbox: self.fixture.postbox, network: self.network, accountPeerId: self.account)
    }

    private func collectWelcomes() -> Signal<Void, NoError> {
        return joinPendingWelcomes(postbox: self.fixture.postbox, network: self.network, accountPeerId: self.account)
        |> map { _ -> Void in }
    }

    private func start(_ round: Signal<Void, NoError>) -> XCTestExpectation {
        let done = self.expectation(description: "the round is over")
        let _ = round.start(completed: {
            done.fulfill()
        })
        return done
    }

    /// Every write waits until the answer is called.
    private func stopTheDisk() -> () -> Void {
        let disk = DispatchSemaphore(value: 0)
        let _ = (self.fixture.postbox.transaction { _ -> Void in
            disk.wait()
        }).start()
        return {
            disk.signal()
        }
    }

    /// SQLite refuses the state and rolls the transaction back, as it does on a full disk, until the answer is
    /// called: the COMMIT that follows is refused, and Postbox completes the transaction all the same.
    private func refuseTheState() -> () -> Void {
        self.execute("CREATE TRIGGER refuse_state BEFORE INSERT ON t35 WHEN NEW.key = x'000003e9' BEGIN SELECT RAISE(ROLLBACK, 'refused'); END")
        return {
            self.execute("DROP TRIGGER refuse_state")
        }
    }

    private func execute(_ sql: String) {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(self.fixture.basePath + "/postbox/db/db_sqlite", &handle), SQLITE_OK)
        sqlite3_busy_timeout(handle, 5000)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
        sqlite3_close(handle)
    }

    private func asked(_ name: String, count: Int = 1) -> Bool {
        return self.server.waitForRequest(name, count: count, timeout: MlsConfirmationTests.silence)
    }

    private func confirmations(_ name: String) -> Int {
        return self.server.requestNames.filter({ $0 == name }).count
    }

    /// The epoch the group has in what is on the disk; nil when it is not in it.
    private func savedEpoch(_ groupId: Data) throws -> UInt64? {
        guard let stored = self.fixture.transaction({ MlsDeviceState.load(transaction: $0) }) ?? nil else {
            return nil
        }
        return try MlsGroup.load(identity: MlsIdentity.open(state: stored.state), id: groupId)?.epoch
    }

    // MARK: - Tests

    func testACommitIsConfirmedOnlyOnceItIsOnTheDisk() throws {
        let (_, groupId) = try self.inAGroupWithACommitWaiting()
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        let release = self.stopTheDisk()

        let done = self.start(self.collectCommits())
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.getCommits))
        let early = self.server.waitForRequest(MlsConfirmationTests.confirmCommits, timeout: MlsConfirmationTests.silence)
        release()

        XCTAssertFalse(early, "confirmed with the write still waiting for the disk")
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.confirmCommits), "never confirmed")
        self.wait(for: [done], timeout: 10.0)
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    /// The notification extension wrote a newer state, so the app's is refused and the change with it.
    func testACommitWhoseWriteIsRefusedIsAskedForAgain() throws {
        let (state, groupId) = try self.inAGroupWithACommitWaiting()
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        self.store(state, generation: 5)

        self.wait(for: [self.start(self.collectCommits())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.confirmCommits), 0, "confirmed a change that was not saved")
        XCTAssertEqual(try self.savedEpoch(groupId), before)

        self.wait(for: [self.start(self.collectCommits())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.confirmCommits), 1)
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    func testAnInvitationWhoseWriteIsRefusedIsAskedForAgain() throws {
        let (state, groupId) = try self.withAnInvitationWaiting()
        self.store(state, generation: 5)

        self.wait(for: [self.start(self.collectWelcomes())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.confirmWelcomes), 0, "confirmed a conversation that was not saved")
        XCTAssertNil(try self.savedEpoch(groupId))

        self.wait(for: [self.start(self.collectWelcomes())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.confirmWelcomes), 1)
        XCTAssertNotNil(try self.savedEpoch(groupId))
    }

    /// Joined in memory and asked for again before the write is made, an invitation reads as one whose key is
    /// spent, and those are forgotten.
    func testAnInvitationJoinedAndNotSavedIsNotForgottenAsSpent() throws {
        let (_, groupId) = try self.withAnInvitationWaiting()
        let release = self.stopTheDisk()

        let first = self.start(self.collectWelcomes())
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.getWelcomes))
        self.server.flush()
        let second = self.start(self.collectWelcomes())
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.getWelcomes, count: 2))
        let early = self.server.waitForRequest(MlsConfirmationTests.confirmWelcomes, timeout: MlsConfirmationTests.silence)
        release()

        XCTAssertFalse(early, "forgotten with the write still waiting for the disk")
        self.wait(for: [first, second], timeout: 10.0)
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.confirmWelcomes), "never confirmed")
        XCTAssertNotNil(try self.savedEpoch(groupId))
    }

    func testACommitWhoseSQLiteCommitIsRefusedIsAskedForAgain() throws {
        let (_, groupId) = try self.inAGroupWithACommitWaiting()
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        let allow = self.refuseTheState()

        self.wait(for: [self.start(self.collectCommits())], timeout: 10.0)
        let early = self.confirmations(MlsConfirmationTests.confirmCommits)
        allow()

        XCTAssertEqual(early, 0, "confirmed a change that SQLite refused")
        XCTAssertEqual(try self.savedEpoch(groupId), before)
        self.wait(for: [self.start(self.collectCommits())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.confirmCommits), 1)
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    // MARK: - What the server is asked for (#374)

    /// The server wants more key packages. The first request on every round only asks how many are left.
    private func wantingKeyPackages() throws {
        let _ = try self.savedAndLoaded(self.myDevice())
        self.server.always(MlsConfirmationTests.publish, { _ in
            .result(Api.mls.PublishResult(added: 0, available: 0, shouldRefill: true, devices: 1))
        })
    }

    private func publishing() -> Disposable {
        return managedMlsKeyPackages(postbox: self.fixture.postbox, network: self.network, accountPeerId: self.account).start()
    }

    func testKeyPackagesArePublishedOnlyOnceTheyAreOnTheDisk() throws {
        try self.wantingKeyPackages()
        let release = self.stopTheDisk()
        let round = self.publishing()
        defer { round.dispose() }
        let early = self.asked(MlsConfirmationTests.publish, count: 2)
        release()

        XCTAssertFalse(early, "published with the write still waiting for the disk")
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.publish, count: 2), "never published")
    }

    func testKeyPackagesSQLiteRefusedAreNotPublished() throws {
        try self.wantingKeyPackages()
        let allow = self.refuseTheState()
        let refused = self.publishing()
        let early = self.asked(MlsConfirmationTests.publish, count: 2)
        refused.dispose()
        allow()

        XCTAssertFalse(early, "published key packages that were not saved")
        let next = self.publishing()
        defer { next.dispose() }
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.publish, count: 3), "never published")
    }

    private let other = StateSyncFixture.userPeerId(2)

    /// Somebody this phone has no conversation with, and a device of theirs.
    private func startingAConversation() throws -> Signal<Void, NoError> {
        let _ = try self.savedAndLoaded(self.myDevice())
        let theirs = try self.device("2/1").keyPackage()
        self.server.always("mls.claimKeyPackages", { _ in .result(Api.mls.KeyPackages(packages: [Buffer(data: theirs)])) })
        self.server.always(MlsConfirmationTests.claimConversation, { _ in
            .result(Api.mls.Conversation(peerId: 2, groupId: Buffer(data: Data("somebody else was first".utf8))))
        })
        let identity = try XCTUnwrap(MlsIdentityRegistry.shared.existing(for: self.account))
        return MlsConversations.start(postbox: self.fixture.postbox, accountPeerId: self.account, network: self.network, identity: identity, peerId: self.other)
        |> map { _ -> Void in }
    }

    func testAConversationIsClaimedOnlyOnceItIsOnTheDisk() throws {
        let starting = try self.startingAConversation()
        let release = self.stopTheDisk()
        let done = self.start(starting)
        let early = self.asked(MlsConfirmationTests.claimConversation)
        release()

        XCTAssertFalse(early, "claimed with the write still waiting for the disk")
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.claimConversation), "never claimed")
        self.wait(for: [done], timeout: 10.0)
    }

    func testAConversationSQLiteRefusedIsNotClaimed() throws {
        let starting = try self.startingAConversation()
        let allow = self.refuseTheState()
        self.wait(for: [self.start(starting)], timeout: 10.0)
        let early = self.confirmations(MlsConfirmationTests.claimConversation)
        allow()

        XCTAssertEqual(early, 0, "claimed a conversation that was not saved")
        self.wait(for: [self.start(starting)], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.claimConversation), 1)
    }

    /// This phone in a chat with somebody whose device is gone, so it takes that leaf out. `beforeOffering` is
    /// called when the server has said so, right before the change is made. Answers with the group.
    private func inAChatWithADeadDevice(beforeOffering: @escaping () -> Void = {}) throws -> Data {
        let theirs = try self.device("2/1")
        let me = try self.myDevice()
        let group = try MlsGroup.create(identity: theirs)
        let welcome = try group.addMembers(identity: theirs, keyPackages: [me.keyPackage(), self.device("2/2").keyPackage()]).welcome
        try group.acceptCommit(identity: theirs)
        let epoch = Int64(try MlsGroup.join(identity: me, welcome: welcome).epoch)
        let groupId = try group.id
        let _ = try self.savedAndLoaded(me)
        self.fixture.transaction { transaction in
            MlsConversationIds.remember(transaction: transaction, peerId: self.other, groupId: groupId, learntAt: self.baseDate)
        }
        self.server.always(MlsConfirmationTests.membersOf, { _ in
            beforeOffering()
            return .result(Api.mls.Members(epoch: epoch, holds: [Api.mls.Leaf(name: Buffer(data: Data("2/1".utf8)), userId: 2, alive: false)], wanting: []))
        })
        self.server.always(MlsConfirmationTests.sendCommit, { _ in .result(Api.mls.CommitResult(accepted: true, epoch: epoch + 1)) })
        return groupId
    }

    private func comparing() -> Signal<Void, NoError> {
        return reconcileMembership(postbox: self.fixture.postbox, accountPeerId: self.account, network: self.network, peerId: self.other, listIsFromTheServer: false)
    }

    func testAGroupChangeIsOfferedOnlyOnceItIsOnTheDisk() throws {
        let stopped = Atomic<(() -> Void)?>(value: nil)
        let groupId = try self.inAChatWithADeadDevice(beforeOffering: {
            // Only now: what comes before reads the conversation from the same disk.
            if stopped.with({ $0 == nil }) {
                let _ = stopped.swap(self.stopTheDisk())
            }
        })
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        let done = self.start(self.comparing())
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.membersOf))
        let early = self.asked(MlsConfirmationTests.sendCommit)
        try XCTUnwrap(stopped.with({ $0 }))()

        XCTAssertFalse(early, "offered with the write still waiting for the disk")
        self.wait(for: [done], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.sendCommit), 1)
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    func testAGroupChangeSQLiteRefusedIsNotOffered() throws {
        let groupId = try self.inAChatWithADeadDevice()
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        let allow = self.refuseTheState()
        self.wait(for: [self.start(self.comparing())], timeout: 10.0)
        let early = self.confirmations(MlsConfirmationTests.sendCommit)
        allow()

        XCTAssertEqual(early, 0, "offered a change that was not saved")
        self.wait(for: [self.start(self.comparing())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.sendCommit), 1, "never offered again")
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    /// Whoever waits for the comparison gives up before the disk answers. Left staged, a change nobody was offered
    /// would stop every later one.
    func testAGroupChangeNobodyWaitsForAnyMoreIsLetGo() throws {
        let stopped = Atomic<(() -> Void)?>(value: nil)
        let groupId = try self.inAChatWithADeadDevice(beforeOffering: {
            if stopped.with({ $0 == nil }) {
                let _ = stopped.swap(self.stopTheDisk())
            }
        })
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        let runtime = MlsRuntime.instance(postbox: self.fixture.postbox, accountPeerId: self.account)
        let round = self.comparing().start()
        self.fixture.eventually {
            let staged = runtime.withState { try MlsGroup.load(identity: $0, id: groupId)?.stagedMemberNames() } ?? nil
            return staged?.contains(Data("2/1".utf8)) == false
        }
        round.dispose()
        try XCTUnwrap(stopped.with({ $0 }))()

        self.wait(for: [self.start(self.comparing())], timeout: 10.0)
        XCTAssertEqual(self.confirmations(MlsConfirmationTests.sendCommit), 1, "the change left staged stopped the next one")
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1)
    }

    /// The commit in the `index`th change this phone has offered.
    private func offeredCommit(_ index: Int) throws -> Data {
        let offers = self.server.requests.filter({ $0.name == MlsConfirmationTests.sendCommit })
        let reader = BufferReader(Buffer(data: try XCTUnwrap(offers.count > index ? offers[index] : nil).payload))
        let _ = reader.readInt32()
        let _ = parseBytes(reader)
        let _ = reader.readInt64()
        let _ = reader.readInt32()
        for _ in 0 ..< (try XCTUnwrap(reader.readInt32())) {
            let _ = reader.readInt64()
        }
        return try XCTUnwrap(parseBytes(reader)).makeData()
    }

    private func deadNow(_ leaf: String, epoch: Int64) {
        self.server.always(MlsConfirmationTests.membersOf, { _ in
            .result(Api.mls.Members(epoch: epoch, holds: [Api.mls.Leaf(name: Buffer(data: Data(leaf.utf8)), userId: 2, alive: false)], wanting: []))
        })
    }

    /// Two changes to one group on their way: the first was taken and its copy came from the box before its answer
    /// did, the second was made on top of it and waits for its own. Answers with the group and its epoch now.
    private func withASecondChangeOfferedBeforeTheFirstIsAnswered() throws -> (groupId: Data, epoch: UInt64) {
        let groupId = try self.inAChatWithADeadDevice()
        let before = try XCTUnwrap(self.savedEpoch(groupId))
        self.server.always(MlsConfirmationTests.sendCommit, { _ in .hold })
        let _ = self.comparing().start()
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.sendCommit))
        let first = try self.offeredCommit(0)

        self.server.always(MlsConfirmationTests.getCommits, { _ in
            .result(Api.mls.Commits(commits: [Api.mls.Commit(
                id: 31, fromId: self.account.id._internalGetInt64Value(), groupId: Buffer(data: groupId), epoch: Int64(before), commit: Buffer(data: first))]))
        })
        self.wait(for: [self.start(self.collectCommits())], timeout: 10.0)
        XCTAssertEqual(try self.savedEpoch(groupId), before + 1, "the copy from the box was not applied")

        self.deadNow("2/2", epoch: Int64(before) + 1)
        let _ = self.comparing().start()
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.sendCommit, count: 2))
        return (groupId, before + 1)
    }

    /// The answer to one change is about that change only (#382).
    func testARefusalOfOneChangeLeavesTheNextOneAlone() throws {
        let (groupId, epoch) = try self.withASecondChangeOfferedBeforeTheFirstIsAnswered()
        XCTAssertTrue(self.server.release(MlsConfirmationTests.sendCommit, with: .result(Api.mls.CommitResult(accepted: false, epoch: Int64(epoch)))))
        XCTAssertFalse(self.asked(MlsConfirmationTests.sendCommit, count: 3), "the change already offered was let go of and another made in its place")

        XCTAssertTrue(self.server.release(MlsConfirmationTests.sendCommit, with: .result(Api.mls.CommitResult(accepted: true, epoch: Int64(epoch) + 1))))
        self.fixture.eventually {
            (try? self.savedEpoch(groupId)) == epoch + 1
        }
    }

    func testAnAcceptedChangeDoesNotApplyTheNextOne() throws {
        let (groupId, epoch) = try self.withASecondChangeOfferedBeforeTheFirstIsAnswered()
        XCTAssertTrue(self.server.release(MlsConfirmationTests.sendCommit, with: .result(Api.mls.CommitResult(accepted: true, epoch: Int64(epoch)))))
        Thread.sleep(forTimeInterval: MlsConfirmationTests.silence)
        XCTAssertEqual(try self.savedEpoch(groupId), epoch, "applied a change the server has not answered about")

        XCTAssertTrue(self.server.release(MlsConfirmationTests.sendCommit, with: .result(Api.mls.CommitResult(accepted: true, epoch: Int64(epoch) + 1))))
        self.fixture.eventually {
            (try? self.savedEpoch(groupId)) == epoch + 1
        }
    }

    /// Hands a state in while a transaction holds the disk, lets that transaction do `meanwhile`, and answers what
    /// the hand-in was told.
    private func handedInWhile(_ meanwhile: @escaping (Transaction, MlsIdentity) -> Void) throws -> Bool? {
        let runtime = MlsRuntime.instance(postbox: self.fixture.postbox, accountPeerId: self.account)
        let identity = try XCTUnwrap(runtime.withState { $0 })
        let settled = self.expectation(description: "the state before is written")
        let _ = MlsStateWriter.instance(accountPeerId: self.account).drained().start(completed: { settled.fulfill() })
        self.wait(for: [settled], timeout: 10.0)

        let entered = self.expectation(description: "the transaction is open")
        let go = DispatchSemaphore(value: 0)
        let _ = (self.fixture.postbox.transaction { transaction -> Void in
            entered.fulfill()
            go.wait()
            meanwhile(transaction, identity)
        }).start()
        self.wait(for: [entered], timeout: 10.0)

        let landed = Promise<Bool>()
        let _ = runtime.withState(landed: landed) { _ in }
        // Long enough for the writer to be at the door of the database.
        Thread.sleep(forTimeInterval: 0.5)
        go.signal()

        let answered = self.expectation(description: "the hand-in is answered")
        let answer = Atomic<Bool?>(value: nil)
        let _ = (landed.get() |> take(1)).start(next: { value in
            let _ = answer.swap(value)
            answered.fulfill()
        })
        self.wait(for: [answered], timeout: 10.0)
        return answer.with { $0 }
    }

    /// A send that saves a later state in between has saved this one with it.
    func testAStateSavedWithALaterOneIsOnTheDisk() throws {
        let _ = try self.inAGroupWithACommitWaiting()
        let landed = try self.handedInWhile { transaction, identity in
            MlsStateWriter.instance(accountPeerId: self.account).writeNow(
                transaction: transaction, state: try! identity.export(), from: identity, accountPeerId: self.account, landed: { _ in })
        }
        XCTAssertEqual(landed, true, "told it was not saved, with a later state that holds it on the disk")
    }

    /// A device read back from the disk in between is newer than the state handed in, which must not cover it.
    func testAStateOfADeviceReplacedMeanwhileIsNotWritten() throws {
        let (state, _) = try self.inAGroupWithACommitWaiting()
        let landed = try self.handedInWhile { transaction, _ in
            MlsDeviceState.save(transaction: transaction, state: state, generation: 50)
            MlsStateWriter.instance(accountPeerId: self.account).takeIfBehind(transaction: transaction, accountPeerId: self.account)
        }
        XCTAssertEqual(landed, false)
        let stored = self.fixture.transaction { MlsDeviceState.load(transaction: $0) } ?? nil
        XCTAssertEqual(stored?.generation, 50, "an older device was written over the one on the disk")
    }

    /// This phone in a chat it can send to.
    private func inAChat() throws {
        let _ = try self.inAChatWithADeadDevice()
        self.seedUserChat(2)
        self.makeStateManager()
        let _ = self.fixture.wait(MlsRuntime.instance(postbox: self.fixture.postbox, accountPeerId: self.account).reload())
        self.server.always(MlsConfirmationTests.editMessage, { _ in .hold })
        self.server.always(MlsConfirmationTests.sendMessage, { _ in .hold })
    }

    private func editing() -> Signal<Void, RequestEditMessageError> {
        self.fixture.storeMessage(peerId: self.other, id: 10, timestamp: self.baseDate, authorId: self.account, text: "before", incoming: false)
        return requestEditMessage(accountPeerId: self.account, postbox: self.fixture.postbox, network: self.network, stateManager: self.stateManager, transformOutgoingMessageMedia: nil, messageMediaPreuploadManager: MessageMediaPreuploadManager(), mediaReferenceRevalidationContext: MediaReferenceRevalidationContext(), messageId: self.messageId(self.other, 10), text: "after", media: .keep, entities: nil, richText: nil, inlineStickers: [:], webpagePreviewAttribute: nil, disableUrlPreview: false, scheduleInfoAttribute: nil, invertMediaAttribute: nil)
        |> map { _ -> Void in }
    }

    func testAnEditGoesOnlyOnceItsKeyIsOnTheDisk() throws {
        try self.inAChat()
        let edit = self.editing()
        // The edit reads the message between the two.
        let read = self.stopTheDisk()
        let disposable = edit.start()
        defer { disposable.dispose() }
        let release = self.stopTheDisk()
        read()
        let early = self.asked(MlsConfirmationTests.editMessage)
        release()

        XCTAssertFalse(early, "sent with the write still waiting for the disk")
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.editMessage), "never sent")
    }

    func testAnEditSQLiteRefusedFails() throws {
        try self.inAChat()
        let edit = self.editing()
        let allow = self.refuseTheState()
        let failed = self.expectation(description: "the edit failed")
        let disposable = edit.start(error: { _ in
            failed.fulfill()
        })
        defer { disposable.dispose() }
        let early = self.asked(MlsConfirmationTests.editMessage)
        allow()

        XCTAssertFalse(early, "sent with a key that was not saved")
        self.wait(for: [failed], timeout: 10.0)
        let again = edit.start()
        defer { again.dispose() }
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.editMessage), "never sent")
    }

    func testAMessageSQLiteRefusedWaitsAndGoesLater() throws {
        try self.inAChat()
        let id = MessageId(peerId: self.other, namespace: Namespaces.Message.Local, id: 1)
        self.fixture.transaction { transaction in
            let _ = transaction.addMessages([StoreMessage(id: id, customStableId: nil, globallyUniqueId: 77, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Unsent], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: self.account, text: "hello", attributes: [OutgoingMessageInfoAttribute(uniqueId: 77, flags: [], acknowledged: false, correlationId: nil, bubbleUpEmojiOrStickersets: [], partialReference: nil)], media: [])], location: .Random)
        }
        let manager = PendingMessageManager(network: self.network, postbox: self.fixture.postbox, accountPeerId: self.account, auxiliaryMethods: StateSyncFixture.makeAuxiliaryMethods(), stateManager: self.stateManager, localInputActivityManager: PeerInputActivityManager(), messageMediaPreuploadManager: MessageMediaPreuploadManager(), revalidationContext: MediaReferenceRevalidationContext())
        let allow = self.refuseTheState()
        manager.updatePendingMessageIds([id])
        let early = self.asked(MlsConfirmationTests.sendMessage)
        allow()

        XCTAssertFalse(early, "sent with a key that was not saved")
        MlsRuntime.letWaitingTryAgain()
        XCTAssertTrue(self.server.waitForRequest(MlsConfirmationTests.sendMessage), "never sent")
        withExtendedLifetime(manager) {}
    }
}
