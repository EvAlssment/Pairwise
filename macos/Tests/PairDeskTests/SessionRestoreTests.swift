import XCTest
@testable import PairDesk

/// Only the server may end a saved sign-in. Starting offline must not.
@MainActor
final class SessionRestoreTests: XCTestCase {
    private let saved = SavedSession(token: "saved-token", server: "http://127.0.0.1:1")

    func testUnreachableServerKeepsTheSessionAndReconnects() async {
        let (store, vault) = makeStore(saved)
        StubServer.respond { _ in throw URLError(.timedOut) }
        await store.restore()
        XCTAssertNil(store.user)
        XCTAssertNil(store.error, "an unreachable server is a status, not an alert")
        XCTAssertFalse(store.busy)
        XCTAssertNotNil(store.unconfirmedSession)
        XCTAssertEqual(vault.session?.token, "saved-token")

        StubServer.respond(Self.acceptSavedToken)
        await store.reconnectNow()
        XCTAssertEqual(store.user?.id, "me")
        XCTAssertNil(store.unconfirmedSession)
        XCTAssertEqual(vault.session?.token, "saved-token")
        await store.logout()
    }

    func testReconnectsWithoutBeingAsked() async throws {
        let (store, _) = makeStore(saved)
        StubServer.respond { _ in throw URLError(.notConnectedToInternet) }
        await store.restore()
        StubServer.respond(Self.acceptSavedToken)
        for _ in 0..<50 where store.user == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(store.user?.id, "me")
        await store.logout()
    }

    func testServerErrorKeepsTheSession() async {
        let (store, vault) = makeStore(saved)
        StubServer.respond { _ in (503, #"{"error":"shared storage is unavailable"}"#) }
        await store.restore()
        XCTAssertNotNil(store.unconfirmedSession)
        XCTAssertNotNil(vault.session)
    }

    func testRejectedSessionIsCleared() async {
        let (store, vault) = makeStore(saved)
        StubServer.respond { _ in (401, #"{"error":"invalid or expired session"}"#) }
        await store.restore()
        XCTAssertNil(store.user)
        XCTAssertNil(store.unconfirmedSession)
        XCTAssertNil(vault.session)
        XCTAssertEqual(store.error, "Your session has expired. Sign in again.")
    }

    func testSavedTokenIsNeverSentToAnEditedServerAddress() async {
        let (store, _) = makeStore(saved)
        StubServer.respond { _ in throw URLError(.timedOut) }
        await store.restore()
        store.serverAddress = "http://localhost:2"
        StubServer.respond(Self.acceptSavedToken)
        await store.reconnectNow()
        XCTAssertEqual(StubServer.authorizedHosts, ["127.0.0.1"])
        XCTAssertEqual(store.serverAddress, saved.server)
        await store.logout()
    }

    func testFailedSignInKeepsTheSavedSession() async {
        let (store, vault) = makeStore(saved)
        StubServer.respond { _ in throw URLError(.timedOut) }
        await store.restore()
        await store.login(email: "me@example.com", password: "a-long-password")
        XCTAssertNotNil(store.error)
        XCTAssertNotNil(store.unconfirmedSession)
        XCTAssertEqual(vault.session?.token, "saved-token")
    }

    func testSigningInAgainReplacesTheSavedSession() async {
        let (store, vault) = makeStore(saved)
        StubServer.respond { _ in throw URLError(.timedOut) }
        await store.restore()
        StubServer.respond { request in
            guard request.url?.path == "/v1/login" else { return (200, "{}") }
            return (200, #"{"token":"new-token","user":{"id":"me","name":"Me","email":"me@example.com"},"expiresAt":""}"#)
        }
        await store.login(email: "me@example.com", password: "a-long-password")
        XCTAssertEqual(store.user?.id, "me")
        XCTAssertNil(store.unconfirmedSession)
        XCTAssertEqual(vault.session?.token, "new-token")
        await store.logout()
    }

    private func makeStore(_ session: SavedSession) -> (AppStore, MemoryVault) {
        StubServer.reset()
        let vault = MemoryVault(session)
        return (AppStore(callAudio: CallAudioFeedback { _ in nil }, sessionStorage: vault.storage), vault)
    }

    private static let acceptSavedToken: StubServer.Handler = { request in
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer saved-token" else { return (401, "{}") }
        return (200, #"{"user":{"id":"me","name":"Me","email":"me@example.com"}}"#)
    }
}

private final class MemoryVault: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SavedSession?
    init(_ session: SavedSession?) { stored = session }
    var session: SavedSession? { lock.withLock { stored } }
    var storage: SessionStorage {
        SessionStorage(read: { self.session },
                       save: { new in self.lock.withLock { self.stored = new } },
                       clear: { self.lock.withLock { self.stored = nil } })
    }
}

/// Answers every request made through URLSession.shared.
private final class StubServer: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, String)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var hosts: Set<String> = []

    /// Hosts that were sent a bearer token since the last reset.
    static var authorizedHosts: Set<String> { lock.withLock { hosts } }
    static func respond(_ new: @escaping Handler) { lock.withLock { handler = new } }
    static func reset() {
        URLProtocol.registerClass(StubServer.self)
        lock.withLock { handler = nil; hosts = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { lock.withLock { handler != nil } }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let handler = Self.lock.withLock {
            if request.value(forHTTPHeaderField: "Authorization") != nil, let host = request.url?.host { Self.hosts.insert(host) }
            return Self.handler
        }
        do {
            guard let handler, let url = request.url else { throw URLError(.badURL) }
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
