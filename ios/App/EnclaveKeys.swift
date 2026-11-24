import CompanionPhone
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The two keys that sign decisions, made in the Secure Enclave.
///
/// The approval key is created so that every signature needs Face ID against the faces
/// enrolled when it was made: no passcode in its place, and no signature riding on an unlock
/// from a moment before. Enrolling another face makes the key unusable for good, and the
/// phone has to be paired again. The dismissal key needs only that the phone is unlocked.
///
/// What the Keychain holds for each is the enclave's own wrapped form of the key, which opens
/// nowhere but in this phone's enclave.
struct EnclaveKeys: PresenceKeys {
    private let keychain = PhoneKeychain(service: "com.supervisor.companion.keys")

    func make() throws -> (approval: Data, dismissal: Data) {
        discard()
        #if targetEnvironment(simulator)
        // The simulator has no Secure Enclave. Its keys are ordinary ones, with no Face ID,
        // so that the screens can be exercised there; no device build takes this path.
        let approval = P256.Signing.PrivateKey()
        let dismissal = P256.Signing.PrivateKey()
        try keychain.write(approval.rawRepresentation, account: "approval")
        try keychain.write(dismissal.rawRepresentation, account: "dismissal")
        return (approval.publicKey.x963Representation, dismissal.publicKey.x963Representation)
        #else
        guard SecureEnclave.isAvailable else { throw PhoneLinkError.keys }
        let approval = try SecureEnclave.P256.Signing.PrivateKey(
            accessControl: try Self.access([.privateKeyUsage, .biometryCurrentSet])
        )
        let dismissal = try SecureEnclave.P256.Signing.PrivateKey(
            accessControl: try Self.access([.privateKeyUsage])
        )
        try keychain.write(approval.dataRepresentation, account: "approval")
        try keychain.write(dismissal.dataRepresentation, account: "dismissal")
        // The enrolled faces as they are now, to tell later whether they changed.
        if let faces = Self.enrolledFaces() {
            try keychain.write(faces, account: "faces")
        }
        return (approval.publicKey.x963Representation, dismissal.publicKey.x963Representation)
        #endif
    }

    func signApproval(_ message: Data) async throws -> Data {
        guard case let .found(stored) = keychain.read("approval") else { throw PhoneLinkError.keys }
        #if targetEnvironment(simulator)
        return try P256.Signing.PrivateKey(rawRepresentation: stored).signature(for: message).rawRepresentation
        #else
        // The enclave refuses in one way for every cause, so the causes that are not the
        // person declining are told apart before it is asked.
        guard let faces = Self.enrolledFaces() else { throw PhoneLinkError.presenceUnavailable }
        if case let .found(atPairing) = keychain.read("faces"), atPairing != faces {
            throw PhoneLinkError.keys
        }
        let context = LAContext()
        context.localizedReason = "Approve this for ProVisor to do"
        return try await Task.detached {
            do {
                let key = try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: stored,
                    authenticationContext: context
                )
                return try key.signature(for: message).rawRepresentation
            } catch {
                throw PhoneLinkError.presenceDeclined
            }
        }.value
        #endif
    }

    func signDismissal(_ message: Data) async throws -> Data {
        guard case let .found(stored) = keychain.read("dismissal") else { throw PhoneLinkError.keys }
        #if targetEnvironment(simulator)
        return try P256.Signing.PrivateKey(rawRepresentation: stored).signature(for: message).rawRepresentation
        #else
        do {
            return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored)
                .signature(for: message).rawRepresentation
        } catch {
            throw PhoneLinkError.keys
        }
        #endif
    }

    func discard() {
        keychain.delete("approval")
        keychain.delete("dismissal")
        keychain.delete("faces")
    }

    /// What identifies the set of enrolled faces, or nil while Face ID cannot be used: it is
    /// switched off, has no face enrolled, or is locked after failed tries.
    private static func enrolledFaces() -> Data? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return context.domainState.biometry.stateHash
    }

    private static func access(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        guard let control = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            flags,
            nil
        ) else { throw PhoneLinkError.keys }
        return control
    }
}
