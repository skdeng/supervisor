import CryptoKit
import Foundation
import Testing

@testable import CompanionLink

@Suite struct PairingOfferTests {
    let devices = TestDevices()
    let relay = URL(string: "https://relay.example.com")!
    let now = Date(timeIntervalSince1970: 1_763_900_000)

    private func offer() -> PairingOffer {
        PairingOffer.make(relay: relay, mac: devices.mac, now: now)
    }

    private func text(replacing change: (inout [String: Any]) -> Void) throws -> String {
        let encoded = try offer().text
        let data = try #require(Base64URL.decode(String(encoded.dropFirst("SVPAIR1:".count))))
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&fields)
        return "SVPAIR1:" + Base64URL.encode(try JSONSerialization.data(withJSONObject: fields))
    }

    @Test func aScannedCodeReadsBackAsTheOfferShown() throws {
        let shown = offer()
        #expect(PairingOffer(text: try shown.text) == shown)
    }

    @Test func twoOffersShareNeitherPairingNorToken() {
        let first = offer()
        let second = offer()
        #expect(first.pairing != second.pairing)
        #expect(first.enrollmentTokenHash != second.enrollmentTokenHash)
    }

    @Test func whatTheRelayIsGivenRevealsNeitherTheSecretNorTheHelloKey() {
        let shown = offer()
        let helloKey = shown.helloKey.withUnsafeBytes { Data($0) }

        #expect(shown.enrollmentToken != shown.secret)
        #expect(helloKey != shown.secret)
        #expect(helloKey != shown.enrollmentToken)
        #expect(shown.enrollmentTokenHash.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil)
        #expect(shown.enrollmentTokenHash != shown.enrollmentToken.map { String(format: "%02x", $0) }.joined())
    }

    @Test func anOfferRunsOutAfterFiveMinutes() {
        let shown = offer()
        #expect(!shown.isExpired(now: now.addingTimeInterval(299)))
        #expect(shown.isExpired(now: now.addingTimeInterval(300)))
    }

    @Test func aRelayThatIsNotHTTPSIsRefused() throws {
        #expect(PairingOffer(text: try text { $0["relay"] = "http://relay.example.com" }) == nil)
    }

    @Test func aRelayAddressCarryingCredentialsIsRefused() throws {
        #expect(PairingOffer(text: try text { $0["relay"] = "https://user:pass@relay.example.com" }) == nil)
    }

    @Test(arguments: ["short", "has space in the middle of it", "new\nline-new-line-new-line", String(repeating: "a", count: 65)])
    func aPairingIDOfTheWrongShapeIsRefused(_ pairing: String) throws {
        #expect(PairingOffer(text: try text { $0["pairing"] = pairing }) == nil)
    }

    @Test func aSecretOfTheWrongLengthIsRefused() throws {
        #expect(PairingOffer(text: try text { $0["secret"] = Data(repeating: 1, count: 16).base64EncodedString() }) == nil)
    }

    @Test func aMacKeyOfTheWrongLengthIsRefused() throws {
        let bad = try text { fields in
            var mac = fields["mac"] as! [String: Any]
            mac["agreement"] = Data(repeating: 1, count: 31).base64EncodedString()
            fields["mac"] = mac
        }
        #expect(PairingOffer(text: bad) == nil)
    }

    @Test(arguments: ["", "SVPAIR1:", "SVPAIR2:e30", "SVPAIR1:not base64!", "https://example.com"])
    func textThatIsNotAnOfferIsRefused(_ scanned: String) {
        #expect(PairingOffer(text: scanned) == nil)
    }

    @Test func anOfferIsReadOnlyUpToTheSizeACodeCanBe() throws {
        let fits = try text { $0["relay"] = "https://relay.example.com/" + String(repeating: "a", count: 1000) }
        let tooLong = try text { $0["relay"] = "https://relay.example.com/" + String(repeating: "a", count: 2000) }
        #expect(PairingOffer(text: fits) != nil)
        #expect(PairingOffer(text: tooLong) == nil)
    }

    @Test func noTextualFormShowsTheSecret() throws {
        let shown = offer()
        var dumped = ""
        dump(shown, to: &dumped)
        #expect("\(shown)" == "PairingOffer(redacted)")
        #expect(String(reflecting: shown) == "PairingOffer(redacted)")
        #expect(!dumped.contains("secret"))
    }
}

@Suite struct PairingHelloTests {
    let devices = TestDevices()
    let now = Date(timeIntervalSince1970: 1_763_900_000)

    private func offer(mac: MacIdentity? = nil) -> PairingOffer {
        PairingOffer.make(relay: URL(string: "https://relay.example.com")!, mac: mac ?? devices.mac, now: now)
    }

