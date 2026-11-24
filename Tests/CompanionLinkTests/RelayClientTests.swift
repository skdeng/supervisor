import CryptoKit
import Foundation
import Testing

@testable import CompanionLink

/// Answers each request from a queue and keeps what it was sent.
private final class StubTransport: RelayTransport, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body = Data("{}".utf8)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var sent: [URLRequest] = []
    private var limits: [Int] = []

    init(_ replies: [Reply] = [Reply()]) {
        self.replies = replies
    }

    var requests: [URLRequest] { lock.withLock { sent } }
    var readLimits: [Int] { lock.withLock { limits } }

    func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply? = lock.withLock {
            sent.append(request)
            limits.append(limit)
            return replies.isEmpty ? nil : replies.removeFirst()
        }
        guard let reply else { throw URLError(.notConnectedToInternet) }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/2", headerFields: nil)!
        return (reply.body, response)
    }
}

private func json(_ text: String, status: Int = 200) -> StubTransport.Reply {
    StubTransport.Reply(status: status, body: Data(text.utf8))
}

@Suite struct RelayClientTests {
    let devices = TestDevices()
    let base = URL(string: "https://relay.example.com")!
    let now = Date(timeIntervalSince1970: 1_763_900_000)

    private func client(
        _ transport: StubTransport,
        role: RelayRequestSignature.Role = .mac,
        base: URL? = nil,
        pairing: String = testPairing
    ) -> RelayClient {
        RelayClient(
            base: base ?? self.base,
            pairing: pairing,
            role: role,
            key: role == .mac ? devices.macSigning : devices.phoneSigning,
            transport: transport,
            clock: { [now] in now }
        )
    }

