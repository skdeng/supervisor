import CompanionLink
import CryptoKit
import Foundation

/// The relay, held in memory, for tests of either device's side of the link.
///
/// It answers as `relay/README.md` says wherever a client could tell the difference: the
/// admin token; one enrollment per pairing, against the enrollment token's hash and before
/// the offer runs out; request signatures checked under the stored keys, with the time
/// window and each nonce taken once; a phone held off until the Mac confirms; size limits on
/// every frame; snapshot revisions that only rise; a decision queue that fills and is read a
/// page at a time. It sends no pushes: island commands and push registrations are recorded.
/// Pairings are never deleted for age, since nothing here runs on a clock.
public final class InMemoryRelay: RelayTransport, @unchecked Sendable {
    public struct Pairing: Sendable {
        public var macSigning: Data
        public var phoneSigning: Data?
        public var enrollmentHash: String
        /// Seconds since 1970 after which the offer takes no enrollment.
        public var expires: Int64 = .max
        public var macSeenAt: Double?
        var nonces: Set<String> = []
        public var hello: Data?
        public var welcome: Data?
        public var isActive = false
        public var revision: Int64?
        public var snapshot: Data?
        public var decisions: [QueuedFrame] = []
        public var phoneSeenAt: Double?
        public var push: [String: String] = [:]
    }

    public struct QueuedFrame: Sendable, Equatable {
        public let id: String
        public let frame: Data
    }

    public let adminToken: String
    private let lock = NSLock()
    private var stored: [String: Pairing] = [:]
    private var removed: Set<String> = []
    private var failure: (status: Int, word: String)?
    private var offline = false

    /// How many decisions one read returns. The relay returns twenty; a test raises this to
    /// stand for a relay that returns more than it should.
    public var decisionPageSize: Int {
        get { lock.withLock { pageSize } }
        set { lock.withLock { pageSize = newValue } }
    }

    private var pageSize = 20
    private var counts: [String: Int] = [:]
    private var commands: [String] = []
    private var deliveredAs = "activity"
    private var clock: @Sendable () -> Date

    public init(adminToken: String = "admin-token-0123456789", clock: @escaping @Sendable () -> Date = { Date() }) {
        self.adminToken = adminToken
        self.clock = clock
    }

    public var pairings: [String: Pairing] { lock.withLock { stored } }
    public var deleted: Set<String> { lock.withLock { removed } }

    /// The island commands received, each as `start 2 1`: the command, ideas, sign-ins.
    public var islandCommands: [String] { lock.withLock { commands } }

    /// How many requests of one kind arrived, named by method and last path component, as in
    /// `PUT snapshot`.
    public func count(_ request: String) -> Int { lock.withLock { counts[request, default: 0] } }

    /// Makes every later request fail with `status` and the relay's `word` for it, or pass
    /// again with a nil status.
    public func refuse(with status: Int?, word: String = "unauthorized") {
        lock.withLock { failure = status.map { ($0, word) } }
    }
    public func goOffline(_ value: Bool = true) { lock.withLock { offline = value } }

    /// What the relay says became of each island command from now on.
    public func deliver(as delivered: String) { lock.withLock { deliveredAs = delivered } }

    /// Holds a pairing that is already confirmed, as the relay holds one after pairing.
    public func hold(_ id: String, macSigning: Data, phoneSigning: Data) {
        lock.withLock {
            stored[id] = Pairing(
                macSigning: macSigning,
                phoneSigning: phoneSigning,
                enrollmentHash: "",
                isActive: true
            )
        }
    }

    /// Leaves a hello for the Mac as an enrolled phone would, with no token asked for: what a
    /// relay that had been taken over could do.
    public func plantHello(_ hello: Data, phoneSigning: Data, for id: String) {
        lock.withLock {
            stored[id]?.hello = hello
            stored[id]?.phoneSigning = phoneSigning
        }
    }

    /// Puts a decision back in the queue, as a relay that did not delete it would.
    public func redeliver(_ decision: QueuedFrame, for id: String) {
        lock.withLock { stored[id]?.decisions.append(decision) }
    }

