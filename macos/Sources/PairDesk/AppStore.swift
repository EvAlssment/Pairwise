import AppKit
import Foundation
import Combine
import ApplicationServices
import SwiftUI
import PairwiseCore

enum ServerAddressPolicy {
    struct InitialAddress {
        let value: String
        let shouldPersist: Bool
    }

    static func initialAddress(saved: String?, packaged: String?, fallback: String) -> InitialAddress {
        if let packaged, isLoopback(saved) {
            return InitialAddress(value: packaged, shouldPersist: true)
        }
        return InitialAddress(value: saved ?? packaged ?? fallback, shouldPersist: false)
    }

    static func shouldDiscardSession(savedServer: String, packaged: String?) -> Bool {
        guard let packaged, savedServer != packaged else { return false }
        return isLoopback(savedServer)
    }

    private static func isLoopback(_ address: String?) -> Bool {
        guard let address, let host = URLComponents(string: address)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1"].contains(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var user: TeamUser? { didSet { updateCallAudio() } }
    @Published var users: [TeamUser] = []
    @Published var adminUsers: [TeamUser] = []
    @Published var adminAuditEvents: [AdminAuditEvent] = []
    @Published var adminAuditSupported = true
    @Published var rooms: [PairRoom] = []
    @Published var callInvitations: [CallInvitation] = [] {
        didSet {
            updateCallAudio()
            let pending = Set(oldValue.filter { $0.status == "pending" }.map(\.id))
            for call in callInvitations where call.status == "declined" && pending.contains(call.id) {
                if call.caller.id == user?.id || call.target.id == user?.id {
                    callAudio.playEndFeedback(enabled: playCallSounds)
                }
            }
        }
    }
    @Published var joinRequests: [CallJoinRequest] = [] {
        didSet {
            let pending = Set(oldValue.filter { $0.status == "pending" }.map(\.id))
            for request in joinRequests where request.requester.id == user?.id &&
                request.status == "declined" && pending.contains(request.id) {
                callAudio.playEndFeedback(enabled: playCallSounds)
            }
        }
    }
    @Published var activeTeamCalls: [PairRoom] = []
    /// One-line call status clears itself instead of leaking into the next call.
    @Published var callMessage: String? { didSet { scheduleCallMessageExpiry() } }
    @Published var activeRoom: PairRoom? { didSet { updateCallAudio() } }
    @Published var callStartedAt: Date?
    @Published var busy = false {
        didSet {
            if !busy { Task { @MainActor [weak self] in await self?.connectApprovedJoinRequest() } }
        }
    }
    @Published var error: String?
    @Published var directoryStatus = "Connecting…"
    @Published var serverAddress: String
    @Published var startCallsMuted = UserDefaults.standard.bool(forKey: "startCallsMuted") {
        didSet { UserDefaults.standard.set(startCallsMuted, forKey: "startCallsMuted") }
    }
    @Published var playCallSounds = (UserDefaults.standard.object(forKey: "playCallSounds") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(playCallSounds, forKey: "playCallSounds")
            updateCallAudio()
        }
    }
    @Published var alwaysShowDockIcon = UserDefaults.standard.bool(forKey: "alwaysShowDockIcon") {
        didSet { UserDefaults.standard.set(alwaysShowDockIcon, forKey: "alwaysShowDockIcon") }
    }
    let rtc = RTCService()
    let transcripts = WhisperTranscriber()
    let agentBridge = LocalAgentBridge()
    private var subscriptions = Set<AnyCancellable>()
    private var hadRemoteParticipant = false
    private let sessionStorage: SessionStorage
    private var restoringSession = false
    /// A saved sign-in the server has not confirmed because it can't be
    /// reached. It stays in the Keychain and is retried until the server
    /// accepts it, rejects it, or the person signs in again.
    @Published var unconfirmedSession: SavedSession?
    private var reconnectTask: Task<Void, Never>?
    private var persistsSession = true
    private var token: String?
    private var refreshTask: Task<Void, Never>?
    private var callRefreshTask: Task<Void, Never>?
    private var callMessageExpiry: Task<Void, Never>?
    private var observedCallStatuses: [String: String] = [:]
    private var attentionRequest: Int?
    private var joinAttentionRequest: Int?
    private var autoVoiceCallID: String?
    private var invitationPollSequence = 0
    @Published private var joinApprovals = JoinApprovalTracker()
    private let callAudio: CallAudioFeedback
    private var mediaCallConnected = false