    /// Whether `request` carries a signature that verifies, for its own method, path and body,
    /// under `key`.
    private func isSigned(_ request: URLRequest, by key: Curve25519.Signing.PublicKey, as role: RelayRequestSignature.Role) -> Bool {
        guard let time = request.value(forHTTPHeaderField: "X-SV-Time").flatMap(Int64.init),
              let nonce = request.value(forHTTPHeaderField: "X-SV-Nonce"),
              let signature = request.value(forHTTPHeaderField: "X-SV-Signature").flatMap({ Data(base64Encoded: $0) }),
              request.value(forHTTPHeaderField: "X-SV-Role") == role.rawValue,
              let url = request.url
        else { return false }
        return RelayRequestSignature(role: role, time: time, nonce: nonce, signature: signature).verifies(
            method: request.httpMethod ?? "",
            path: url.path + (url.query.map { "?\($0)" } ?? ""),
            body: request.httpBody ?? Data(),
            key: key
        )
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func aSnapshotIsPutSignedByTheMacWithItsRevisionAndFrame() async throws {
        let transport = StubTransport([json(#"{"stored":true,"phoneSeenAt":1763900000500}"#)])
        let frame = Data([0, 1, 2])

        let ack = try await client(transport).putSnapshot(revision: 1_763_900_000_000, frame: frame)

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.absoluteString == "https://relay.example.com/v1/pairings/\(testPairing)/snapshot")
        #expect(isSigned(request, by: devices.macSigning.publicKey, as: .mac))
        #expect(!isSigned(request, by: devices.phoneSigning.publicKey, as: .mac))
        let sent = try body(request)
        #expect(sent["revision"] as? Int64 == 1_763_900_000_000)
        #expect(sent["frame"] as? String == frame.base64EncodedString())
        #expect(ack == .init(stored: true, phoneSeen: Date(timeIntervalSince1970: 1_763_900_000.5)))
    }

    @Test func aPhoneThatHasNeverFetchedReadsAsNotSeen() async throws {
        let transport = StubTransport([json(#"{"stored":false,"phoneSeenAt":null}"#)])
        let ack = try await client(transport).putSnapshot(revision: 1, frame: Data([1]))
        #expect(ack == .init(stored: false, phoneSeen: nil))
    }

    @Test func queuedDecisionsComeBackInOrderWithTheirFrames() async throws {
        let first = UUID(uuidString: "6F1B2C3D-0000-4000-8000-000000000001")!
        let second = UUID(uuidString: "6F1B2C3D-0000-4000-8000-000000000002")!
        let transport = StubTransport([json("""
        {"decisions":[{"id":"\(first.uuidString.lowercased())","frame":"AAEC"},{"id":"\(second.uuidString)","frame":"AwQF"}],"phoneSeenAt":null}
        """)])

        let batch = try await client(transport).decisions()

        #expect(batch.decisions == [
            .init(id: first, frame: Data([0, 1, 2])),
            .init(id: second, frame: Data([3, 4, 5])),
        ])
        #expect(transport.requests.first?.httpMethod == "GET")
        #expect(transport.requests.first?.httpBody == nil)
    }

    @Test func aDecisionIsDeletedByItsLowercaseID() async throws {
        let transport = StubTransport([StubTransport.Reply(status: 204, body: Data())])
        let id = UUID(uuidString: "6F1B2C3D-0000-4000-8000-00000000000A")!

        try await client(transport).deleteDecision(id)

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path == "/v1/pairings/\(testPairing)/decisions/6f1b2c3d-0000-4000-8000-00000000000a")
        #expect(isSigned(request, by: devices.macSigning.publicKey, as: .mac))
    }

    @Test func thePhoneReadsTheStoredSnapshotUnderTheLargerLimit() async throws {
        let transport = StubTransport([json(#"{"revision":7,"frame":"AAEC","macSeenAt":1763900000000}"#)])

        let stored = try await client(transport, role: .phone).snapshot()

        #expect(stored == .init(revision: 7, frame: Data([0, 1, 2]), macSeen: now))
        let request = try #require(transport.requests.first)
        #expect(isSigned(request, by: devices.phoneSigning.publicKey, as: .phone))
        #expect(transport.readLimits == [1 << 20])
    }

    @Test func whatIsNotThereYetReadsAsNothing() async throws {
        let missing = json(#"{"error":"not_found"}"#, status: 404)
        #expect(try await client(StubTransport([missing]), role: .phone).snapshot() == nil)
        #expect(try await client(StubTransport([missing]), role: .phone).welcome() == nil)
        #expect(try await client(StubTransport([missing])).hello() == nil)
    }

    @Test func aRefusalCarriesItsStatusAndTheRelaysFixedWord() async {
        let transport = StubTransport([json(#"{"error":"not_confirmed"}"#, status: 403)])
        await #expect(throws: RelayError.refused(status: 403, code: "not_confirmed")) {
            try await client(transport, role: .phone).snapshot()
        }
    }

    @Test func aWordTheRelayMadeUpIsDropped() async {
        let transport = StubTransport([json(#"{"error":"<script>alert(1)</script>"}"#, status: 500)])
        await #expect(throws: RelayError.refused(status: 500, code: nil)) {
            try await client(transport).confirm()
        }
    }

    @Test func noAnswerIsUnreachable() async {
        await #expect(throws: RelayError.unreachable) {
            try await client(StubTransport([])).confirm()
        }
    }

    @Test func anAnswerLargerThanTheRouteReturnsIsNotRead() async {
        let transport = StubTransport([StubTransport.Reply(status: 200, body: Data(repeating: 0x20, count: (256 << 10) + 1))])
        await #expect(throws: RelayError.unreachable) {
            try await client(transport).decisions()
        }
    }

    @Test func anAnswerOfTheWrongShapeIsMalformed() async {
        let transport = StubTransport([json(#"{"decisions":"none"}"#)])
        await #expect(throws: RelayError.malformed) {
            try await client(transport).decisions()
        }
    }

    @Test func nothingIsSentToARelayThatIsNotHTTPS() async {
        let transport = StubTransport()
        await #expect(throws: RelayError.malformed) {
            try await client(transport, base: URL(string: "http://relay.example.com")!).confirm()
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func nothingIsSentForAPairingIDOfTheWrongShape() async {
        let transport = StubTransport()
        await #expect(throws: RelayError.malformed) {
            try await client(transport, pairing: "../other").confirm()
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func aRelayAddressWithAPathOrCredentialsIsCalledAtItsOriginOnly() async throws {
        let transport = StubTransport([StubTransport.Reply(status: 204, body: Data())])
        try await client(transport, base: URL(string: "https://user:pw@relay.example.com/some/where?x=1")!).confirm()
        #expect(transport.requests.first?.url?.absoluteString == "https://relay.example.com/v1/pairings/\(testPairing)/confirm")
    }

    @Test func islandCountsAreHeldToWhatTheRelayAccepts() async throws {
        let transport = StubTransport([json(#"{"delivered":"alert"}"#)])

        let delivered = try await client(transport).island(.start, ideas: 5000, signIns: -3)

        let request = try #require(transport.requests.first)
        let sent = try body(request)
        #expect(sent["command"] as? String == "start")
        #expect(sent["ideas"] as? Int == 999)
        #expect(sent["signIns"] as? Int == 0)
        #expect(delivered == .alert)
    }

    @Test func aClearedPushTokenIsSentAsNull() async throws {
        let transport = StubTransport([StubTransport.Reply(status: 204, body: Data())])

        try await client(transport, role: .phone).putPush(startToken: nil, deviceToken: "abcd", activitiesEnabled: false)

        let request = try #require(transport.requests.first)
        let sent = try body(request)
        #expect(sent["startToken"] is NSNull)
        #expect(sent["deviceToken"] as? String == "abcd")
        #expect(sent["activitiesEnabled"] as? Bool == false)
    }

    @Test func creatingAPairingSendsTheAdminTokenAndTheTokensHashButNoSecret() async throws {
        let transport = StubTransport([StubTransport.Reply(status: 201, body: Data())])
        let offer = PairingOffer.make(relay: base, mac: devices.mac, now: now)

        try await RelayClient.createPairing(for: offer, adminToken: "admin-secret", transport: transport)

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/v1/pairings")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer admin-secret")
        #expect(request.value(forHTTPHeaderField: "X-SV-Signature") == nil)
        let sent = try body(request)
        #expect(Set(sent.keys) == ["pairing", "macSigning", "enrollmentHash", "expires"])
        #expect(sent["enrollmentHash"] as? String == offer.enrollmentTokenHash)
        #expect(sent["macSigning"] as? String == devices.mac.signing.base64EncodedString())
    }

    @Test func enrollingPresentsTheTokenAndSendsTheSealedHello() async throws {
        let transport = StubTransport([StubTransport.Reply(status: 204, body: Data())])
        let offer = PairingOffer.make(relay: base, mac: devices.mac, now: now)
        let hello = try PairingHello.seal(devices.phone, offer: offer)

        try await RelayClient.enroll(offer: offer, phoneSigning: devices.phone.signing, hello: hello, transport: transport)

        let request = try #require(transport.requests.first)
        #expect(request.url?.path == "/v1/pairings/\(offer.pairing)/enroll")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Base64URL.encode(offer.enrollmentToken))")
        let sent = try body(request)
        #expect(Set(sent.keys) == ["phoneSigning", "hello"])
        #expect(sent["hello"] as? String == hello.base64EncodedString())
    }
}
