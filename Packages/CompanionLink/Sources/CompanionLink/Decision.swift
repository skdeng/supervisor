import CryptoKit
import Foundation

/// What the person chose on the phone for one proposal, naming the exact bytes they were
/// shown.
public struct Decision: Codable, Equatable, Sendable {
    public enum Choice: Codable, Equatable, Sendable {
        /// Carry out one of the proposal's own options. `always` also accepts the standing
        /// rule the proposal offered, which goes with its first option.
        case approve(option: Int, always: Bool)
        /// Carry out the person's own words. `reference` is the option that was on screen
        /// beside the text box.
        case instruct(text: String, reference: Int)
        /// Decline a proposal that still awaits a decision.
        case dismiss
        /// Take a finished proposal's result off the list.
        case clear

        /// Whether the choice starts a run or makes a rule, and so needs the person's face.
        public var needsPresence: Bool {
            switch self {
            case .approve, .instruct: true
            case .dismiss, .clear: false
            }
        }

        /// Whether a screen showing `proposal` offers this choice. The phone sends only what
        /// passes, and the Mac acts only on what passes for the copy it holds: a rule is
        /// accepted only beside the first option of a proposal that offers one, a proposal
        /// about ProVisor itself is never approved, and only a finished proposal still
        /// showing its result is cleared.
        public func isOffered(by proposal: WireProposal) -> Bool {
            switch self {
            case let .approve(option, always):
                guard proposal.isOpen, !proposal.isImprovement, proposal.options.indices.contains(option)
                else { return false }
                return !always || (option == 0 && proposal.standingOffer != nil)
            case let .instruct(text, reference):
                return proposal.isOpen && !proposal.isImprovement
                    && proposal.options.indices.contains(reference)
                    && CompanionLimits.instructionFits(text)
            case .dismiss:
                return proposal.isOpen
            case .clear:
                return proposal.status == .done && !proposal.isCleared
            }
        }
    }

    /// Made up by the phone for each tap. The Mac acts on one id once and remembers it for
    /// longer than `isTimely` would let it be taken again.
    public let id: UUID
    public let proposal: String
    /// The digest of the `SnapshotItem.encoded` bytes the phone rendered.
    public let digest: LabelledDigest
    public let choice: Choice
    /// The phone's clock at the tap.
    public let made: WireDate

    public init(id: UUID, proposal: String, digest: LabelledDigest, choice: Choice, made: WireDate) {
        self.id = id
        self.proposal = proposal
        self.digest = digest
        self.choice = choice
        self.made = made
    }

    /// Whether the Mac may still act on it at `now`: made within the last
    /// `CompanionLimits.decisionLifetime`, and no further ahead of the Mac's clock than
    /// `CompanionLimits.clockAllowance`. Written as one range test, which a time that is not
    /// a number fails.
    public func isTimely(at now: Date) -> Bool {
        let age = now.timeIntervalSince(made.date)
        return (-CompanionLimits.clockAllowance...CompanionLimits.decisionLifetime).contains(age)
    }
}

/// A decision's bytes with the phone's signature over them.
public struct SignedDecision: Codable, Equatable, Sendable {
    public let encoded: Data
    /// ECDSA P-256 over `DecisionSigning.message`, raw `r || s`.
    public let signature: Data

    public init(encoded: Data, signature: Data) {
        self.encoded = encoded
        self.signature = signature
    }
}

public enum DecisionSigning {
    /// The bytes a decision's signature covers: its encoding under the pairing it was made
    /// in, so a signature lifted from one pairing verifies in no other. The parts are joined
    /// by a zero byte, which a pairing id of the accepted shape cannot contain; any other id
    /// is refused, so the join stays unambiguous.
    public static func message(pairing: String, encoded: Data) throws -> Data {
        guard PairingOffer.isValidPairingID(pairing) else { throw CompanionError.malformed }
        return Data("SuperVisor companion decision v1".utf8) + Data([0]) + Data(pairing.utf8) + Data([0]) + encoded
    }

    /// `signer` produces the raw ECDSA signature. On the phone it is a Secure Enclave key:
    /// the approval key for a choice that needs presence, the dismissal key otherwise.
    public static func sign(
        _ decision: Decision,
        pairing: String,
        with signer: (Data) throws -> Data
    ) throws -> SignedDecision {
        let encoded = try Canonical.encode(decision)
        return SignedDecision(
            encoded: encoded,
            signature: try signer(try message(pairing: pairing, encoded: encoded))
        )
    }

    /// The decision, once its signature verifies under the key its choice needs.
    ///
    /// An ECDSA signature has a second valid form for the same message, so two different
    /// `SignedDecision` values can carry one decision. Whatever counts a decision once counts
    /// by `Decision.id`, which is signed, and never by the signature or the frame.
    public static func verify(
        _ signed: SignedDecision,
        pairing: String,
        phone: PhoneIdentity
    ) throws -> Decision {
        guard let decision = try? Canonical.decode(Decision.self, from: signed.encoded) else {
            throw CompanionError.malformed
        }
        let key = decision.choice.needsPresence ? try phone.approvalKey() : try phone.dismissalKey()
        let message = try message(pairing: pairing, encoded: signed.encoded)
        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signed.signature),
              key.isValidSignature(signature, for: message)
        else { throw CompanionError.badSignature }
        return decision
    }
}

/// A signed decision as a sealed frame.
public enum DecisionFrame {
    public static func seal(
        _ signed: SignedDecision,
        id: UUID,
        pairing: String,
        from phone: Curve25519.KeyAgreement.PrivateKey,
        to mac: MacIdentity
    ) throws -> Data {
        let frame = try CompanionSeal.seal(
            try Canonical.encode(signed),
            kind: .decision,
            pairing: pairing,
            binding: binding(id: id),
            from: phone,
            to: try mac.agreementKey()
        )
        guard frame.count <= CompanionLimits.sealedDecisionBytes else { throw CompanionError.tooLarge }
        return frame
    }

    /// Opens the frame the relay filed under `id` and verifies the signature inside. A frame
    /// that opens to a decision with another id is refused, so the id the Mac records as used
    /// is the one the phone signed.
    public static func open(
        _ frame: Data,
        id: UUID,
        pairing: String,
        to mac: Curve25519.KeyAgreement.PrivateKey,
        from phone: PhoneIdentity
    ) throws -> Decision {
        guard frame.count <= CompanionLimits.sealedDecisionBytes else { throw CompanionError.tooLarge }
        let plaintext = try CompanionSeal.open(
            frame,
            kind: .decision,
            pairing: pairing,
            binding: binding(id: id),
            to: mac,
            from: try phone.agreementKey()
        )
        guard let signed = try? Canonical.decode(SignedDecision.self, from: plaintext) else {
            throw CompanionError.malformed
        }
        let decision = try DecisionSigning.verify(signed, pairing: pairing, phone: phone)
        guard decision.id == id else { throw CompanionError.mismatch }
        return decision
    }

    static func binding(id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }
}
