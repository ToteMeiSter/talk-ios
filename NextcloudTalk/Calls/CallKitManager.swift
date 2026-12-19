//
// SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import CallKit
import AVFoundation

public extension NSNotification.Name {
    static let CallKitManagerDidAnswerCall = NSNotification.Name("CallKitManagerDidAnswerCallNotification")
    static let CallKitManagerDidEndCall = NSNotification.Name("CallKitManagerDidEndCallNotification")
    static let CallKitManagerDidStartCall = NSNotification.Name("CallKitManagerDidStartCallNotification")
    static let CallKitManagerDidChangeAudioMute = NSNotification.Name("CallKitManagerDidChangeAudioMuteNotification")
    static let CallKitManagerWantsToUpgradeToVideoCall = NSNotification.Name("CallKitManagerWantsToUpgradeToVideoCall")
    static let CallKitManagerDidFailRequestingCallTransaction = NSNotification.Name("CallKitManagerDidFailRequestingCallTransaction")
}

@objcMembers
public class CallKitCall: NSObject {

    public var uuid: UUID?
    public var token: String?
    public var displayName: String?
    public var accountId: String?
    public var notificationId: Int = 0
    public var update: CXCallUpdate?
    public var reportedWhileInCall: Bool = false
    public var isRinging: Bool = false
    public var initiator: Bool = false
    public var silentCall: Bool = false
    public var recordingConsent: Bool = false
}

@objcMembers
public class CallKitManager: NSObject, CXProviderDelegate {

    static let shared = CallKitManager()

    @available(*, renamed: "shared")
    static func sharedInstance() -> CallKitManager {
        return CallKitManager.shared
    }

    private static let maxRingingTimeSeconds: TimeInterval = 45.0
    private static let checkCallStateEverySeconds: TimeInterval = 2.0

    public var calls: [UUID: CallKitCall] = [:] // uuid -> callKitCall
    private var hangUpTimers: [UUID: Timer] = [:] // uuid -> hangUpTimer
    private var callStateTimers: [UUID: Timer] = [:] // uuid -> callStateTimer

    private var provider: CXProvider
    private lazy var callController = CXCallController()

    private var startCallRetried: Bool = false
    private var deletedNotifications = CallKitDeletedNotifications()

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.includesCallsInRecents = NCUserDefaults.includeCallsInRecents()
        configuration.supportedHandleTypes = [.phoneNumber, .emailAddress, .generic]
        configuration.iconTemplateImageData = UIImage(named: "app-logo-callkit")?.pngData()

        let provider = CXProvider(configuration: configuration)
        self.provider = provider

        super.init()

