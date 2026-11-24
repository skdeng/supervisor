import CryptoKit
import Foundation

/// Sends one request to the relay and returns what came back, reading no more than `limit`
/// bytes of the answer.
public protocol RelayTransport: Sendable {
    func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
}

public enum RelayError: Error, Equatable, Sendable {
    /// The relay's word for a request whose time is too far from the relay's clock.
    public static let clockSkewWord = "clock_skew"

    /// Whether the relay refused because this device's clock is off, which it says whatever
    /// else the request held.
    public var isClockSkew: Bool {
        self == .refused(status: 401, code: Self.clockSkewWord)
    }

    /// Whether the relay refused a signed request as one it does not recognise: a pairing it
    /// does not hold, or a signature that is not the pairing's.
    public var isUnrecognised: Bool {
        if case let .refused(status, code) = self {
            return (status == 401 && code != Self.clockSkewWord) || status == 404
        }
        return false
    }

    /// The relay answered with a status that is not success. `code` is its fixed error word.
    case refused(status: Int, code: String?)
    /// No answer: the network, the relay, or a response larger than the route can return.
    case unreachable
    /// An answer that is not what the route returns.
    case malformed
}

/// The relay's endpoints as either paired device calls them (`relay/README.md`).
///
/// Everything it sends or receives beyond the envelope is a sealed frame or a public key. The
/// relay is reached over `https` only and is not trusted with anything: a caller treats every
/// frame it returns as bytes that still have to open and verify.
public struct RelayClient: Sendable {
    public enum IslandCommand: String, Codable, Sendable {
        case start, update, end
    }

    public enum Delivered: String, Codable, Sendable {
        /// The Live Activity was started, changed, or ended.
        case activity
        /// A plain alert or a badge went out in the activity's place.
        case alert
        case none
    }

    public struct SnapshotAck: Equatable, Sendable {
        /// False when the relay already held this revision or a later one.
        public let stored: Bool
        /// The revision the relay holds after the request.
        public let revision: Int64?
        public let phoneSeen: Date?

        public init(stored: Bool, revision: Int64? = nil, phoneSeen: Date?) {
            self.stored = stored
            self.revision = revision
            self.phoneSeen = phoneSeen
        }
    }

    public struct StoredSnapshot: Equatable, Sendable {
        public let revision: Int64
        public let frame: Data
        public let macSeen: Date?

        public init(revision: Int64, frame: Data, macSeen: Date?) {
            self.revision = revision
            self.frame = frame
            self.macSeen = macSeen
        }
    }

    public struct QueuedDecision: Equatable, Sendable {
        public let id: UUID
        public let frame: Data

        public init(id: UUID, frame: Data) {
            self.id = id
            self.frame = frame
        }
    }

    public struct DecisionBatch: Equatable, Sendable {
        public let decisions: [QueuedDecision]
        public let phoneSeen: Date?

        public init(decisions: [QueuedDecision], phoneSeen: Date?) {
            self.decisions = decisions
            self.phoneSeen = phoneSeen
        }
    }

    /// The largest response read from each kind of route. A snapshot is one frame as base64;
    /// a batch is at most 20 decision frames.
    static let snapshotResponseBytes = 1 << 20
    static let responseBytes = 256 << 10

    let base: URL
    let pairing: String
    let role: RelayRequestSignature.Role
    let key: Curve25519.Signing.PrivateKey
    let transport: any RelayTransport
    let clock: @Sendable () -> Date

    public init(
        base: URL,
        pairing: String,
        role: RelayRequestSignature.Role,
        key: Curve25519.Signing.PrivateKey,
        transport: any RelayTransport,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.base = base
        self.pairing = pairing
        self.role = role
        self.key = key
        self.transport = transport
        self.clock = clock
    }

    // MARK: - Pairing

    /// Registers the pairing an offer names. The Mac calls it, with the relay's admin token,
    /// before it shows the offer.
    public static func createPairing(
        for offer: PairingOffer,
        adminToken: String,
        transport: any RelayTransport
    ) async throws {
        struct Body: Encodable {
            let pairing: String
            let macSigning: Data
            let enrollmentHash: String
            let expires: Int64
        }
        let body = try JSONEncoder().encode(Body(
            pairing: offer.pairing,
            macSigning: offer.mac.signing,
            enrollmentHash: offer.enrollmentTokenHash,
            expires: offer.expires
        ))
        var request = try bare(offer.relay, method: "POST", path: "/v1/pairings", body: body)
        request.setValue("Bearer \(adminToken)", forHTTPHeaderField: "Authorization")
        _ = try await perform(request, transport: transport, limit: responseBytes)
    }

