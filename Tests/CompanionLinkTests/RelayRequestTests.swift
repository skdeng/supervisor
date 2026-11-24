import CompanionLink
import CryptoKit
import Foundation
import Testing

@Suite struct RelayRequestSignatureTests {
    struct Vector: Decodable {
        let publicKey: Data
        let method: String
        let path: String
        let body: Data
        let time: Int64
        let nonce: String
        let role: RelayRequestSignature.Role
        let canonical: String
        let signature: Data
    }

    private func vector() throws -> Vector {
        let file = repositoryRoot().appendingPathComponent("Packages/CompanionLink/Vectors/relay-request.json")
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: file))
    }

    @Test func theSignedBytesMatchTheSharedVector() throws {
        let vector = try vector()
        let canonical = try #require(RelayRequestSignature.canonical(
            method: vector.method,
            path: vector.path,
            body: vector.body,
            time: vector.time,
            nonce: vector.nonce,
            role: vector.role
        ))
        #expect(String(decoding: canonical, as: UTF8.self) == vector.canonical)
    }

    @Test func theSharedVectorsSignatureVerifies() throws {
        let vector = try vector()
        let signature = RelayRequestSignature(
            role: vector.role,
            time: vector.time,
            nonce: vector.nonce,
            signature: vector.signature
        )
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: vector.publicKey)
        #expect(signature.verifies(method: vector.method, path: vector.path, body: vector.body, key: key))
        #expect(!signature.verifies(method: vector.method, path: vector.path + "x", body: vector.body, key: key))
    }

    @Test func aSignedRequestVerifiesOnlyAsItWasSent() throws {
        let devices = TestDevices()
        let body = Data("{}".utf8)
        let signature = try RelayRequestSignature.sign(
            method: "post",
            path: "/v1/pairings/\(testPairing)/decisions",
            body: body,
            role: .phone,
            key: devices.phoneSigning,
            now: Date(timeIntervalSince1970: 1_763_900_000)
        )
        let key = devices.phoneSigning.publicKey
        let path = "/v1/pairings/\(testPairing)/decisions"

        #expect(signature.time == 1_763_900_000)
        #expect(signature.verifies(method: "POST", path: path, body: body, key: key))
        #expect(!signature.verifies(method: "PUT", path: path, body: body, key: key))
        #expect(!signature.verifies(method: "POST", path: path, body: Data("{ }".utf8), key: key))
        #expect(!signature.verifies(method: "POST", path: path, body: body, key: devices.macSigning.publicKey))

        let asMac = RelayRequestSignature(role: .mac, time: signature.time, nonce: signature.nonce, signature: signature.signature)
        #expect(!asMac.verifies(method: "POST", path: path, body: body, key: key))
    }

    @Test func aRequestWithALineFeedInAPartIsNotSigned() {
        let devices = TestDevices()
        #expect(RelayRequestSignature.canonical(method: "GET", path: "/v1/x\nmac", body: Data(), time: 1, nonce: "n", role: .mac) == nil)
        #expect(RelayRequestSignature.canonical(method: "GET", path: "/v1/x", body: Data(), time: 1, nonce: "n\n", role: .mac) == nil)
        #expect(throws: CompanionError.malformed) {
            try RelayRequestSignature.sign(
                method: "GET\nPUT",
                path: "/v1/x",
                body: Data(),
                role: .mac,
                key: devices.macSigning,
                now: Date(timeIntervalSince1970: 1_763_900_000)
            )
        }
    }

    @Test func everyRequestCarriesItsOwnNonce() throws {
        let devices = TestDevices()
        let now = Date(timeIntervalSince1970: 1_763_900_000)
        let first = try RelayRequestSignature.sign(method: "GET", path: "/v1/x", body: Data(), role: .mac, key: devices.macSigning, now: now)
        let second = try RelayRequestSignature.sign(method: "GET", path: "/v1/x", body: Data(), role: .mac, key: devices.macSigning, now: now)
        #expect(first.nonce != second.nonce)
        #expect(Set(first.headers.keys) == ["X-SV-Role", "X-SV-Time", "X-SV-Nonce", "X-SV-Signature"])
    }
}
