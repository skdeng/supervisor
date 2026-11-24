import CompanionLink
import Foundation

/// Passes requests through to a relay, holding back the kinds a test names until it lets them
/// go, so a test can act while a request is in flight.
public final class GatedTransport: RelayTransport, @unchecked Sendable {
    private let inner: any RelayTransport
    private let lock = NSLock()
    private var gated: Set<String> = []
    private var held: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init(_ inner: any RelayTransport) {
        self.inner = inner
    }

    /// Holds every later request of this kind, named by method and last path component as in
    /// `POST confirm`.
    public func hold(_ kind: String) { lock.withLock { _ = gated.insert(kind) } }

    /// How many requests of this kind are being held.
    public func waiting(_ kind: String) -> Int { lock.withLock { held[kind]?.count ?? 0 } }

    /// Lets the held requests of this kind go on, and stops holding the kind.
    public func release(_ kind: String) {
        let continuations: [CheckedContinuation<Void, Never>] = lock.withLock {
            gated.remove(kind)
            return held.removeValue(forKey: kind) ?? []
        }
        continuations.forEach { $0.resume() }
    }

    public func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let kind = "\(request.httpMethod ?? "") \(request.url?.lastPathComponent ?? "")"
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isHeld = lock.withLock {
                guard gated.contains(kind) else { return false }
                held[kind, default: []].append(continuation)
                return true
            }
            if !isHeld { continuation.resume() }
        }
        return try await inner.send(request, limit: limit)
    }
}