        provider.setDelegate(self, queue: nil)
    }

    public class func isCallKitAvailable() -> Bool {
        if NCUtils.isiOSAppOnMac() {
            // There's currently no support for CallKit when running on MacOS.
            // If this is enabled on MacOS, there's no audio, because we fail to retrieve
            // the streams from CallKit. Tested with MacOS 12 & 13.
            return false
        }

        // CallKit should be deactivated in China as requested by Apple
        return Locale.current.regionCode != "CN"
    }

    // MARK: - Utils

    private func defaultCallUpdate() -> CXCallUpdate {
        let update = CXCallUpdate()
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        update.hasVideo = false

        return update
    }

    private func call(forToken token: String) -> CallKitCall? {
        for call in self.calls.values where call.token == token {
            return call
        }

        return nil
    }

    public func hasCall(forToken token: String) -> Bool {
        return self.call(forToken: token) != nil
    }

    private func ringingCall(forToken token: String, withAccountId accountId: String) -> CallKitCall? {
        return self.calls.values.first { $0.isRinging && $0.token == token && $0.accountId == accountId }
    }

    private func isInCall(_ token: String, withAccountId accountId: String) -> Bool {
        if self.calls.values.contains(where: { !$0.isRinging && $0.token == token && $0.accountId == accountId }) {
            return true
        }

        guard let callViewController = NCRoomsManager.shared.callViewController else { return false }

        return callViewController.room.token == token && callViewController.account.accountId == accountId
    }

    private func answerCall(_ call: CallKitCall) {
        guard let callUUID = call.uuid else { return }

        NCLog.log("Answering ringing call for token \(call.token ?? "(null)") instead of starting a new one")

        let transaction = CXTransaction(action: CXAnswerCallAction(call: callUUID))
        self.callController.request(transaction) { error in
            if let error {
                NCLog.log("Answering ringing call failed with: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Actions

    public func setIncludeInRecents(toValue value: Bool) {
        self.provider.configuration.includesCallsInRecents = value
    }

    public func reportIncomingCall(_ token: String, withDisplayName displayName: String, forAccountId accountId: String, notificationId: Int = 0, completion: @escaping () -> Void) {
        var protectedDataAvailable = "available"

        if !UIApplication.shared.isProtectedDataAvailable {
            protectedDataAvailable = "unavailable"
        }

        NCLog.log("Report incoming call for token \(token). Protected data is \(protectedDataAvailable)")

        // The "delete" push for this call arrived before the VoIP push. A call still needs to be reported to CallKit,
        // but without closing the chat or switching the account.
        if notificationId != 0, self.deletedNotifications.contains(notificationId, accountId: accountId) {
            self.reportAndEndDeletedIncomingCall(token, forAccountId: accountId)
            return
        }

        // Don't ring for a call we're already in
        if self.isInCall(token, withAccountId: accountId) {
            self.reportAndEndIncomingCallAnsweredElsewhere(token, withDisplayName: displayName, forAccountId: accountId, completion: completion)
            return
        }

        let ongoingCalls = !self.calls.isEmpty
        let activeAccount = NCDatabaseManager.sharedInstance().activeAccount()

        // If the app is not active (e.g. in background) and there is an open chat
        let isAppActive = UIApplication.shared.applicationState == .active
        if !isAppActive, let chatViewController = NCRoomsManager.shared.chatViewController {
            // Leave the chat so it doesn't try to join the chat conversation when the app becomes active.
            chatViewController.leaveChat()
            NCUserInterfaceController.sharedInstance().presentConversationsList()
        }

        // If the incoming call is from a different account
        if activeAccount.accountId != accountId {
            if ongoingCalls {
                // If there is an ongoing call then show a local notification
                self.reportAndCancelIncomingCall(token, forAccountId: accountId, withLocalNotificationType: .cancelledCall, completion: completion)
                return
            } else {
                // Change accounts if there are no ongoing calls
                NCSettingsController.sharedInstance().setActiveAccountWithAccountId(accountId)
            }
        }

        CallAccountMemory.remember(token: token, accountId: accountId)

        let update = self.defaultCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: token)
        update.localizedCallerName = displayName

        let callUUID = UUID()
        let call = CallKitCall()
        call.uuid = callUUID
        call.token = token
        call.displayName = displayName
        call.accountId = accountId
        call.notificationId = notificationId
        call.update = update
        call.reportedWhileInCall = ongoingCalls
        call.isRinging = true

        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            defer { completion() }

            guard let self else { return }

            if let error {
                NCLog.log("Report incoming call for token \(token) with UUID \(callUUID) failed with \(error.localizedDescription)")

                // The call is not shown by CallKit (e.g. Focus or block list), so tell the user about the missed call
                if CallKitReportFailure.shouldNotifyUser(about: error) {
                    if let room = NCDatabaseManager.sharedInstance().room(withToken: token, forAccountId: accountId) {
                        call.displayName = room.displayName
                    }

                    self.presentMissedCallNotification(for: call)
                }

                return
            }

            // Add call to calls array
            self.calls[callUUID] = call

            // Add hangUpTimer to timers array
            let hangUpTimer = Timer.scheduledTimer(withTimeInterval: CallKitManager.maxRingingTimeSeconds, repeats: false) { [weak self] _ in
                self?.endCallWithMissedCallNotification(for: call)
            }
            self.hangUpTimers[callUUID] = hangUpTimer

            // Add callStateTimer to timers array
            let callStateTimer = Timer.scheduledTimer(withTimeInterval: CallKitManager.checkCallStateEverySeconds, repeats: false) { [weak self] _ in
                self?.checkCallState(for: call)
            }
            self.callStateTimers[callUUID] = callStateTimer

            // Get call info from server
            self.getCallInfo(for: call)
        }
    }

    /// Ends ringing calls whose server notification was removed (`delete`, `delete-multiple`, `delete-all` push).
    /// Only calls that are still ringing are ended, an answered or running call (also of the same room) is not touched.
    public func cancelIncomingCalls(forDeletePushNotification pushNotification: NCPushNotification) {
        let notificationIds: [Int]?

        switch pushNotification.type {
        case .delete:
            notificationIds = [pushNotification.notificationId]
        case .deleteMultiple:
            notificationIds = (pushNotification.notificationIds as? [NSNumber])?.map { $0.intValue } ?? []
        case .deleteAll:
            notificationIds = nil
        default:
            return
        }

        let accountId = pushNotification.accountId

        if let notificationIds {
            self.deletedNotifications.record(notificationIds, accountId: accountId)
        }

        for uuid in CallKitCallCancellation.uuidsToCancel(in: self.calls, accountId: accountId, notificationIds: notificationIds) {
            NCLog.log("Ending incoming call \(uuid) because of a delete push notification")
            self.endRemotelyCancelledCall(withUUID: uuid)
        }
    }

    private func reportAndEndDeletedIncomingCall(_ token: String, forAccountId accountId: String) {
        NCLog.log("Incoming call for token \(token) was already deleted on the server, ending it")

        let callUUID = UUID()
        let call = CallKitCall()
        call.uuid = callUUID
        call.token = token
        call.accountId = accountId
        let update = self.defaultCallUpdate()
        call.update = update

        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            guard let self else { return }

            if let error {
                NCLog.log("Report deleted incoming call for token \(token) with UUID \(callUUID) failed with \(error.localizedDescription)")
                return
            }

            self.calls[callUUID] = call
            self.endRemotelyCancelledCall(withUUID: callUUID)
        }
    }

    /// Ends a call that was cancelled on the server side. In contrast to `endCall(withUUID:)` this is reported to CallKit
    /// as a remote event and does not post `CallKitManagerDidEndCall`, so a running call of the same room is not hung up.
    private func endRemotelyCancelledCall(withUUID uuid: UUID) {
        guard let call = self.calls[uuid] else { return }

        call.isRinging = false
        self.stopCallStateTimer(forCallUUID: uuid)
        self.stopHangUpTimer(forCallUUID: uuid)
        self.calls.removeValue(forKey: uuid)

        // The push can't tell "answered elsewhere" from "dismissed elsewhere", the first one is the common case
        self.provider.reportCall(with: uuid, endedAt: nil, reason: .answeredElsewhere)
    }

    private func reportAndCancelIncomingCall(_ token: String, forAccountId accountId: String, withLocalNotificationType notificationType: NCLocalNotificationType, completion: @escaping () -> Void) {
        NCLog.log("Report and cancel incoming call for token \(token).")

        let update = self.defaultCallUpdate()
        let callUUID = UUID()
        let call = CallKitCall()
        call.uuid = callUUID
        call.token = token
        call.accountId = accountId
        call.update = update

        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            defer { completion() }

            guard let self else { return }

            if let error {
                NCLog.log("Report incoming call for token \(token) with UUID \(callUUID) failed with \(error.localizedDescription)")

                // Without CallKit the user would not see why the call was cancelled, show the notification directly
                if CallKitReportFailure.shouldNotifyUser(about: error) {
                    let userInfo: [String: Any] = [
                        "roomToken": token,
                        "localNotificationType": notificationType.rawValue,
                        "accountId": accountId
                    ]

                    NCNotificationController.sharedInstance().show(notificationType, withUserInfo: userInfo)
                }

                return
            }

            self.calls[callUUID] = call

            let userInfo: [String: Any] = [
                "roomToken": token,
                "localNotificationType": notificationType.rawValue,
                "accountId": accountId
            ]

            NCNotificationController.sharedInstance().show(notificationType, withUserInfo: userInfo)
            self.endCall(withUUID: callUUID)
        }
    }

    private func reportAndEndIncomingCallAnsweredElsewhere(_ token: String, withDisplayName displayName: String, forAccountId accountId: String, completion: @escaping () -> Void) {
        NCLog.log("Report and end incoming call for token \(token) for account \(accountId), already in that call.")

        let update = self.defaultCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: token)
        update.localizedCallerName = NCDatabaseManager.sharedInstance().room(withToken: token, forAccountId: accountId)?.displayName ?? displayName
        let callUUID = UUID()

        // PushKit requires reporting the call; reportCall(endedAt:) ends it without a CXEndCallAction
        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            defer { completion() }

            if let error {
                NCLog.log("Report incoming call for token \(token) for account \(accountId) with UUID \(callUUID) failed with \(error.localizedDescription)")
                return
            }

            self?.provider.reportCall(with: callUUID, endedAt: nil, reason: .answeredElsewhere)
        }
    }

    public func reportIncomingCallForNonCallKitDevices(withPushNotification pushNotification: NCPushNotification, completion: @escaping () -> Void) {
        NCLog.log("Report incoming call for non callkit device for token \(pushNotification.roomToken).")

        let update = self.defaultCallUpdate()
        let callUUID = UUID()
        let call = CallKitCall()
        call.uuid = callUUID
        call.token = pushNotification.roomToken
        call.accountId = pushNotification.accountId
        call.update = update

        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            defer { completion() }

            guard let self else { return }

            if let error {
                NCLog.log("Report incoming call for non-callkit devices for token \(pushNotification.roomToken) with UUID \(callUUID) failed with \(error.localizedDescription)")

                // Show the incoming call as a plain local notification instead
                if CallKitReportFailure.shouldNotifyUser(about: error) {
                    NCNotificationController.sharedInstance().showLocalNotificationForIncomingCall(withPushNotificaion: pushNotification)
                }

                return
            }

            self.calls[callUUID] = call
            NCNotificationController.sharedInstance().showLocalNotificationForIncomingCall(withPushNotificaion: pushNotification)
            self.endCall(withUUID: callUUID)
        }
    }

    public func reportIncomingCallForOldAccount(completion: @escaping () -> Void) {
        NCLog.log("Report incoming call for old account.")

        let update = self.defaultCallUpdate()
        update.localizedCallerName = NSLocalizedString("Old account", comment: "Will be used as the caller name when a VoIP notification can't be decrypted")

        let callUUID = UUID()
        let call = CallKitCall()
        call.uuid = callUUID
        call.update = update

        self.provider.reportNewIncomingCall(with: callUUID, update: update) { [weak self] error in
            defer { completion() }

            guard let self else { return }

            if let error {
                NCLog.log("Report incoming call for old account with UUID \(callUUID) failed with \(error.localizedDescription)")

                // There is no data about the call (the push could not be decrypted), only tell the user that a call was received
                if CallKitReportFailure.shouldNotifyUser(about: error) {
                    let userInfo: [String: Any] = ["localNotificationType": NCLocalNotificationType.callFromOldAccount.rawValue]
                    NCNotificationController.sharedInstance().show(.callFromOldAccount, withUserInfo: userInfo)
                }

                return
            }

            self.calls[callUUID] = call
            let userInfo: [String: Any] = ["localNotificationType": NCLocalNotificationType.callFromOldAccount.rawValue]
            NCNotificationController.sharedInstance().show(.callFromOldAccount, withUserInfo: userInfo)
            self.endCall(withUUID: callUUID)
        }
    }

    private func getCallInfo(for call: CallKitCall) {
        guard let token = call.token, let accountId = call.accountId else { return }

        if let room = NCDatabaseManager.sharedInstance().room(withToken: token, forAccountId: accountId) {
            self.updateCall(call, withDisplayName: room.displayName)
        }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId) else { return }

        NCAPIController.sharedInstance().getRoom(forAccount: account, withToken: token) { [weak self] roomDict, error in
            guard let self, error == nil else { return }

            if let room = NCRoom(dictionary: roomDict, andAccountId: accountId) {
                self.updateCall(call, withDisplayName: room.displayName)
            }

            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.callFlags, forAccountId: accountId) {
                let callFlagRaw = roomDict?["callFlag"] as? Int ?? 0
                let callFlag = CallFlag(rawValue: callFlagRaw)

                if callFlag.isEmpty {
                    self.presentMissedCallNotification(for: call)
                    self.endCall(withUUID: call.uuid)
                } else if CallVideoPolicy.callType(callFlag: callFlag, hasCallFlagsCapability: true) == .video {
                    self.updateCall(call, hasVideo: true)
                }
            }
        }
    }

    private func updateCall(_ call: CallKitCall, withDisplayName displayName: String) {
        guard let uuid = call.uuid, let update = call.update else { return }

        call.displayName = displayName
        update.localizedCallerName = displayName

        self.provider.reportCall(with: uuid, updated: update)
    }

    private func updateCall(_ call: CallKitCall, hasVideo: Bool) {
        guard let uuid = call.uuid, let update = call.update else { return }

        update.hasVideo = hasVideo

        self.provider.reportCall(with: uuid, updated: update)
    }

    public func changeHasVideo(_ hasVideo: Bool, forCall token: String) {
        guard let call = self.call(forToken: token) else { return }

        self.updateCall(call, hasVideo: hasVideo)
    }

    private func stopHangUpTimer(forCallUUID uuid: UUID) {
        if let hangUpTimer = self.hangUpTimers[uuid] {
            hangUpTimer.invalidate()
            self.hangUpTimers.removeValue(forKey: uuid)
        }
    }

    private func stopCallStateTimer(forCallUUID uuid: UUID) {
        if let callStateTimer = self.callStateTimers[uuid] {
            callStateTimer.invalidate()
            self.callStateTimers.removeValue(forKey: uuid)
        }
    }

    private func endCallWithMissedCallNotification(for call: CallKitCall) {
        self.presentMissedCallNotification(for: call)
        self.endCall(withUUID: call.uuid)
    }

    private func presentMissedCallNotification(for call: CallKitCall?) {
        guard let call, let token = call.token, let accountId = call.accountId else { return }

        let userInfo: [String: Any] = [
            "roomToken": token,
            "displayName": call.displayName,
            "localNotificationType": NCLocalNotificationType.missedCall.rawValue,
            "accountId": accountId
        ]

        NCNotificationController.sharedInstance().show(.missedCall, withUserInfo: userInfo)
    }

    private func checkCallState(for call: CallKitCall) {
        guard let accountId = call.accountId else { return }

        if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.callNotificationState, forAccountId: accountId) {
            self.checkCallStateWithStateApi(for: call)
        } else {
            self.checkCallStateWithPeers(for: call)
        }
    }

    private func checkCallStateWithStateApi(for call: CallKitCall) {
        guard let token = call.token, let accountId = call.accountId else { return }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId) else { return }

        NCAPIController.sharedInstance().getCallNotificationState(for: account, forRoom: token) { [weak self] state in
            guard let self else { return }

            // Make sure call is still ringing at this point to avoid a race-condition between answering the call on this device and the API callback
            if !call.isRinging {
                return
            }

            if state == .roomNotFound {
                // The conversation was not found for this participant
                // Mostlikely the conversation was removed while an incoming call was ongoing
                self.endCall(withUUID: call.uuid)
                return
            } else if state == .missedCall {
                // No one is in the call, we can hang up and show missed call notification
                self.presentMissedCallNotification(for: call)
                self.endCall(withUUID: call.uuid)
                return
            } else if state == .participantJoined {
                // Account is already in the call (on this or a different device) -> no need to keep ringing
                self.endCall(withUUID: call.uuid)
                return
            }

            // Reschedule next check
            if let uuid = call.uuid {
                let callStateTimer = Timer.scheduledTimer(withTimeInterval: CallKitManager.checkCallStateEverySeconds, repeats: false) { [weak self] _ in
                    self?.checkCallState(for: call)
                }
                self.callStateTimers[uuid] = callStateTimer
            }
        }
    }

    private func checkCallStateWithPeers(for call: CallKitCall) {
        guard let token = call.token, let accountId = call.accountId else { return }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId) else { return }

        NCAPIController.sharedInstance().getPeersForCall(inRoom: token, forAccount: account) { [weak self] peers, error, statusCode in
            guard let self else { return }

            // Make sure call is still ringing at this point to avoid a race-condition between answering the call on this device and the API callback
            if !call.isRinging {
                return
            }

            if statusCode == 404 {
                // The conversation was not found for this participant
                // Mostlikely the conversation was removed while an incoming call was ongoing
                self.endCall(withUUID: call.uuid)
                return
            }

            let peers = peers ?? []

            if error == nil, peers.isEmpty {
                // No one is in the call, we can hang up and show missed call notification
                self.presentMissedCallNotification(for: call)
                self.endCall(withUUID: call.uuid)
                return
            }

            for user in peers {
                let userId = user["actorId"] as? String
                let isUserActorType = (user["actorType"] as? String) == "users"

                if account.userId == userId, isUserActorType {
                    // Account is already in a call (answered the call on a different device) -> no need to keep ringing
                    self.endCall(withUUID: call.uuid)
                    return
                }
            }

            // Reschedule next check
            if let uuid = call.uuid {
                let callStateTimer = Timer.scheduledTimer(withTimeInterval: CallKitManager.checkCallStateEverySeconds, repeats: false) { [weak self] _ in
                    self?.checkCallState(for: call)
                }
                self.callStateTimers[uuid] = callStateTimer
            }
        }
    }

    public func startCall(_ token: String, withVideoEnabled videoEnabled: Bool, andDisplayName displayName: String, asInitiator initiator: Bool, silently: Bool, recordingConsent: Bool, withAccountId accountId: String) {
        CallAccountMemory.remember(token: token, accountId: accountId)

        if !CallKitManager.isCallKitAvailable() {
            let userInfo: [String: Any] = [
                "roomToken": token,
                "isVideoEnabled": videoEnabled,
                "initiator": initiator,
                "silentCall": silently,
                "recordingConsent": recordingConsent,
                "accountId": accountId
            ]

            NotificationCenter.default.post(name: .CallKitManagerDidStartCall, object: self, userInfo: userInfo)
            return
        }

        // Join the call that's already ringing instead of starting a new one
        if let ringingCall = self.ringingCall(forToken: token, withAccountId: accountId) {
            self.answerCall(ringingCall)
            return
        }

        // Start a new call
        if self.calls.isEmpty {
            let update = self.defaultCallUpdate()
            let handle = CXHandle(type: .generic, value: token)
            update.remoteHandle = handle
            update.localizedCallerName = displayName
            update.hasVideo = videoEnabled

            let callUUID = UUID()
            let call = CallKitCall()
            call.uuid = callUUID
            call.token = token
            call.displayName = displayName
            call.accountId = accountId
            call.update = update
            call.initiator = initiator
            call.silentCall = silently
            call.recordingConsent = recordingConsent

            let startCallAction = CXStartCallAction(call: callUUID, handle: handle)
            startCallAction.isVideo = videoEnabled
            startCallAction.contactIdentifier = displayName
            let transaction = CXTransaction()
            transaction.addAction(startCallAction)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }

                if let ringingCall = self.ringingCall(forToken: token, withAccountId: accountId) {
                    self.answerCall(ringingCall)
                    return
                }

                self.callController.request(transaction) { [weak self] error in
                    guard let self else { return }

                    if error == nil {
                        self.startCallRetried = false
                        self.calls[callUUID] = call
                    } else {
                        if self.startCallRetried {
                            NCLog.log("CallKit start call retried failed with: \(error?.localizedDescription ?? "")")
                            self.startCallRetried = false
                            let userInfo: [String: Any] = ["roomToken": token]
                            NotificationCenter.default.post(name: .CallKitManagerDidFailRequestingCallTransaction, object: self, userInfo: userInfo)
                        } else {
                            self.startCallRetried = true
                            self.startCall(token, withVideoEnabled: videoEnabled, andDisplayName: displayName, asInitiator: initiator, silently: silently, recordingConsent: recordingConsent, withAccountId: accountId)
                        }
                    }
                }
            }
        // Send notification for video call upgrade.
        // Since we send the token in the notification, it will only ask
        // for an upgrade if there is an ongoing (audioOnly) call in that room.
        } else if videoEnabled {
            let userInfo: [String: Any] = ["roomToken": token]
            NotificationCenter.default.post(name: .CallKitManagerWantsToUpgradeToVideoCall, object: self, userInfo: userInfo)
        }
    }

    private func presentRecordingConsentRequiredNotification(for call: CallKitCall?) {
        guard let call, let token = call.token, let accountId = call.accountId else { return }

        let userInfo: [String: Any] = [
            "roomToken": token,
            "displayName": call.displayName,
            "localNotificationType": NCLocalNotificationType.recordingConsentRequired.rawValue,
            "accountId": accountId
        ]

        NCNotificationController.sharedInstance().show(.recordingConsentRequired, withUserInfo: userInfo)
    }

    public func endCall(_ token: String, withStatusCode statusCode: Int) {
        NCLog.log("End call for token \(token) with statusCode \(statusCode)")

        if let call = self.call(forToken: token) {
            // Check if recording consent is required
            if statusCode == 400 {
                self.presentRecordingConsentRequiredNotification(for: call)
            }

            self.endCall(withUUID: call.uuid)
        }
    }

    public func endAnsweredCall(withToken token: String) {
        guard let call = self.call(forToken: token) else { return }

        // The user accepted the call but we were not able to show it, so make sure the user is informed (also when in background)
        self.endCallWithMissedCallNotification(for: call)
    }

    private func endCall(withUUID uuid: UUID?) {
        guard let uuid, let call = self.calls[uuid], let callUUID = call.uuid else { return }

        let endCallAction = CXEndCallAction(call: callUUID)
        let transaction = CXTransaction()
        transaction.addAction(endCallAction)
        self.callController.request(transaction) { error in
            if let error {
                NCLog.log("CallKit end call request failed: \(error.localizedDescription)")
            }
        }
    }

    public func changeAudioMuted(_ muted: Bool, forCall token: String) {
        guard let call = self.call(forToken: token), let callUUID = call.uuid else { return }

        let muteAction = CXSetMutedCallAction(call: callUUID, muted: muted)
        let transaction = CXTransaction()
        transaction.addAction(muteAction)
        self.callController.request(transaction) { error in
            if let error {
                NCLog.log("CallKit mute request failed: \(error.localizedDescription)")
            }
        }
    }

    public func switchCall(from: String, toCall to: String) {
        if let call = self.call(forToken: from) {
            call.token = to
        }
    }

    // MARK: - CXProviderDelegate

    public func providerDidReset(_ provider: CXProvider) {
        NCLog.log("Provider:didReset")

        // CallKit dropped all calls, so our state must not keep timers and calls that no longer exist
        self.hangUpTimers.values.forEach { $0.invalidate() }
        self.hangUpTimers.removeAll()
        self.callStateTimers.values.forEach { $0.invalidate() }
        self.callStateTimers.removeAll()

        // Inform the others (call screen, pending calls) like a regular end of the call
        let droppedCalls = Array(self.calls.values)
        self.calls.removeAll()

        for call in droppedCalls {
            call.isRinging = false

            if let token = call.token {
                let userInfo: [String: Any] = ["roomToken": token]
                NotificationCenter.default.post(name: .CallKitManagerDidEndCall, object: self, userInfo: userInfo)
            }
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        if let call = self.calls[action.callUUID], let uuid = call.uuid, let update = call.update {
            // Seems to be needed to display the call name correctly
            self.provider.reportCall(with: uuid, updated: update)

            // Report outgoing call
            provider.reportOutgoingCall(with: action.callUUID, connectedAt: Date())
            let userInfo: [String: Any] = [
                "roomToken": action.handle.value,
                "isVideoEnabled": action.isVideo,
                "initiator": call.initiator,
                "silentCall": call.silentCall,
                "recordingConsent": call.recordingConsent,
                "accountId": call.accountId
            ]

            NotificationCenter.default.post(name: .CallKitManagerDidStartCall, object: self, userInfo: userInfo)
        }

        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        if let call = self.calls[action.callUUID], let uuid = call.uuid, let token = call.token {
            NCLog.log("CallKit provider answer call action for token \(token)")

            call.isRinging = false
            self.stopCallStateTimer(forCallUUID: uuid)

            self.stopHangUpTimer(forCallUUID: uuid)
            let userInfo: [String: Any] = [
                "roomToken": token,
                "hasVideo": call.update?.hasVideo ?? false,
                "waitForCallEnd": call.reportedWhileInCall,
                "accountId": call.accountId
            ]

            NotificationCenter.default.post(name: .CallKitManagerDidAnswerCall, object: self, userInfo: userInfo)
        }

        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if let call = self.calls[action.callUUID], let uuid = call.uuid {
            // Token can be `null` here, when we were unable to decrypt the push notification (e.g. we received one for an old account)
            NCLog.log("CallKit provider end call action for token \(call.token ?? "(null)")")

            let wasRinging = call.isRinging
            call.isRinging = false
            self.stopCallStateTimer(forCallUUID: uuid)

            self.stopHangUpTimer(forCallUUID: uuid)
            let leaveCallToken = call.token
            self.calls.removeValue(forKey: action.callUUID)

            // Only leave calls that were joined, a ringing call was never joined
            if let leaveCallToken, !wasRinging {
                let userInfo: [String: Any] = ["roomToken": leaveCallToken]
                NotificationCenter.default.post(name: .CallKitManagerDidEndCall, object: self, userInfo: userInfo)
            }
        }

        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let call = self.calls[action.callUUID], let token = call.token {
            var userInfo: [String: Any] = ["roomToken": token]
            userInfo["isMuted"] = action.isMuted
            NotificationCenter.default.post(name: .CallKitManagerDidChangeAudioMute, object: self, userInfo: userInfo)
        }

        action.fulfill()
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        NCLog.log("Provider:didActivateAudioSession")

        WebRTCCommon.shared.dispatch {
            NCAudioController.shared.providerDidActivate(audioSession: audioSession)
        }
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        NCLog.log("Provider:didDeactivateAudioSession")

        WebRTCCommon.shared.dispatch {
            NCAudioController.shared.providerDidDeactivate(audioSession: audioSession)
        }
    }
}