    public func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try lock.withLock { try answer(request) }
        guard body.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2", headerFields: nil)!
        return (body, response)
    }

    private static func refusal(_ status: Int, _ word: String) -> (Int, Data) {
        (status, Data(#"{"error":"\#(word)"}"#.utf8))
    }

    private static func reply(_ fields: [String: Any]) throws -> (Int, Data) {
        (200, try JSONSerialization.data(withJSONObject: fields))
    }

    private func answer(_ request: URLRequest) throws -> (Int, Data) {
        let url = request.url!
        let method = request.httpMethod ?? ""
        let parts = url.path.split(separator: "/").map(String.init)
        counts["\(method) \(parts.count > 4 && parts[3] == "decisions" ? "decision" : parts.last ?? "")", default: 0] += 1
        if offline { throw URLError(.notConnectedToInternet) }
        if let failure { return Self.refusal(failure.status, failure.word) }
        let body = request.httpBody ?? Data()
        let fields = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        func data(_ key: String) -> Data? { (fields[key] as? String).flatMap { Data(base64Encoded: $0) } }

        if parts == ["v1", "pairings"], method == "POST" {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(adminToken)" else {
                return Self.refusal(401, "unauthorized")
            }
            guard let id = fields["pairing"] as? String, PairingOffer.isValidPairingID(id),
                  let macSigning = data("macSigning"), macSigning.count == 32,
                  let hash = fields["enrollmentHash"] as? String,
                  let expires = fields["expires"] as? Int64
            else { return Self.refusal(400, "bad_request") }
            guard stored[id] == nil else { return Self.refusal(409, "conflict") }
            stored[id] = Pairing(macSigning: macSigning, enrollmentHash: hash, expires: expires)
            return (201, Data())
        }
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "pairings", var pairing = stored[parts[2]] else {
            return Self.refusal(401, "unauthorized")
        }
        let id = parts[2]
        defer { if stored[id] != nil { stored[id] = pairing } }
        let leaf = parts.count > 3 ? parts[3] : nil

        if method == "POST", leaf == "enroll" {
            let presented = request.value(forHTTPHeaderField: "Authorization")
                .flatMap { $0.hasPrefix("Bearer ") ? Base64URL.decode(String($0.dropFirst(7))) : nil }
            let hash = presented.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            guard hash == pairing.enrollmentHash else { return Self.refusal(401, "unauthorized") }
            guard pairing.hello == nil else { return Self.refusal(409, "conflict") }
            guard Int64(clock().timeIntervalSince1970) < pairing.expires else {
                return Self.refusal(410, "expired")
            }
            guard let hello = data("hello"), let phoneSigning = data("phoneSigning"), phoneSigning.count == 32 else {
                return Self.refusal(400, "bad_request")
            }
            guard hello.count <= 2048 else { return Self.refusal(413, "too_large") }
            pairing.hello = hello
            pairing.phoneSigning = phoneSigning
            return (204, Data())
        }

        // Every other route is a signed request from one of the pairing's two devices.
        guard let time = request.value(forHTTPHeaderField: RelayRequestSignature.timeHeader).flatMap(Int64.init)
        else { return Self.refusal(401, "unauthorized") }
        guard abs(Int64(clock().timeIntervalSince1970) - time) <= RelayRequestSignature.clockAllowance else {
            return Self.refusal(401, "clock_skew")
        }
        guard let role = request.value(forHTTPHeaderField: RelayRequestSignature.roleHeader)
                .flatMap(RelayRequestSignature.Role.init(rawValue:)),
              let nonce = request.value(forHTTPHeaderField: RelayRequestSignature.nonceHeader),
              nonce.range(of: #"\A[A-Za-z0-9_-]{16,64}\z"#, options: .regularExpression) != nil,
              let signature = request.value(forHTTPHeaderField: RelayRequestSignature.signatureHeader)
                .flatMap({ Data(base64Encoded: $0) }),
              let keyData = role == .mac ? pairing.macSigning : pairing.phoneSigning,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              RelayRequestSignature(role: role, time: time, nonce: nonce, signature: signature).verifies(
                  method: method,
                  path: url.path + (url.query.map { "?\($0)" } ?? ""),
                  body: body,
                  key: key
              )
        else { return Self.refusal(401, "unauthorized") }
        guard pairing.nonces.insert("\(role.rawValue):\(nonce)").inserted else {
            return Self.refusal(401, "unauthorized")
        }
        if role == .mac {
            pairing.macSeenAt = clock().timeIntervalSince1970 * 1000
        }

        switch (role, method, leaf) {
        case (_, "DELETE", nil):
            stored[id] = nil
            removed.insert(id)
            return (204, Data())
        case (.mac, "GET", "hello"):
            guard let hello = pairing.hello else { return Self.refusal(404, "not_found") }
            return try Self.reply(["hello": hello.base64EncodedString()])
        case (.mac, "PUT", "welcome"):
            guard pairing.hello != nil, !pairing.isActive, let welcome = data("welcome") else {
                return Self.refusal(409, "conflict")
            }
            guard welcome.count <= 256 else { return Self.refusal(413, "too_large") }
            pairing.welcome = welcome
            return (204, Data())
        case (.phone, "GET", "welcome"):
            guard let welcome = pairing.welcome else { return Self.refusal(404, "not_found") }
            return try Self.reply(["welcome": welcome.base64EncodedString()])
        case (.mac, "POST", "confirm"):
            guard pairing.hello != nil, pairing.welcome != nil, !pairing.isActive else {
                return Self.refusal(409, "conflict")
            }
            pairing.isActive = true
            return (204, Data())
        case (.mac, "PUT", "snapshot"):
            guard pairing.isActive else { return Self.refusal(409, "conflict") }
            guard let revision = fields["revision"] as? Int64, let frame = data("frame") else {
                return Self.refusal(400, "bad_request")
            }
            guard frame.count <= CompanionLimits.sealedSnapshotBytes else { return Self.refusal(413, "too_large") }
            let isNewer = revision > (pairing.revision ?? .min)
            if isNewer {
                pairing.revision = revision
                pairing.snapshot = frame
            }
            return try Self.reply([
                "stored": isNewer,
                "revision": pairing.revision as Any? ?? NSNull(),
                "phoneSeenAt": pairing.phoneSeenAt as Any? ?? NSNull(),
            ])
        case (.phone, "GET", "snapshot"):
            guard pairing.isActive else { return Self.refusal(403, "not_confirmed") }
            guard let revision = pairing.revision, let frame = pairing.snapshot else {
                return Self.refusal(404, "not_found")
            }
            pairing.phoneSeenAt = clock().timeIntervalSince1970 * 1000
            return try Self.reply([
                "revision": revision,
                "frame": frame.base64EncodedString(),
                "macSeenAt": pairing.macSeenAt as Any? ?? NSNull(),
            ])
        case (.phone, "POST", "decisions"):
            guard pairing.isActive else { return Self.refusal(403, "not_confirmed") }
            guard let decision = (fields["id"] as? String).flatMap(UUID.init(uuidString:))?.uuidString.lowercased(),
                  let frame = data("frame")
            else { return Self.refusal(400, "bad_request") }
            guard frame.count <= CompanionLimits.sealedDecisionBytes else { return Self.refusal(413, "too_large") }
            if !pairing.decisions.contains(where: { $0.id == decision }) {
                guard pairing.decisions.count < 50 else { return Self.refusal(429, "rate_limited") }
                pairing.decisions.append(QueuedFrame(id: decision, frame: frame))
            }
            return (204, Data())
        case (.mac, "GET", "decisions"):
            return try Self.reply([
                "decisions": pairing.decisions.prefix(pageSize).map {
                    ["id": $0.id, "frame": $0.frame.base64EncodedString()]
                },
                "phoneSeenAt": pairing.phoneSeenAt as Any? ?? NSNull(),
            ])
        case (.mac, "DELETE", "decisions"):
            let decision = (parts.last ?? "").lowercased()
            pairing.decisions.removeAll { $0.id == decision }
            return (204, Data())
        case (.phone, "PUT", "push"):
            guard pairing.isActive else { return Self.refusal(403, "not_confirmed") }
            guard let enabled = fields["activitiesEnabled"] as? Bool else { return Self.refusal(400, "bad_request") }
            // A token that is null or left out leaves the one held as it is.
            for key in ["startToken", "deviceToken"] {
                guard let token = fields[key] as? String else { continue }
                guard token.range(of: #"\A[0-9a-fA-F]{32,200}\z"#, options: .regularExpression) != nil else {
                    return Self.refusal(400, "bad_request")
                }
                pairing.push[key] = token.lowercased()
            }
            pairing.push["activitiesEnabled"] = enabled ? "true" : "false"
            return (204, Data())
        case (.mac, "POST", "island"):
            guard pairing.isActive else { return Self.refusal(409, "conflict") }
            guard let command = fields["command"] as? String, ["start", "update", "end"].contains(command),
                  let ideas = fields["ideas"] as? Int, (0...999).contains(ideas),
                  let signIns = fields["signIns"] as? Int, (0...999).contains(signIns)
            else { return Self.refusal(400, "bad_request") }
            commands.append("\(command) \(ideas) \(signIns)")
            return try Self.reply(["delivered": deliveredAs])
        default:
            return Self.refusal(401, "unauthorized")
        }
    }
}