    /// Presents the offer's enrollment token with the phone's signing key and its sealed
    /// hello. The relay takes one enrollment per pairing.
    public static func enroll(
        offer: PairingOffer,
        phoneSigning: Data,
        hello: Data,
        transport: any RelayTransport
    ) async throws {
        struct Body: Encodable {
            let phoneSigning: Data
            let hello: Data
        }
        let body = try JSONEncoder().encode(Body(phoneSigning: phoneSigning, hello: hello))
        var request = try bare(offer.relay, method: "POST", path: "/v1/pairings/\(offer.pairing)/enroll", body: body)
        request.setValue(
            "Bearer \(Base64URL.encode(offer.enrollmentToken))",
            forHTTPHeaderField: "Authorization"
        )
        _ = try await perform(request, transport: transport, limit: responseBytes)
    }

    /// The enrolled phone's sealed hello, or nil while no phone has enrolled.
    public func hello() async throws -> Data? {
        struct Reply: Decodable { let hello: Data }
        return try await optional("GET", "hello", Reply.self)?.hello
    }

    public func putWelcome(_ frame: Data) async throws {
        struct Body: Encodable { let welcome: Data }
        _ = try await signed("PUT", "welcome", body: Body(welcome: frame))
    }

    /// The Mac's sealed welcome, or nil until the Mac has sent it.
    public func welcome() async throws -> Data? {
        struct Reply: Decodable { let welcome: Data }
        return try await optional("GET", "welcome", Reply.self)?.welcome
    }

    public func confirm() async throws {
        _ = try await signed("POST", "confirm")
    }

    /// Deletes the pairing and everything the relay holds for it.
    public func deletePairing() async throws {
        _ = try await signed("DELETE", nil)
    }

    // MARK: - Mac

    public func putSnapshot(revision: Int64, frame: Data) async throws -> SnapshotAck {
        struct Body: Encodable {
            let revision: Int64
            let frame: Data
        }
        struct Reply: Decodable {
            let stored: Bool
            let revision: Int64?
            let phoneSeenAt: Double?
        }
        let reply = try decode(
            Reply.self,
            from: try await signed("PUT", "snapshot", body: Body(revision: revision, frame: frame))
        )
        return SnapshotAck(stored: reply.stored, revision: reply.revision, phoneSeen: Self.date(reply.phoneSeenAt))
    }

    public func decisions() async throws -> DecisionBatch {
        struct Reply: Decodable {
            struct Item: Decodable {
                let id: UUID
                let frame: Data
            }

            let decisions: [Item]
            let phoneSeenAt: Double?
        }
        let reply = try decode(Reply.self, from: try await signed("GET", "decisions"))
        return DecisionBatch(
            decisions: reply.decisions.map { QueuedDecision(id: $0.id, frame: $0.frame) },
            phoneSeen: Self.date(reply.phoneSeenAt)
        )
    }

    public func deleteDecision(_ id: UUID) async throws {
        _ = try await signed("DELETE", "decisions/\(id.uuidString.lowercased())")
    }

    public func island(_ command: IslandCommand, ideas: Int, signIns: Int) async throws -> Delivered {
        struct Body: Encodable {
            let command: IslandCommand
            let ideas: Int
            let signIns: Int
        }
        struct Reply: Decodable { let delivered: Delivered }
        let body = Body(command: command, ideas: Self.count(ideas), signIns: Self.count(signIns))
        return try decode(Reply.self, from: try await signed("POST", "island", body: body)).delivered
    }

    // MARK: - Phone

    /// The newest sealed snapshot, or nil when the Mac has published none.
    public func snapshot() async throws -> StoredSnapshot? {
        struct Reply: Decodable {
            let revision: Int64
            let frame: Data
            let macSeenAt: Double?
        }
        guard let reply = try await optional("GET", "snapshot", Reply.self, limit: Self.snapshotResponseBytes)
        else { return nil }
        return StoredSnapshot(revision: reply.revision, frame: reply.frame, macSeen: Self.date(reply.macSeenAt))
    }

    public func postDecision(id: UUID, frame: Data) async throws {
        struct Body: Encodable {
            let id: String
            let frame: Data
        }
        _ = try await signed("POST", "decisions", body: Body(id: id.uuidString.lowercased(), frame: frame))
    }