    var incomingCall: CallInvitation? { callInvitations.first { $0.status == "pending" && $0.target.id == user?.id } }
    var outgoingCalls: [CallInvitation] { callInvitations.filter { $0.status == "pending" && $0.caller.id == user?.id } }
    /// Every invitee still ringing or joining this room, regardless of who
    /// invited them. A subscribed participant replaces their pending row.
    var pendingCallInvitations: [CallInvitation] {
        guard let activeRoom, user != nil else { return [] }
        let joined = Set(rtc.participants.map(\.identity))
        return callInvitations.filter {
            $0.room.id == activeRoom.id && ["pending", "accepted"].contains($0.status) &&
            !joined.contains($0.target.id)
        }
    }
    var incomingJoinRequests: [CallJoinRequest] {
        guard let user, let activeRoom else { return [] }
        return joinRequests.filter { request in
            request.status == "pending" && request.room.id == activeRoom.id &&
            request.room.participants.contains { $0.id == user.id }
        }
    }
    var incomingCallPrompts: [IncomingCallPrompt] {
        guard user != nil else { return [] }
        if activeRoom != nil { return incomingJoinRequests.map(IncomingCallPrompt.joinRequest) }
        return callInvitations.filter { $0.status == "pending" && $0.target.id == user?.id }
            .map(IncomingCallPrompt.invitation)
    }

    func respond(to prompt: IncomingCallPrompt, accepting: Bool) async {
        guard !busy, incomingCallPrompts.contains(where: { $0.id == prompt.id }) else { return }
        error = nil
        switch prompt {
        case .invitation(let call):
            if accepting { await acceptCall(call) } else { await declineCall(call) }
        case .joinRequest(let request):
            if accepting { await acceptJoinRequest(request) } else { await declineJoinRequest(request) }
        }
    }
    var outgoingJoinRequests: [CallJoinRequest] {
        joinRequests.filter { $0.status == "pending" && $0.requester.id == user?.id }
    }
    var approvedJoinRequests: [CallJoinRequest] {
        guard activeRoom == nil, let user else { return [] }
        return joinRequests.filter {
            $0.status == "accepted" && $0.requester.id == user.id && joinApprovals.isAwaitingConnection($0.id) &&
            $0.room.participants.contains(where: { $0.id == user.id })
        }
    }
    var canAddPerson: Bool { activeRoom != nil && rtc.participants.count + pendingCallInvitations.count < 4 }
    var availablePeople: [TeamUser] {
        users.filter { person in
            person.id != user?.id && person.online == true && person.busy != true &&
            !rtc.participants.contains { $0.identity == person.id } &&
            !pendingCallInvitations.contains { $0.target.id == person.id }
        }
    }
    private var generation = 0
    private var screenClaimRoomID: String?

    var api: APIClient { get throws { try APIClient(server: serverAddress, token: token) } }

    init(callAudio: CallAudioFeedback? = nil, sessionStorage: SessionStorage = .keychain) {
        self.sessionStorage = sessionStorage
        let packagedServer = Bundle.main.object(forInfoDictionaryKey: "PairDeskServerURL") as? String
        let initialServer = ServerAddressPolicy.initialAddress(
            saved: UserDefaults.standard.string(forKey: "serverAddress"),
            packaged: packagedServer,
            fallback: "http://127.0.0.1:18080"
        )
        _serverAddress = Published(initialValue: initialServer.value)
        if initialServer.shouldPersist {
            UserDefaults.standard.set(initialServer.value, forKey: "serverAddress")
        }
        self.callAudio = callAudio ?? CallAudioFeedback()
        rtc.onParticipantLeft = { [weak self] in
            guard let self, self.activeRoom != nil,
                  self.rtc.participants.contains(where: { !$0.isLocal }) else { return }
            // The last remote departure already produces the call-end cue.
            self.callAudio.playEndFeedback(enabled: self.playCallSounds)
        }
        rtc.onProtectedPrivacyAppChanged = { [weak self] appName in
            Task { @MainActor [weak self] in
                guard let self, self.rtc.isSharing else { return }
                self.error = "Screen sharing stopped because protected app \(appName) changed state. Start a new share to continue."
                await self.stopSharing()
            }
        }
        rtc.$connected.combineLatest(rtc.$participants).sink { [weak self] connected, participants in
            guard let self else { return }
            self.mediaCallConnected = connected && participants.contains { !$0.isLocal }
            self.updateCallAudio()
        }.store(in: &subscriptions)
        rtc.$connected.dropFirst().sink { [weak self] connected in
            guard let self, !connected, self.activeRoom != nil else { return }
            Task { await self.leave() }
        }.store(in: &subscriptions)
        rtc.$participants.sink { [weak self] participants in
            guard let self else { return }
            self.updateAgentBridge(participants: participants)
            if participants.contains(where: { !$0.isLocal }) {
                self.hadRemoteParticipant = true
                // Private rooms admit the target only after acceptance, so a
                // remote participant means the call connected. Start talking
                // now instead of waiting for the next invitation poll.
                if self.autoVoiceCallID != nil, self.activeRoom != nil { Task { await self.startAutoVoice() } }
            }
            else if self.hadRemoteParticipant, self.activeRoom != nil {
                Task { await self.leave() }
            }
        }.store(in: &subscriptions)
        $activeRoom.combineLatest(transcripts.$segments).sink { [weak self] room, segments in
            guard let self else { return }
            self.updateAgentBridge(room: room, participants: self.rtc.participants, segments: segments)
        }.store(in: &subscriptions)
        rtc.onAudioBuffer = { [weak self] identity, name, samples, rate in
            Task { @MainActor in
                guard let self, self.activeRoom != nil else { return }
                self.transcripts.appendAudio(speakerID: identity, name: name, samples: samples, sampleRate: rate)
            }
        }
    }

