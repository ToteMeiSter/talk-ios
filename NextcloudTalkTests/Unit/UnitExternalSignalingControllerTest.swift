//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
@testable import NextcloudTalk

private final class LeaveRecordingDelegate: NSObject, NCExternalSignalingControllerDelegate {
    var leftSessions = [[String]]()

    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceivedSignalingMessage signalingMessageDict: [AnyHashable: Any]) {}
    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceivedParticipantListMessage participantListMessageDict: [AnyHashable: Any]) {}
    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceiveLeaveOfSessions sessionIds: [String]) {
        leftSessions.append(sessionIds)
    }
    func externalSignalingControllerShouldRejoinCall(_ externalSignalingController: NCExternalSignalingController) {}
    func externalSignalingControllerWillRejoinCall(_ externalSignalingController: NCExternalSignalingController) {}
    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, shouldSwitchToCall roomToken: String) {}
}

// Covers `joinedRoomToken`, the state the chat relay is gated on: the signaling server only relays
// the room our session actually joined, so anything else (a capability, `currentRoom`) is not enough.
final class UnitExternalSignalingControllerTest: TestBaseRealm {

    private var signalingController: NCExternalSignalingController!

    override func setUpWithError() throws {
        try super.setUpWithError()

        let account = NCDatabaseManager.sharedInstance().activeAccount()
        signalingController = NCExternalSignalingController(account: account, serverUrl: TestConstants.server, ticket: "fakeTicket")

        // Make the controller inert: without a websocket the delegate callbacks of the failing
        // connection attempt are ignored, so nothing reconnects underneath the assertions.
        signalingController.disconnect()
        drainMainQueue()
    }

    // MARK: - Helper

    private func drainMainQueue() {
        let exp = expectation(description: "\(#function)\(#line)")
        DispatchQueue.main.async { exp.fulfill() }
        waitForExpectations(timeout: TestConstants.timeoutShort, handler: nil)
    }

    private func helloMessage(withSessionId sessionId: String, features: [String] = ["mcu", "chat-relay"]) -> [AnyHashable: Any] {
        return [
            "type": "hello",
            "id": "1",
            "hello": [
                "sessionid": sessionId,
                "resumeid": "fakeResumeId",
                "server": [
                    "version": "2.0.0",
                    "features": features
                ]
            ]
        ]
    }

    private func roomMessage(withRoomToken roomToken: String) -> [AnyHashable: Any] {
        return ["type": "room", "room": ["roomid": roomToken]]
    }

    // MARK: - Tests

    func testJoinedRoomTokenIsOnlySetOnceTheRoomIsAcked() throws {
        XCTAssertNil(signalingController.joinedRoomToken)

        // Knowing the chat relay is supported does not mean we are in any room yet
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        XCTAssertTrue(signalingController.hasChatRelay)
        XCTAssertNil(signalingController.joinedRoomToken)

        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")
    }