    /// Tells the relay where pushes go. Tokens are hex; nil leaves the one the relay holds as
    /// it is.
    public func putPush(startToken: String?, deviceToken: String?, activitiesEnabled: Bool) async throws {
        struct Body: Encodable {
            let startToken: String?
            let deviceToken: String?
            let activitiesEnabled: Bool

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(startToken, forKey: .startToken)
                try container.encode(deviceToken, forKey: .deviceToken)
                try container.encode(activitiesEnabled, forKey: .activitiesEnabled)
            }

            enum CodingKeys: String, CodingKey { case startToken, deviceToken, activitiesEnabled }
        }
        let body = Body(startToken: startToken, deviceToken: deviceToken, activitiesEnabled: activitiesEnabled)
        _ = try await signed("PUT", "push", body: body)
    }

    // MARK: - Requests

    private func signed(_ method: String, _ leaf: String?) async throws -> Data {
        try await signed(method, leaf, bodyData: Data(), limit: Self.responseBytes)
    }

    private func signed<Body: Encodable>(_ method: String, _ leaf: String?, body: Body) async throws -> Data {
        try await signed(method, leaf, bodyData: try JSONEncoder().encode(body), limit: Self.responseBytes)
    }

    /// The route's reply decoded, or nil when the relay answers 404.
    private func optional<Reply: Decodable>(
        _ method: String,
        _ leaf: String,
        _ type: Reply.Type,
        limit: Int = RelayClient.responseBytes
    ) async throws -> Reply? {
        do {
            return try decode(type, from: try await signed(method, leaf, bodyData: Data(), limit: limit))
        } catch RelayError.refused(status: 404, _) {
            return nil
        }
    }

    private func signed(_ method: String, _ leaf: String?, bodyData: Data, limit: Int) async throws -> Data {
        guard PairingOffer.isValidPairingID(pairing) else { throw RelayError.malformed }
        let path = "/v1/pairings/\(pairing)" + (leaf.map { "/\($0)" } ?? "")
        var request = try Self.bare(base, method: method, path: path, body: bodyData)
        let signature: RelayRequestSignature
        do {
            signature = try RelayRequestSignature.sign(
                method: method,
                path: path,
                body: bodyData,
                role: role,
                key: key,
                now: clock()
            )
        } catch {
            throw RelayError.malformed
        }
        for (name, value) in signature.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return try await Self.perform(request, transport: transport, limit: limit)
    }

    /// A request to `path` under the relay's address. The relay is addressed by origin, and
    /// only over `https`.
    private static func bare(_ base: URL, method: String, path: String, body: Data) throws -> URLRequest {
        guard base.scheme == "https", let host = base.host, !host.isEmpty,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw RelayError.malformed }
        components.percentEncodedPath = path
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        guard let url = components.url else { throw RelayError.malformed }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !body.isEmpty {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func perform(
        _ request: URLRequest,
        transport: any RelayTransport,
        limit: Int
    ) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request, limit: limit)
        } catch {
            throw RelayError.unreachable
        }
        guard data.count <= limit else { throw RelayError.unreachable }
        guard (200..<300).contains(response.statusCode) else {
            struct Failure: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            throw RelayError.refused(status: response.statusCode, code: code.flatMap(Self.errorWord))
        }
        return data
    }

    private func decode<Reply: Decodable>(_ type: Reply.Type, from data: Data) throws -> Reply {
        guard let reply = try? JSONDecoder().decode(type, from: data) else { throw RelayError.malformed }
        return reply
    }

    /// The relay's error word when it is one of the fixed ones; anything else is dropped, so
    /// nothing a relay chose to say travels on into a log line.
    static func errorWord(_ word: String) -> String? {
        let known: Set<String> = [
            "bad_request", "unauthorized", "clock_skew", "not_found", "conflict", "too_large",
            "expired", "not_confirmed", "rate_limited", "unavailable",
        ]
        return known.contains(word) ? word : nil
    }

    private static func date(_ milliseconds: Double?) -> Date? {
        guard let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    /// A count as the relay accepts one.
    static func count(_ value: Int) -> Int {
        min(max(0, value), 999)
    }
}

/// The transport both apps use: a session that keeps nothing and follows no redirect.
///
/// The shared session's cache would keep each request with its headers, and a redirect would
/// carry a signed request to a host the pairing never named.
public final class URLSessionRelayTransport: NSObject, RelayTransport, URLSessionTaskDelegate {
    private let session: URLSession

    public override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        session = URLSession(configuration: configuration)
        super.init()
    }

    public func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= Int64(limit) else {
            throw RelayError.unreachable
        }
        // The declared length is the server's word; the count is what stops the read.
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw RelayError.unreachable }
            data.append(byte)
        }
        return (data, http)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