    private func updateAgentBridge(participants: [CallParticipant]) {
        updateAgentBridge(room: activeRoom, participants: participants, segments: transcripts.segments)
    }

    private func updateAgentBridge(room: PairRoom?, participants: [CallParticipant], segments: [TranscriptSegment]) {
        let participants = participants.map { person in
            ["name": person.name]
        }
        let transcript = segments.suffix(40).map { segment in
            ["speaker": String(segment.speakerName.prefix(120)), "text": String(segment.text.prefix(600)),
             "time": ISO8601DateFormatter().string(from: segment.createdAt)]
        }
        agentBridge.update(callID: room?.id, participants: participants, transcript: transcript)
    }

    private func updateCallAudio() {
        // A matching room means the caller joined successfully. Leaving clears
        // it immediately, so stale pending polls cannot restart ringback. Once
        // a peer has joined, old pending invitations must also stay silent.
        let outgoingID = hadRemoteParticipant ? nil : outgoingCalls.first { $0.room.id == activeRoom?.id }?.id
        callAudio.update(incomingID: incomingCall?.id, outgoingID: outgoingID,
                         connected: mediaCallConnected, enabled: playCallSounds)
    }

    private func clearSavedSession() {
        if persistsSession { sessionStorage.clear() }
    }

    #if DEBUG
    /// Isolated integration clients must never read or overwrite the person's saved session.
    func debugUseSession(user: TeamUser, token: String, server: String) {
        persistsSession = false
        serverAddress = server
        self.token = token
        self.user = user
    }
    #endif

    func restore() async {
        guard persistsSession, !restoringSession, user == nil else { return }
        restoringSession = true
        busy = true
        defer { busy = false; restoringSession = false }
        let storage = sessionStorage
        guard let saved = await Task.detached(priority: .userInitiated, operation: { storage.read() }).value else { return }
        let packagedServer = Bundle.main.object(forInfoDictionaryKey: "PairDeskServerURL") as? String
        if ServerAddressPolicy.shouldDiscardSession(savedServer: saved.server, packaged: packagedServer),
           let packagedServer {
            // A packaged team build can be installed over a local/debug build.
            // Never send that build's saved token to the packaged team server;
            // require a fresh sign-in against the intended deployment.
            clearSavedSession()
            token = nil
            serverAddress = packagedServer
            UserDefaults.standard.set(packagedServer, forKey: "serverAddress")
            return
        }
        serverAddress = saved.server
        unconfirmedSession = saved
        await confirmSavedSession()
        startReconnecting()
    }

    /// Asks the server who the saved session belongs to. Only a 401 means the
    /// person is signed out; a timeout, a dropped network, or a server error
    /// says nothing about the session, so it is kept for the next attempt.
    private func confirmSavedSession() async {
        guard user == nil, let saved = unconfirmedSession else { return }
        do {
            // The sign-in form can edit serverAddress meanwhile. The saved
            // token goes only to the server that issued it.
            let client = try APIClient(server: saved.server, token: saved.token)
            let current: MeResponse = try await client.request("v1/me")
            guard !Task.isCancelled, user == nil else { return }
            serverAddress = saved.server
            token = saved.token
            unconfirmedSession = nil
            user = current.user
            startRefresh()
        } catch {
            guard !Task.isCancelled, (error as? APIError)?.status == 401 else { return }
            clearSavedSession()
            unconfirmedSession = nil
            self.error = "Your session has expired. Sign in again."
        }
    }

