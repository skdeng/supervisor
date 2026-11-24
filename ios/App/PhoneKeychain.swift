import CompanionLink
import CompanionPhone
import Foundation
import Security

/// Generic-password items in this app's Keychain, readable only while the phone is unlocked
/// and never carried to another device or a backup.
struct PhoneKeychain: Sendable {
    let service: String

    /// The item, `absent` when there is none, or `unavailable` when the phone is locked: the
    /// Keychain then refuses to hand over an item that is there, and that must not read as
    /// the item being gone.
    func read(_ account: String) -> Stored<Data> {
        var query = identity(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            return (item as? Data).map(Stored.found) ?? .absent
        case errSecItemNotFound:
            return .absent
        default:
            return .unavailable
        }
    }

    func write(_ data: Data, account: String) throws {
        delete(account)
        var attributes = identity(account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw PhoneLinkError.keys }
    }

    func delete(_ account: String) {
        SecItemDelete(identity(account) as CFDictionary)
    }

    private func identity(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// The phone's storage: the pairing in the Keychain, and the last snapshot (still sealed) and
/// the sent decisions in files that can be read only while the phone is unlocked and are left
/// out of backups.
struct DevicePhoneStorage: PhoneStorage {
    static let maximumPairingBytes = 16 << 10

    private let keychain = PhoneKeychain(service: "com.supervisor.companion.pairing")
    private let folder: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var folder = support.appendingPathComponent("Link", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        self.folder = folder
    }

    func pairing() -> Stored<PhonePairing> {
        switch keychain.read("pairing") {
        case .unavailable:
            return .unavailable
        case .absent:
            return .absent
        case let .found(data):
            guard data.count <= Self.maximumPairingBytes,
                  let pairing = try? JSONDecoder().decode(PhonePairing.self, from: data), pairing.isValid
            else { return .absent }
            return .found(pairing)
        }
    }

    func save(_ pairing: PhonePairing) throws {
        try keychain.write(try JSONEncoder().encode(pairing), account: "pairing")
    }

    func snapshot() -> Stored<SealedSnapshot> {
        read(SealedSnapshot.self, from: "snapshot.json", limit: 2 << 20)
    }

    func save(_ snapshot: SealedSnapshot?) {
        write(snapshot, to: "snapshot.json")
    }

    func outbox() -> Stored<PhoneOutbox> {
        read(PhoneOutbox.self, from: "outbox.json", limit: 64 << 10)
    }

    func save(_ outbox: PhoneOutbox) {
        write(outbox, to: "outbox.json")
    }

    func erase() {
        keychain.delete("pairing")
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("snapshot.json"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("outbox.json"))
    }

    /// A file that exists and cannot be read is a protected file on a locked phone.
    private func read<Value: Decodable>(_ type: Value.Type, from name: String, limit: Int) -> Stored<Value> {
        let file = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return .absent }
        guard let data = try? Data(contentsOf: file) else { return .unavailable }
        guard data.count <= limit, let value = try? JSONDecoder().decode(type, from: data) else { return .absent }
        return .found(value)
    }

    private func write<Value: Encodable>(_ value: Value?, to name: String) {
        let file = folder.appendingPathComponent(name)
        guard let value, let data = try? JSONEncoder().encode(value) else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? data.write(to: file, options: [.atomic, .completeFileProtection])
    }
}