    @Test func theMacReadsThePhonesKeysFromItsHello() throws {
        let shown = offer()
        let hello = try PairingHello.seal(devices.phone, offer: shown)
        #expect(try PairingHello.open(hello, offer: shown, mac: devices.macAgreement) == devices.phone)
    }

    @Test func aHelloSealedForAnotherOfferDoesNotOpen() throws {
        let hello = try PairingHello.seal(devices.phone, offer: offer())
        #expect(throws: CompanionError.badSignature) {
            try PairingHello.open(hello, offer: offer(), mac: devices.macAgreement)
        }
    }

    @Test func aHelloFromSomeoneWhoKnowsEverythingButTheSecretDoesNotOpen() throws {
        let shown = offer()
        let guessed = PairingOffer(
            relay: shown.relay,
            pairing: shown.pairing,
            mac: shown.mac,
            secret: Data(repeating: 9, count: 32),
            expires: shown.expires
        )
        let hello = try PairingHello.seal(devices.phone, offer: guessed)
        #expect(throws: CompanionError.badSignature) {
            try PairingHello.open(hello, offer: shown, mac: devices.macAgreement)
        }
    }

    @Test func aHelloMadeForAMacWithAnotherSigningKeyDoesNotOpen() throws {
        let shown = offer()
        let otherSigning = MacIdentity(
            agreement: devices.mac.agreement,
            signing: TestDevices(seed: 70).mac.signing
        )
        let retargeted = PairingOffer(
            relay: shown.relay,
            pairing: shown.pairing,
            mac: otherSigning,
            secret: shown.secret,
            expires: shown.expires
        )
        let hello = try PairingHello.seal(devices.phone, offer: retargeted)
        #expect(throws: CompanionError.badSignature) {
            try PairingHello.open(hello, offer: shown, mac: devices.macAgreement)
        }
    }

    @Test func aHostileDeviceNameIsCleanedOnTheMac() throws {
        let shown = offer()
        var fields = try #require(
            JSONSerialization.jsonObject(with: try Canonical.encode(devices.phone)) as? [String: Any]
        )
        fields["name"] = "Sam\u{202E}s\n iPhone\u{1B}[31m" + String(repeating: "x", count: 200)
        // Decoding assigns the fields as written, the way a phone that skipped the cleaning
        // would send them.
        let hostile = try Canonical.decode(PhoneIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(hostile.name.count > CompanionLimits.deviceNameCharacters)

        let read = try PairingHello.open(try PairingHello.seal(hostile, offer: shown), offer: shown, mac: devices.macAgreement)

        #expect(read.name.hasPrefix("Sams iPhone[31m"))
        #expect(read.name.count == CompanionLimits.deviceNameCharacters)
    }

    @Test(arguments: [Data(repeating: 0, count: 32), Data([1] + [UInt8](repeating: 0, count: 31))])
    func aHelloWithAnAgreementKeyNothingCanBeSealedToIsRefused(_ key: Data) throws {
        let shown = offer()
        let phone = devices.phone
        let unusable = PhoneIdentity(
            agreement: key,
            signing: phone.signing,
            approval: phone.approval,
            dismissal: phone.dismissal,
            name: phone.name
        )
        let hello = try PairingHello.seal(unusable, offer: shown)
        #expect(throws: CompanionError.malformed) {
            try PairingHello.open(hello, offer: shown, mac: devices.macAgreement)
        }
    }

    @Test func aHelloWithOneKeyInBothEnclaveRolesIsRefused() throws {
        let shown = offer()
        let phone = devices.phone
        let doubled = PhoneIdentity(
            agreement: phone.agreement,
            signing: phone.signing,
            approval: phone.approval,
            dismissal: phone.approval,
            name: phone.name
        )
        let hello = try PairingHello.seal(doubled, offer: shown)
        #expect(throws: CompanionError.malformed) {
            try PairingHello.open(hello, offer: shown, mac: devices.macAgreement)
        }
    }

    @Test func aHelloWithAKeyOfTheWrongLengthIsRefused() throws {
        let shown = offer()
        let phone = devices.phone
        let truncated = PhoneIdentity(
            agreement: phone.agreement,
            signing: phone.signing,
            approval: phone.approval.dropLast(),
            dismissal: phone.dismissal,
            name: phone.name
        )
        let hello = try PairingHello.seal(truncated, offer: shown)
        #expect(throws: CompanionError.malformed) {
            try PairingHello.open(hello, offer: shown, mac: devices.macAgreement)
        }
    }

    @Test func aHelloLargerThanAnIdentityCanBeIsRefused() {
        #expect(throws: CompanionError.tooLarge) {
            try PairingHello.open(Data(repeating: 0, count: 4096), offer: offer(), mac: devices.macAgreement)
        }
    }
}