    /// Retries an unconfirmed session in the background, soon at first and
    /// then every half minute, so a Mac that starts offline signs itself in.
    private func startReconnecting() {
        reconnectTask?.cancel()
        guard unconfirmedSession != nil else { return }
        reconnectTask = Task { [weak self] in
            var delay = 2
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await self?.confirmSavedSession()
                guard self?.unconfirmedSession != nil else { return }
                delay = min(delay * 2, 30)
            }
        }
    }

    func reconnectNow() async {
        guard !busy, unconfirmedSession != nil else { return }
        reconnectTask?.cancel()
        busy = true
        await confirmSavedSession()
        busy = false
        startReconnecting()
    }

    func login(email: String, password: String) async {
        guard !busy else { return }
        busy = true
        error = nil
        reconnectTask?.cancel()
        struct Body: Encodable { let email: String; let password: String }
        do {
            let client = try APIClient(server: serverAddress)
            let response: LoginResponse = try await client.post("v1/login", body: Body(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password))
            let saved = SavedSession(token: response.token, server: serverAddress)
            if persistsSession {
                let storage = sessionStorage
                try await Task.detached(priority: .userInitiated) { try storage.save(saved) }.value
            }
            unconfirmedSession = nil
            token = response.token
            user = response.user
            UserDefaults.standard.set(serverAddress, forKey: "serverAddress")
            startRefresh()
        } catch {
            self.error = error.localizedDescription
            startReconnecting()
        }
        busy = false
    }

    func requestSignupCode(email: String) async -> String? {
        guard !busy else { return nil }
        busy = true
        error = nil
        defer { busy = false }
        struct Body: Encodable { let email: String }
        struct Response: Decodable { let challengeId: String }
        do {
            let client = try APIClient(server: serverAddress)
            let response: Response = try await client.post("v1/signup-code", body: Body(email: email.trimmingCharacters(in: .whitespacesAndNewlines)))
            return response.challengeId
        } catch { self.error = error.localizedDescription; return nil }
    }

    func signUp(name: String, email: String, password: String, challengeId: String? = nil, code: String? = nil) async {
        guard !busy else { return }
        busy = true
        error = nil
        reconnectTask?.cancel()
        struct Body: Encodable { let name: String; let email: String; let password: String; let challengeId: String?; let code: String? }
        do {
            let client = try APIClient(server: serverAddress)
            let response: LoginResponse = try await client.post("v1/signup", body: Body(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password, challengeId: challengeId, code: code
            ))
            let saved = SavedSession(token: response.token, server: serverAddress)
            if persistsSession {
                let storage = sessionStorage
                try await Task.detached(priority: .userInitiated) { try storage.save(saved) }.value
            }
            unconfirmedSession = nil
            token = response.token
            user = response.user
            UserDefaults.standard.set(serverAddress, forKey: "serverAddress")
            startRefresh()
        } catch {
            self.error = error.localizedDescription
            startReconnecting()
        }
        busy = false
    }

    func logout() async {
        guard !busy else { return }
        busy = true
        generation += 1
        refreshTask?.cancel()
        callRefreshTask?.cancel()
        invitationPollSequence += 1
        callInvitations = []
        await leave()
        try? await api.send("v1/logout", body: EmptyBody())
        clearSavedSession()
        token = nil
        user = nil
        users = []
        rooms = []
        callInvitations = []
        joinRequests = []
        activeTeamCalls = []
        observedCallStatuses = [:]
        autoVoiceCallID = nil
        if let attentionRequest { NSApp.cancelUserAttentionRequest(attentionRequest); self.attentionRequest = nil }
        if let joinAttentionRequest { NSApp.cancelUserAttentionRequest(joinAttentionRequest); self.joinAttentionRequest = nil }
        busy = false
    }

    private func startRefresh() {
        callRefreshTask?.cancel()
        callRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshInvitations()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func refresh() async {
        guard user != nil else { return }
        do {
            let client = try api
            if !busy, !rtc.isSharing { try await releaseScreenClaim() }
            try await client.send("v1/heartbeat", body: EmptyBody())
            async let people: UsersResponse = client.request("v1/users")
            async let calls: RoomsResponse = client.request("v1/rooms")
            let (p, c) = try await (people, calls)
            users = p.users
            rooms = c.rooms
            if let room = activeRoom {
                do { try await client.send("v1/rooms/\(room.id)/heartbeat", body: EmptyBody()) }
                catch let ended as APIError where [403, 404, 409].contains(ended.status) {
                    callMessage = "Call ended."
                    await leave()
                    return
                }
                if let updated = rooms.first(where: { $0.id == room.id }) { activeRoom = updated }
            }
            directoryStatus = "Team connected"
        } catch {
            directoryStatus = "Server unreachable — retrying"
            if (error as? APIError)?.status == 401 {
                generation += 1
                refreshTask?.cancel()
                callRefreshTask?.cancel()
                await leave()
                clearSavedSession()
                token = nil
                user = nil
                self.error = "Your session has expired. Sign in again."
            }
        }
    }

    func refreshInvitations() async {
        guard let currentUser = user else { return }
        invitationPollSequence += 1
        let pollSequence = invitationPollSequence
        do {
            let response: CallsResponse = try await api.request("v1/calls")
            guard user?.id == currentUser.id, pollSequence == invitationPollSequence else { return }
            let oldStatuses = observedCallStatuses
            let oldJoinStatuses = Dictionary(uniqueKeysWithValues: joinRequests.map { ($0.id, $0.status) })
            callInvitations = response.calls
            // Direct calls remain available with an older deployed server;
            // team-call discovery appears as soon as its API is upgraded.
            let requestResponseValue: JoinRequestsResponse? = try? await api.request("v1/join-requests")
            guard user?.id == currentUser.id, pollSequence == invitationPollSequence else { return }
            if let requestResponseValue {
                joinRequests = requestResponseValue.requests
                let newIncoming = requestResponseValue.requests.filter { request in
                    request.status == "pending" && request.room.id == activeRoom?.id && oldJoinStatuses[request.id] != "pending" &&
                    request.room.participants.contains { $0.id == currentUser.id }
                }
                if !newIncoming.isEmpty {
                    if let joinAttentionRequest {
                        NSApp.cancelUserAttentionRequest(joinAttentionRequest)
                    }
                    joinAttentionRequest = NSApp.requestUserAttention(.criticalRequest)
                }
                if incomingJoinRequests.isEmpty, let joinAttentionRequest {
                    NSApp.cancelUserAttentionRequest(joinAttentionRequest)
                    self.joinAttentionRequest = nil
                }
            }
            let activeCallsValue: ActiveCallsResponse? = try? await api.request("v1/active-calls")
            guard user?.id == currentUser.id, pollSequence == invitationPollSequence else { return }
            if let activeCallsValue { activeTeamCalls = activeCallsValue.calls }
            observedCallStatuses = Dictionary(uniqueKeysWithValues: response.calls.map { ($0.id, $0.status) })
            if let incoming = incomingCall, oldStatuses[incoming.id] == nil {
                attentionRequest = NSApp.requestUserAttention(.criticalRequest)
            }
            if incomingCall == nil, let attentionRequest {
                NSApp.cancelUserAttentionRequest(attentionRequest)
                self.attentionRequest = nil
            }
            if let activeRoom, !busy, !rtc.participants.contains(where: { !$0.isLocal }) {
                let links = response.calls.filter { $0.room.id == activeRoom.id }
                if !links.isEmpty && links.allSatisfy({ ["cancelled", "declined", "expired"].contains($0.status) }) {
                    callMessage = "Call ended."
                    await leave()
                }
            }
            for invitation in response.calls where invitation.caller.id == currentUser.id {
                guard oldStatuses[invitation.id] == "pending", invitation.status != "pending" else { continue }
                if invitation.status == "accepted", activeRoom?.id == invitation.room.id {
                    callMessage = "\(invitation.target.name) accepted your call."
                    if autoVoiceCallID == invitation.id { await startAutoVoice() }
                } else if ["declined", "expired", "cancelled"].contains(invitation.status) {
                    callMessage = invitation.status == "declined" ? "\(invitation.target.name) declined the call." : "Call to \(invitation.target.name) ended unanswered."
                    if activeRoom?.id == invitation.room.id, rtc.participants.count <= 1, outgoingCalls.isEmpty { await leave() }
                }
            }
            for invitation in response.calls where invitation.target.id == currentUser.id {
                guard oldStatuses[invitation.id] == "pending", invitation.status == "expired" else { continue }
                callMessage = "Missed call from \(invitation.caller.name)."
                attentionRequest = NSApp.requestUserAttention(.informationalRequest)
            }
            await connectApprovedJoinRequest()
        } catch {
            // Directory heartbeat handles authentication/server errors. Polling resumes on the next tick.
        }
    }

    func requestToJoin(_ room: PairRoom) async {
        guard !busy, activeRoom == nil, user != nil else { return }
        busy = true
        defer { busy = false }
        do {
            struct Empty: Encodable {}
            let response: CallJoinRequestResponse = try await api.post("v1/rooms/\(room.id)/join-requests", body: Empty())
            joinApprovals.clear()
            joinApprovals.requestCreated(response.request.id)
            joinRequests.removeAll { $0.id == response.request.id }
            joinRequests.append(response.request)
            callMessage = "Join request sent to everyone in the call."
            await refreshInvitations()
        } catch { self.error = error.localizedDescription }
    }

    func acceptJoinRequest(_ request: CallJoinRequest) async {
        guard !busy, activeRoom?.id == request.room.id else { return }
        busy = true
        defer { busy = false }
        invitationPollSequence += 1
        do {
            struct Empty: Encodable {}
            let response: CallJoinRequestResponse = try await api.post("v1/join-requests/\(request.id)/accept", body: Empty())
            joinRequests.removeAll { $0.id == request.id }
            joinRequests.append(response.request)
            callMessage = "\(request.requester.name) is joining the call."
        } catch { self.error = error.localizedDescription }
        await refreshInvitations()
    }

    func declineJoinRequest(_ request: CallJoinRequest) async {
        guard !busy, activeRoom?.id == request.room.id else { return }
        busy = true
        defer { busy = false }
        invitationPollSequence += 1
        do {
            struct Empty: Encodable {}
            let response: CallJoinRequestResponse = try await api.post("v1/join-requests/\(request.id)/decline", body: Empty())
            joinRequests.removeAll { $0.id == request.id }
            joinRequests.append(response.request)
            callAudio.playEndFeedback(enabled: playCallSounds)
        } catch { self.error = error.localizedDescription }
        await refreshInvitations()
    }

    func cancelJoinRequest(_ request: CallJoinRequest) async {
        guard !busy else { return }
        do {
            struct Empty: Encodable {}
            let _: CallJoinRequestResponse = try await api.post("v1/join-requests/\(request.id)/cancel", body: Empty())
            joinApprovals.clear()
            await refreshInvitations()
        } catch { self.error = error.localizedDescription }
    }

    func retryApprovedJoinRequest(_ request: CallJoinRequest) async {
        await connectApprovedJoinRequest(retrying: request.id)
    }

    private func connectApprovedJoinRequest(retrying id: String? = nil) async {
        guard !busy, activeRoom == nil,
              let request = approvedJoinRequests.first(where: { request in
                  if let id { return request.id == id }
                  return joinApprovals.shouldAutomaticallyJoin(request.id)
              }) else { return }
        busy = true
        defer { busy = false }
        joinApprovals.beginAttempt(request.id)
        await joinInternal(request.room, releaseOnFailure: false)
        if activeRoom?.id == request.room.id {
            joinApprovals.didJoin(request.id)
            if !startCallsMuted {
                do { try await rtc.setMicrophoneEnabled(true) }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func call(_ person: TeamUser) async {
        guard !busy, user != nil, person.online == true else { return }
        if activeRoom != nil, !canAddPerson {
            error = "This call is limited to \(PairRoom.maximumParticipants) people."
            return
        }
        busy = true
        defer { busy = false }
        callMessage = nil
        struct Body: Encodable { let userId: String; let roomId: String? }
        do {
            let response: CallResponse = try await api.post("v1/calls", body: Body(userId: person.id, roomId: activeRoom?.id))
            callInvitations.removeAll { $0.id == response.call.id }
            callInvitations.append(response.call)
            observedCallStatuses[response.call.id] = "pending"
            if activeRoom == nil {
                autoVoiceCallID = response.call.id
                await joinInternal(response.call.room)
                if activeRoom == nil { try? await api.send("v1/calls/\(response.call.id)/cancel", body: EmptyBody()) }
            }
            await refreshInvitations()
            if autoVoiceCallID == response.call.id, activeRoom?.id == response.call.room.id,
               callInvitations.contains(where: { $0.room.id == response.call.room.id && $0.status == "accepted" }) {
                await startAutoVoice()
            }
        } catch { self.error = error.localizedDescription }
    }

    /// Enables the microphone once for a call this client started, unless the
    /// person chose to start calls muted.
    private func startAutoVoice() async {
        guard autoVoiceCallID != nil, activeRoom != nil else { return }
        autoVoiceCallID = nil
        guard !startCallsMuted, !rtc.isMicrophoneEnabled else { return }
        do { try await rtc.setMicrophoneEnabled(true) }
        catch { self.error = error.localizedDescription }
    }

    func acceptCall(_ invitation: CallInvitation) async {
        guard !busy, activeRoom == nil else { return }
        busy = true
        defer { busy = false }
        invitationPollSequence += 1
        callAudio.silenceIncoming(invitation.id)
        do {
            let response: CallResponse = try await api.post("v1/calls/\(invitation.id)/accept", body: EmptyBody())
            callInvitations.removeAll { $0.id == invitation.id }
            callInvitations.append(response.call)
            await joinInternal(response.call.room)
            if activeRoom != nil && !startCallsMuted { try await rtc.setMicrophoneEnabled(true) }
        } catch {
            self.error = error.localizedDescription
            callAudio.retryIncoming()
            updateCallAudio()
        }
        await refreshInvitations()
    }

    func setMicrophoneEnabled(_ enabled: Bool) async throws {
        autoVoiceCallID = nil
        try await rtc.setMicrophoneEnabled(enabled)
    }

    func declineCall(_ invitation: CallInvitation) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        invitationPollSequence += 1
        callAudio.silenceIncoming(invitation.id)
        do {
            let response: CallResponse = try await api.post("v1/calls/\(invitation.id)/decline", body: EmptyBody())
            // Apply the confirmed transition before polling so a slow refresh
            // cannot delay the decliner's feedback or replay it later.
            callInvitations = callInvitations.map { $0.id == invitation.id ? response.call : $0 }
            await refreshInvitations()
        }
        catch {
            self.error = error.localizedDescription
            callAudio.retryIncoming()
            updateCallAudio()
        }
    }

    func cancelCall(_ invitation: CallInvitation) async {
        do {
            try await api.send("v1/calls/\(invitation.id)/cancel", body: EmptyBody())
            await refreshInvitations()
            if rtc.participants.count <= 1, outgoingCalls.isEmpty { await leave() }
        } catch { self.error = error.localizedDescription }
    }

    func createRoom(name: String) async {
        guard !busy else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { error = "Enter a room name."; return }
        busy = true
        defer { busy = false }
        struct Body: Encodable { let name: String }
        do {
            let response: RoomResponse = try await api.post("v1/rooms", body: Body(name: clean))
            rooms.append(response.room)
            await joinInternal(response.room)
        } catch { self.error = error.localizedDescription }
    }

    func join(_ room: PairRoom) async {
        guard !busy, activeRoom?.id != room.id else { return }
        busy = true
        defer { busy = false }
        await joinInternal(room)
    }

    private func joinInternal(_ room: PairRoom, releaseOnFailure: Bool = true) async {
        error = nil
        callMessage = nil
        generation += 1
        let attempt = generation
        await leave(cancelJoinApprovals: false)
        guard let user else { return }
        do {
            let join: JoinResponse = try await api.post("v1/rooms/\(room.id)/join", body: EmptyBody())
            try await rtc.connect(url: join.url, token: join.token, identity: join.participantIdentity, name: user.name)
            guard generation == attempt else { await rtc.disconnect(); return }
            transcripts.clear()
            activeRoom = join.room
            callStartedAt = Date()
            // Join already refreshed this member's reservation. Update the
            // roster without holding up the microphone behind three more
            // API round trips.
            Task { await self.refresh() }
        } catch {
            await rtc.disconnect()
            if releaseOnFailure { try? await api.send("v1/rooms/\(room.id)/leave", body: EmptyBody()) }
            self.error = error.localizedDescription
        }
    }

    private func scheduleCallMessageExpiry() {
        callMessageExpiry?.cancel()
        guard callMessage != nil else { return }
        callMessageExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.callMessage = nil
        }
    }

    func leave(cancelJoinApprovals: Bool = true) async {
        if cancelJoinApprovals { joinApprovals.clear() }
        // Invalidate invitation and join-request polling that began in this room.
        // Otherwise a delayed response can repopulate prompts after we leave (or
        // after we quickly rejoin the same room).
        invitationPollSequence += 1
        transcripts.setEnabled(false)
        transcripts.clear()
        hadRemoteParticipant = false
        let room = activeRoom
        activeRoom = nil
        callStartedAt = nil
        screenClaimRoomID = nil
        await rtc.disconnect()
        if let room { try? await api.send("v1/rooms/\(room.id)/leave", body: EmptyBody()) }
    }

    func shareScreen(source: ScreenShareSource = .display) async {
        guard !busy, let room = activeRoom else { return }
        busy = true
        defer { busy = false }
        struct Body: Encodable { let enabled: Bool }
        do {
            let selection = try await SystemScreenPicker.shared.chooseSource(source)
            try await api.send("v1/rooms/\(room.id)/share", body: Body(enabled: true))
            screenClaimRoomID = room.id
            try await rtc.startScreenShare(contentFilter: selection.filter, sourceRect: selection.sourceRect,
                                           excludingApplications: selection.excludedApplications,
                                           excludingWindows: selection.excludedWindows,
                                           hiddenWindowNames: selection.hiddenWindowNames,
                                           protectingBundleIDs: PrivacyVeilPreferences.shared.protectedBundleIdentifiers)
        } catch {
            try? await releaseScreenClaim()
            if (error as? CocoaError)?.code != .userCancelled { self.error = error.localizedDescription }
        }
    }

    func changeScreenSource(source: ScreenShareSource = .display) async {
        guard !busy, let room = activeRoom, rtc.isSharing else { return }
        busy = true
        defer { busy = false }
        do {
            // Pick first so canceling leaves the current share untouched.
            let selection = try await SystemScreenPicker.shared.chooseSource(source)
            await rtc.stopScreenShare()
            guard !rtc.isSharing else { throw APIError(status: 0, message: "The current screen share could not be stopped safely.") }
            try await rtc.startScreenShare(contentFilter: selection.filter, sourceRect: selection.sourceRect,
                                           excludingApplications: selection.excludedApplications,
                                           excludingWindows: selection.excludedWindows,
                                           hiddenWindowNames: selection.hiddenWindowNames,
                                           protectingBundleIDs: PrivacyVeilPreferences.shared.protectedBundleIdentifiers)
            screenClaimRoomID = room.id
        } catch {
            if (error as? CocoaError)?.code != .userCancelled {
                self.error = "Could not change the shared source: \(error.localizedDescription)"
                if !rtc.isSharing { try? await releaseScreenClaim() }
            }
        }
    }

    func stopSharing() async {
        await rtc.stopScreenShare()
        guard !rtc.isSharing else { return }
        do { try await releaseScreenClaim() }
        catch { self.error = error.localizedDescription }
    }

    private func releaseScreenClaim() async throws {
        guard let roomID = screenClaimRoomID else { return }
        struct Body: Encodable { let enabled: Bool }
        try await api.send("v1/rooms/\(roomID)/share", body: Body(enabled: false))
        if screenClaimRoomID == roomID { screenClaimRoomID = nil }
    }

    func changePassword(current: String, new: String) async -> Bool {
        struct Body: Encodable { let currentPassword: String; let newPassword: String }
        do {
            try await api.send("v1/password", body: Body(currentPassword: current, newPassword: new))
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func createMember(name: String, email: String, password: String) async throws {
        struct Body: Encodable { let name: String; let email: String; let password: String }
        let _: MeResponse = try await api.post("v1/admin/users", body: Body(name: name, email: email, password: password))
        await refresh()
        try await refreshAdminUsers()
    }

    func refreshAdminUsers() async throws {
        let response: UsersResponse = try await api.request("v1/admin/users")
        adminUsers = response.users
        do {
            let audit: AdminAuditResponse = try await api.request("v1/admin/audit")
            adminAuditEvents = audit.events
            adminAuditSupported = true
        } catch let error as APIError where error.status == 404 {
            adminAuditEvents = []
            adminAuditSupported = false
        }
    }

    func setTeamMemberEnabled(_ member: TeamUser, enabled: Bool) async throws {
        struct Body: Encodable { let enabled: Bool }
        try await api.send("v1/admin/users/\(member.id)/enabled", body: Body(enabled: enabled))
        try await refreshAdminUsers()
        await refresh()
    }

    func resetTeamMemberPassword(_ member: TeamUser, newPassword: String) async throws {
        struct Body: Encodable { let newPassword: String }
        try await api.send("v1/admin/users/\(member.id)/password", body: Body(newPassword: newPassword))
        try await refreshAdminUsers()
    }
}