    func testLeavingTheRoomClearsTheJoinedRoomToken() throws {
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")

        // The server acks leaving a room with an empty roomid
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: ""))
        XCTAssertNil(signalingController.joinedRoomToken)
    }

    func testDisconnectingClearsTheJoinedRoomToken() throws {
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")

        // Unlike `currentRoom`, which survives a reconnect on purpose so we can re-join, the joined
        // room has to be cleared: the new connection is in no room until the server acks the re-join
        signalingController.resetWebSocket()
        XCTAssertNil(signalingController.joinedRoomToken)
        XCTAssertEqual(signalingController.currentRoom, "joinedToken")
    }

    func testNewSessionIsNotConsideredJoinedUntilItRejoined() throws {
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")

        // We could not resume the session, so the server created a new one which is in no room yet
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-2"))
        XCTAssertNil(signalingController.joinedRoomToken)

        // ... until the re-join is acked
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")

        drainMainQueue()
    }

    func testResumedSessionIsStillConsideredJoined() throws {
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))

        signalingController.resetWebSocket()
        XCTAssertNil(signalingController.joinedRoomToken)

        // The session was resumed (same session id), so the server kept us in the room and replays
        // the messages we missed while being disconnected. No re-join and no room ack follows here.
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")

        drainMainQueue()
    }

    func testNewSessionDropsParticipantsOfTheOldSession() throws {
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        signalingController.processRoomEvent(eventDict: ["target": "room", "type": "join", "join": [["sessionid": "other-old", "userid": "other"]]])
        XCTAssertNotNil(signalingController.getParticipant(fromSessionId: "other-old"))

        // Resumed: the server kept us in the room, so the participants stay
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        XCTAssertNotNil(signalingController.getParticipant(fromSessionId: "other-old"))

        // Not resumed: the old session and what we knew about its room are gone. The re-join of the same
        // room does not change `currentRoom`, so the room message alone would keep the old entries.
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-2"))
        XCTAssertNil(signalingController.getParticipant(fromSessionId: "other-old"))

        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        signalingController.processRoomEvent(eventDict: ["target": "room", "type": "join", "join": [["sessionid": "other-new", "userid": "other"]]])
        XCTAssertNil(signalingController.getParticipant(fromSessionId: "other-old"))
        XCTAssertNotNil(signalingController.getParticipant(fromSessionId: "other-new"))

        drainMainQueue()
    }

    func testAlreadyJoinedErrorIsTreatedAsJoined() throws {
        signalingController.roomMessageReceived(messageDict: roomMessage(withRoomToken: "joinedToken"))
        signalingController.resetWebSocket()
        XCTAssertNil(signalingController.joinedRoomToken)

        // The server tells us we are still in the room. No room message follows in this case, so
        // without handling it here the relay would never be armed again for this room.
        let errorMessage: [AnyHashable: Any] = [
            "type": "error",
            "id": "2",
            "error": [
                "code": "already_joined",
                "details": ["room": ["roomid": "joinedToken"]]
            ]
        ]

        signalingController.errorResponseReceived(messageDict: errorMessage)
        XCTAssertEqual(signalingController.joinedRoomToken, "joinedToken")
    }

    func testSimulcastFeatureIsParsedFromHello() throws {
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1"))
        XCTAssertFalse(signalingController.hasSimulcast)

        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-1", features: ["mcu", "simulcast"]))
        XCTAssertTrue(signalingController.hasSimulcast)

        drainMainQueue()
    }

    func testSelectStreamMessageAlwaysRequestsTheHighestTemporalLayer() throws {
        let message = NCSelectStreamMessage(from: "own", to: "remote", sid: "1234", roomType: kRoomTypeVideo, quality: .low)
        let functionDict = message.functionDict()

        XCTAssertEqual(functionDict["type"] as? String, "selectStream")
        XCTAssertEqual(functionDict["to"] as? String, "remote")
        XCTAssertEqual(functionDict["roomType"] as? String, "video")

        let payload = try XCTUnwrap(functionDict["payload"] as? [AnyHashable: Any])
        XCTAssertEqual(payload["substream"] as? Int, 0)
        XCTAssertEqual(payload["temporal"] as? Int, 2)
    }

    // MARK: - Leave events

    func testLeaveForwardsOtherSessionsToTheDelegateButNotTheOwnSession() throws {
        let delegate = LeaveRecordingDelegate()
        signalingController.delegate = delegate
        signalingController.helloResponseReceived(messageDict: helloMessage(withSessionId: "session-own"))

        // "session-a" is not in the participants map, the call still needs to hear about it
        signalingController.processRoomEvent(eventDict: ["type": "leave", "leave": ["session-own", "session-a"]])
        XCTAssertEqual(delegate.leftSessions, [["session-a"]])

        // Only the own session left: nothing to tell the call
        signalingController.processRoomEvent(eventDict: ["type": "leave", "leave": ["session-own"]])
        XCTAssertEqual(delegate.leftSessions.count, 1)

        drainMainQueue()
    }

    func testLeaveRemovesSessionsListedAfterAnUnknownSession() throws {
        signalingController.processRoomEvent(eventDict: ["type": "join", "join": [
            ["sessionid": "session-a", "userid": "user-a"],
            ["sessionid": "session-b", "userid": "user-b"]
        ]])
        XCTAssertEqual(signalingController.participantsMap.count, 2)

        signalingController.processRoomEvent(eventDict: ["type": "leave", "leave": ["session-unknown", "session-a", "session-b"]])
        XCTAssertTrue(signalingController.participantsMap.isEmpty)
    }

    // MARK: - Control messages

    // Content of a "control" message as sent by web, its data has no type
    private func forceMuteControlMessage(fromSessionId: String, peerId: String) -> [AnyHashable: Any] {
        return [
            "sender": ["type": "session", "sessionid": fromSessionId],
            "data": ["action": "forceMute", "peerId": peerId]
        ]
    }

    func testControlMessageWithoutTypeIsForwardedToDelegate() throws {
        let delegate = SignalingControllerDelegateMock()
        signalingController.delegate = delegate

        signalingController.messageReceived(messageDict: forceMuteControlMessage(fromSessionId: "moderator", peerId: "own"))

        XCTAssertEqual(delegate.receivedSignalingMessages.count, 1)
    }

    func testForceMuteControlMessageIsParsed() throws {
        let messageDict = forceMuteControlMessage(fromSessionId: "moderator", peerId: "own")
        let message = NCSignalingMessage.messageFromExternalSignalingJSONDictionary(messageDict)
        let controlMessage = try XCTUnwrap(message as? NCControlMessage)

        XCTAssertEqual(controlMessage.messageType(), .control)
        XCTAssertEqual(controlMessage.from, "moderator")
        XCTAssertEqual(controlMessage.payload["action"] as? String, "forceMute")
        XCTAssertEqual(controlMessage.payload["peerId"] as? String, "own")
    }
}

private class SignalingControllerDelegateMock: NSObject, NCExternalSignalingControllerDelegate {
    var receivedSignalingMessages = [[AnyHashable: Any]]()

    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceivedSignalingMessage signalingMessageDict: [AnyHashable: Any]) {
        receivedSignalingMessages.append(signalingMessageDict)
    }

    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceivedParticipantListMessage participantListMessageDict: [AnyHashable: Any]) {}
    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, didReceiveLeaveOfSessions sessionIds: [String]) {}
    func externalSignalingControllerShouldRejoinCall(_ externalSignalingController: NCExternalSignalingController) {}
    func externalSignalingControllerWillRejoinCall(_ externalSignalingController: NCExternalSignalingController) {}
    func externalSignalingController(_ externalSignalingController: NCExternalSignalingController, shouldSwitchToCall roomToken: String) {}
}