@Suite struct PairingWelcomeTests {
    let devices = TestDevices()
    let value = Data(repeating: 0xA5, count: PairingWelcome.valueBytes)

    @Test func thePhoneTheMacHeardFromOpensTheWelcome() throws {
        let frame = try PairingWelcome.seal(value, pairing: testPairing, from: devices.macAgreement, to: devices.phone)
        #expect(try PairingWelcome.open(frame, pairing: testPairing, to: devices.phoneAgreement, from: devices.mac) == value)
    }

    @Test func anotherPhoneCannotOpenIt() throws {
        let frame = try PairingWelcome.seal(value, pairing: testPairing, from: devices.macAgreement, to: devices.phone)
        #expect(throws: CompanionError.badSignature) {
            try PairingWelcome.open(frame, pairing: testPairing, to: TestDevices(seed: 90).phoneAgreement, from: devices.mac)
        }
    }

    @Test func aWelcomeFromSomeoneOtherThanTheMacDoesNotOpen() throws {
        let stranger = TestDevices(seed: 40)
        let frame = try PairingWelcome.seal(value, pairing: testPairing, from: stranger.macAgreement, to: devices.phone)
        #expect(throws: CompanionError.badSignature) {
            try PairingWelcome.open(frame, pairing: testPairing, to: devices.phoneAgreement, from: devices.mac)
        }
    }

    @Test func aSnapshotFrameDoesNotOpenAsAWelcome() throws {
        let frame = try CompanionSeal.seal(
            value,
            kind: .snapshot,
            pairing: testPairing,
            binding: Data(),
            from: devices.macAgreement,
            to: devices.phoneAgreement.publicKey
        )
        #expect(throws: CompanionError.badSignature) {
            try PairingWelcome.open(frame, pairing: testPairing, to: devices.phoneAgreement, from: devices.mac)
        }
    }

    @Test func aValueOfTheWrongLengthIsNeitherSealedNorAccepted() throws {
        #expect(throws: CompanionError.malformed) {
            try PairingWelcome.seal(Data(repeating: 1, count: 8), pairing: testPairing, from: devices.macAgreement, to: devices.phone)
        }
        let short = try CompanionSeal.seal(
            Data(repeating: 1, count: 8),
            kind: .welcome,
            pairing: testPairing,
            binding: Data(),
            from: devices.macAgreement,
            to: devices.phoneAgreement.publicKey
        )
        #expect(throws: CompanionError.malformed) {
            try PairingWelcome.open(short, pairing: testPairing, to: devices.phoneAgreement, from: devices.mac)
        }
    }

    @Test func eachWelcomeDrawsItsOwnValue() {
        #expect(PairingWelcome.makeValue() != PairingWelcome.makeValue())
        #expect(PairingWelcome.makeValue().count == PairingWelcome.valueBytes)
    }
}

@Suite struct PairingCodeTests {
    let devices = TestDevices()
    let welcome = Data(repeating: 0xA5, count: PairingWelcome.valueBytes)

    private func digits(
        pairing: String = testPairing,
        mac: MacIdentity? = nil,
        phone: PhoneIdentity? = nil,
        welcome: Data? = nil
    ) -> String {
        PairingCode.digits(
            pairing: pairing,
            mac: mac ?? devices.mac,
            phone: phone ?? devices.phone,
            welcome: welcome ?? self.welcome
        )
    }

    @Test func theCodeForFixedInputsIsFourPinnedDigits() {
        #expect(digits() == "7476")
    }

    @Test func anotherPhoneShowsOtherDigits() {
        #expect(digits(phone: TestDevices(seed: 90).phone) != digits())
    }

    @Test func aPhoneThatDiffersOnlyInItsApprovalKeyShowsOtherDigits() {
        let phone = devices.phone
        let swapped = PhoneIdentity(
            agreement: phone.agreement,
            signing: phone.signing,
            approval: TestDevices(seed: 90).phone.approval,
            dismissal: phone.dismissal,
            name: phone.name
        )
        #expect(digits(phone: swapped) != digits())
    }

    @Test func anotherWelcomeValueGivesOtherDigits() {
        #expect(digits(welcome: Data(repeating: 0x5A, count: PairingWelcome.valueBytes)) != digits())
    }

    @Test func anotherPairingGivesOtherDigits() {
        #expect(digits(pairing: "YW5vdGhlci1wYWlyaW5nLWlk") != digits())
    }
}

@Suite struct DeviceNameTests {
    @Test func controlAndFormatCharactersAreRemoved() {
        let name = PhoneIdentity.displayName("Sam\u{202E}s\n iPhone\u{1B}[31m")
        #expect(name == "Sams iPhone[31m")
    }

    @Test func aLongNameIsCut() {
        #expect(PhoneIdentity.displayName(String(repeating: "n", count: 200)).count == 60)
    }
}
