import CompanionLink
import CompanionLinkTesting
import CryptoKit
import Foundation
import Testing

@testable import SuperVisor

let companionRelayAddress = "https://relay.example.com"
let companionAdminToken = "admin-token-0123456789"

typealias FakeRelay = InMemoryRelay

/// A clock a test can move.
final class CompanionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_763_900_000)

    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

/// The phone's half of pairing, done with the package the phone app uses.
struct FakePhone {
    let agreement = Curve25519.KeyAgreement.PrivateKey()
    let signing = Curve25519.Signing.PrivateKey()
    let approval = P256.Signing.PrivateKey()
    let dismissal = P256.Signing.PrivateKey()

    var identity: PhoneIdentity {
        PhoneIdentity(
            agreement: agreement.publicKey.rawRepresentation,
            signing: signing.publicKey.rawRepresentation,
            approval: approval.publicKey.x963Representation,
            dismissal: dismissal.publicKey.x963Representation,
            name: "Sam's iPhone"
        )
    }

    func enroll(scanning code: String, through relay: FakeRelay) async throws -> PairingOffer {
        let offer = try #require(PairingOffer(text: code))
        try await RelayClient.enroll(
            offer: offer,
            phoneSigning: identity.signing,
            hello: try PairingHello.seal(identity, offer: offer),
            transport: relay
        )
        return offer
    }

    /// The digits this phone would show, once the Mac's welcome is at the relay.
    func digits(
        for offer: PairingOffer,
        through relay: FakeRelay,
        clock: @escaping @Sendable () -> Date
    ) async throws -> String {
        let client = RelayClient(base: offer.relay, pairing: offer.pairing, role: .phone, key: signing, transport: relay, clock: clock)
        let frame = try #require(try await client.welcome())
        let value = try PairingWelcome.open(frame, pairing: offer.pairing, to: agreement, from: offer.mac)
        return PairingCode.digits(pairing: offer.pairing, mac: offer.mac, phone: identity, welcome: value)
    }
}


extension FakePhone {
    /// The snapshot the relay holds for `pairing`, opened as this phone opens it.
    func snapshot(from relay: FakeRelay, pairing: CompanionPairing) throws -> Snapshot {
        let held = try #require(relay.pairings[pairing.pairing])
        return try SnapshotFrame.open(
            try #require(held.snapshot),
            revision: try #require(held.revision),
            pairing: pairing.pairing,
            to: agreement,
            from: try pairing.mac
        )
    }

    /// Sends `choice` on `item` the way the phone app does: signed by the key the choice
    /// needs, sealed to the Mac, and posted to the relay.
    @discardableResult
    func send(
        _ choice: Decision.Choice,
        on item: SnapshotItem,
        pairing: CompanionPairing,
        through relay: FakeRelay,
        made: Date,
        clock: @escaping @Sendable () -> Date
    ) async throws -> UUID {
        let decision = Decision(
            id: UUID(),
            proposal: try item.proposal().id,
            digest: item.digest,
            choice: choice,
            made: WireDate(made)
        )
        let key = choice.needsPresence ? approval : dismissal
        let signed = try DecisionSigning.sign(decision, pairing: pairing.pairing) {
            try key.signature(for: $0).rawRepresentation
        }
        let frame = try DecisionFrame.seal(
            signed,
            id: decision.id,
            pairing: pairing.pairing,
            from: agreement,
            to: try pairing.mac
        )
        let client = RelayClient(base: pairing.relay, pairing: pairing.pairing, role: .phone, key: signing, transport: relay, clock: clock)
        try await client.postDecision(id: decision.id, frame: frame)
        return decision.id
    }
}

/// A Mac already paired with `phone` through `relay`, as it is after a confirmed pairing.
@MainActor
func pairedCenter(
    with phone: FakePhone,
    through relay: FakeRelay,
    store: InMemorySecretStore = InMemorySecretStore(),
    clock: CompanionClock
) throws -> CompanionCenter {
    let signing = Curve25519.Signing.PrivateKey()
    let pairing = CompanionPairing(
        relay: URL(string: companionRelayAddress)!,
        pairing: "Zm9vYmFyYmF6cXV4MTIzNA",
        agreementKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
        signingKey: signing.rawRepresentation,
        phone: phone.identity,
        paired: clock.now
    )
    try CompanionVault(store: store).save(pairing)
    relay.hold(
        pairing.pairing,
        macSigning: signing.publicKey.rawRepresentation,
        phoneSigning: phone.identity.signing
    )
    return CompanionCenter(
        vault: CompanionVault(store: store),
        transport: relay,
        now: { clock.now },
        sleep: { _ in await Task.yield() }
    )
}

/// ProVisor as the companion sees it, with every decision put to it kept.
@MainActor
final class FakeCompanionSource: CompanionSource {
    enum Call: Equatable {
        case approve(String, option: Int, always: Bool)
        case instruct(String, reference: Int, text: String)
        case dismiss(String)
        case clear(String)
    }

    var proposals: [Proposal]
    var isActive = true
    var actingID: String?
    var queuedIDs: [String] = []
    var signInPrompts: [SignInDemand.Item] = []
    private(set) var calls: [Call] = []

    init(_ proposals: [Proposal] = []) {
        self.proposals = proposals
    }

    func refreshProposals() async {}

    func approve(_ displayed: Proposal, option: Int, always: Bool) -> DecisionRefusal? {
        calls.append(.approve(displayed.id, option: option, always: always))
        queuedIDs.append(displayed.id)
        return nil
    }

    func instruct(_ displayed: Proposal, reference: Int, text: String) -> DecisionRefusal? {
        calls.append(.instruct(displayed.id, reference: reference, text: text))
        return nil
    }

    func dismiss(displayed: Proposal) -> DecisionRefusal? {
        calls.append(.dismiss(displayed.id))
        proposals.removeAll { $0.id == displayed.id }
        return nil
    }

    func clear(displayed: Proposal) -> DecisionRefusal? {
        calls.append(.clear(displayed.id))
        return nil
    }
}
