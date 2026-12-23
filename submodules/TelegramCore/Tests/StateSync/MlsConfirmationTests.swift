import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import MlsCore
@testable import TelegramApi
@testable import TelegramCore

/// The server forgets an invitation or a change to a group once this phone confirms it, so nothing is
/// confirmed before the state that holds it is on the disk (#361). Real MLS on both sides, the real writer
/// and Postbox, and a scripted server.
final class MlsConfirmationTests: StateSyncTestCase {
    private static let getCommits = "mls.getCommits"
    private static let confirmCommits = "mls.confirmCommits"
    private static let getWelcomes = "mls.getWelcomes"
    private static let confirmWelcomes = "mls.confirmWelcomes"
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
}
