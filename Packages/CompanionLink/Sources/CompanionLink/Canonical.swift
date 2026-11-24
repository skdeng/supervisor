import CryptoKit
import Foundation

/// The one encoding every digested or signed value is written in.
///
/// Keys are sorted and nothing depends on dictionary order, so the same value always yields
/// the same bytes on one machine. A receiver never re-encodes to compare: it hashes or
/// verifies the bytes it was sent, and only the side that wrote them writes them again.
public enum Canonical {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try JSONDecoder().decode(type, from: data)
    }
}

/// A moment carried exactly.
///
/// A `Date` is a `Double`, and a decimal rendering of one can come back a bit away from where
/// it started. Two proposals that differ only in the last bit of a date are different
/// proposals to `==`, so the wire form is the bit pattern itself.
public struct WireDate: Codable, Equatable, Hashable, Sendable {
    public let bits: UInt64

    public init(_ date: Date) {
        bits = date.timeIntervalSinceReferenceDate.bitPattern
    }

    public var date: Date {
        Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        // One spelling per moment: sixteen lower-case digits, and a pattern that is a real
        // time. `UInt64(_:radix:)` alone also reads a sign and upper-case digits.
        guard text.range(of: #"\A[0-9a-f]{16}\z"#, options: .regularExpression) != nil,
              let bits = UInt64(text, radix: 16),
              Double(bitPattern: bits).isFinite
        else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "not a 16-digit bit pattern of a finite time")
            )
        }
        self.bits = bits
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        let digits = String(bits, radix: 16)
        try container.encode(String(repeating: "0", count: 16 - digits.count) + digits)
    }
}

/// SHA-256 of some bytes under a label, so a digest made for one purpose never equals one
/// made for another over the same bytes.
public struct LabelledDigest: Equatable, Hashable, Sendable, Codable {
    public let bytes: Data

    public init(label: String, of data: Data) {
        var hasher = SHA256()
        hasher.update(data: Data(label.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: data)
        bytes = Data(hasher.finalize())
    }

    public init(from decoder: Decoder) throws {
        let data = try decoder.singleValueContainer().decode(Data.self)
        guard data.count == SHA256.byteCount else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "not a SHA-256 digest")
            )
        }
        bytes = data
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bytes)
    }
}
