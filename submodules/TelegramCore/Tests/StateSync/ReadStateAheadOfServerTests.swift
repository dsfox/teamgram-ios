import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import TelegramApi
@testable import TelegramCore

/// Issue #305: this phone holds a private chat read further than the server does, while the server still counts a
/// message unread. The read was never sent: a pending `.Push` shares the chat's one slot in the synchronization table
/// with the `.Validate` the replay sets (`.ResetReadState` behind the local mark, `updateReadHistoryInbox`), and is
/// overwritten. Validation then answered `.retry` for as long as the server stayed behind - which it does, since
/// nobody tells it - and the manager restarts a retried operation at once: `messages.getHistory` and
/// `messages.getPeerDialogs` about forty times a second (28 and 30 Nov, two phones, thousands of pairs each).
/// Validation now sends the local mark once and looks again; behind after that, the server's state is taken.
final class ReadStateAheadOfServerTests: StateSyncTestCase {
    private let userId: Int64 = 401
    private let getHistory = "messages.getHistory"
    private let readHistory = "messages.readHistory"

    private func seedChatReadAheadOfServer() -> PeerId {
        self.launchIdle()
        let user = self.seedUserChat(self.userId)
        for id: Int32 in 1 ... 5 {
            self.fixture.storeMessage(peerId: user, id: id, timestamp: self.baseDate + id, authorId: user, text: "m\(id)")
        }
        self.fixture.seedReadState(peerId: user, maxIncomingReadId: 5, maxOutgoingReadId: 0, maxKnownId: 5, count: 0)
        self.server.always(Name.getDifference, { _ in .result(StateSyncApi.differenceEmpty(date: self.baseDate + 1, seq: 10)) })
        return user
    }

    private func answerValidation(readInboxMaxId: Int32, unreadCount: Int32) {
        self.server.on(self.getHistory, .result(StateSyncApi.messages([self.incomingMessage(5, from: self.userId)])))
        self.server.on(Name.getPeerDialogs, .result(StateSyncApi.peerDialogs(
            dialogs: [StateSyncApi.dialog(peer: StateSyncApi.peerUser(self.userId), topMessage: 5, readInboxMaxId: readInboxMaxId, unreadCount: unreadCount)],
            messages: [self.incomingMessage(5, from: self.userId)],
            state: StateSyncApi.state(pts: 100, qts: 5, date: self.baseDate + 1, seq: 10)
        )))
    }

    private func answerRead() {
        self.server.on(self.readHistory, .result(Api.messages.AffectedMessages.affectedMessages(.init(pts: 101, ptsCount: 1))))
    }

    /// True when validation completes, false when it asks to be retried.
    private func validate(_ peerId: PeerId) -> Bool? {
        let outcome = synchronizePeerReadState(network: self.network, postbox: self.fixture.postbox, stateManager: self.stateManager, peerId: peerId, push: false, validate: true)
        |> map { _ -> Bool in true }
        |> then(Signal<Bool, PeerReadStateValidationError>.single(true))
        |> `catch` { _ -> Signal<Bool, NoError> in .single(false) }
        |> take(1)
        return self.fixture.wait(outcome)
    }

    private func cloudReadState(_ peerId: PeerId) -> PeerReadState? {
        return self.fixture.transaction { transaction -> PeerReadState? in
            return transaction.getPeerReadStates(peerId)?.first(where: { $0.0 == Namespaces.Message.Cloud })?.1
        } ?? nil
    }

    private var readRequests: [ScriptedRequest] {
        return self.server.requests.filter { $0.name == self.readHistory }
    }

    func testAReadTheServerNeverGotIsSentAndTheChatSettles() {
        let user = self.seedChatReadAheadOfServer()
        self.answerValidation(readInboxMaxId: 4, unreadCount: 1)
        self.answerRead()
        self.answerValidation(readInboxMaxId: 5, unreadCount: 0)

        XCTAssertEqual(self.validate(user), true, "validation asked to be retried: the loop of #305")
        XCTAssertEqual(self.readRequests.map(\.payload), [Api.functions.messages.readHistory(peer: .inputPeerUser(.init(userId: self.userId, accessHash: 1)), maxId: 5).1.makeData()])
        XCTAssertEqual(self.cloudReadState(user), .idBased(maxIncomingReadId: 5, maxOutgoingReadId: 0, maxKnownId: 5, count: 0, markedUnread: false))
    }

    /// The server keeps its state after hearing ours: it is the authority, and the chat shows its unread message
    /// again rather than asking forever.
    func testAServerThatStaysBehindAfterTheReadWins() {
        let user = self.seedChatReadAheadOfServer()
        self.answerValidation(readInboxMaxId: 4, unreadCount: 1)
        self.answerRead()
        self.answerValidation(readInboxMaxId: 4, unreadCount: 1)

        XCTAssertEqual(self.validate(user), true, "validation asked to be retried: the loop of #305")
        XCTAssertEqual(self.readRequests.count, 1)
        XCTAssertEqual(self.cloudReadState(user), .idBased(maxIncomingReadId: 4, maxOutgoingReadId: 0, maxKnownId: 5, count: 1, markedUnread: false))
    }

    /// A server with nothing unread has caught up whatever its mark: nothing is sent.
    func testAServerWithNothingUnreadIsTakenAsItIs() {
        let user = self.seedChatReadAheadOfServer()
        self.answerValidation(readInboxMaxId: 4, unreadCount: 0)

        XCTAssertEqual(self.validate(user), true)
        XCTAssertTrue(self.readRequests.isEmpty)
        XCTAssertEqual(self.cloudReadState(user), .idBased(maxIncomingReadId: 4, maxOutgoingReadId: 0, maxKnownId: 5, count: 0, markedUnread: false))
    }
}
