import CompanionLink
import Foundation
import Network
import Testing

/// A server on this machine that answers every connection with the same bytes and counts the
/// connections it took.
private final class CannedServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var taken = 0

    var connections: Int { lock.withLock { taken } }
    private(set) var port: UInt16 = 0

    init(answering response: Data) async throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?.taken += 1 }
            connection.start(queue: .global())
            // The request is read until its blank line, then the canned answer is sent.
            Self.readRequest(on: connection) {
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = NSLock()
            nonisolated(unsafe) var done = false
            listener.stateUpdateHandler = { state in
                let first: Bool = resumed.withLock {
                    guard !done else { return false }
                    switch state {
                    case .ready, .failed, .cancelled:
                        done = true
                        return true
                    default:
                        return false
                    }
                }
                guard first else { return }
                if case .ready = state {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: URLError(.cannotConnectToHost))
                }
            }
            listener.start(queue: .global())
        }
        port = listener.port?.rawValue ?? 0
    }

    func stop() { listener.cancel() }

    private static func readRequest(on connection: NWConnection, buffer: Data = Data(), then done: @escaping @Sendable () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let gathered = buffer + (data ?? Data())
            if gathered.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
                done()
            } else {
                readRequest(on: connection, buffer: gathered, then: done)
            }
        }
    }

    static func response(status: String, headers: [String] = [], body: Data = Data()) -> Data {
        let lines = ["HTTP/1.1 \(status)", "Connection: close"] + headers + ["Content-Length: \(body.count)", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8) + body
    }
}

@Suite struct RelayTransportTests {
    private func request(to server: CannedServer, path: String = "/v1/x") -> URLRequest {
        URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
    }

    @Test func anAnswerWithinTheLimitIsReturnedWhole() async throws {
        let server = try await CannedServer(answering: CannedServer.response(status: "200 OK", body: Data(#"{"ok":true}"#.utf8)))
        defer { server.stop() }

        let (data, response) = try await URLSessionRelayTransport().send(request(to: server), limit: 1024)

        #expect(response.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == #"{"ok":true}"#)
    }

    @Test func aRedirectIsHandedBackAndNeverFollowed() async throws {
        let elsewhere = try await CannedServer(answering: CannedServer.response(status: "200 OK", body: Data("followed".utf8)))
        defer { elsewhere.stop() }
        let server = try await CannedServer(answering: CannedServer.response(
            status: "307 Temporary Redirect",
            headers: ["Location: http://127.0.0.1:\(elsewhere.port)/elsewhere"]
        ))
        defer { server.stop() }

        let (data, response) = try await URLSessionRelayTransport().send(request(to: server), limit: 1024)

        #expect(response.statusCode == 307)
        #expect(data.isEmpty)
        #expect(elsewhere.connections == 0)
    }

    @Test func anAnswerDeclaredLargerThanTheLimitIsNotRead() async throws {
        let server = try await CannedServer(answering: CannedServer.response(status: "200 OK", body: Data(repeating: 0x20, count: 4096)))
        defer { server.stop() }

        await #expect(throws: RelayError.unreachable) {
            try await URLSessionRelayTransport().send(request(to: server), limit: 1024)
        }
    }

    @Test func anAnswerThatRunsPastTheLimitWithoutDeclaringItsLengthIsCutOff() async throws {
        // No Content-Length: the body runs until the server closes the connection.
        let head = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)
        let server = try await CannedServer(answering: head + Data(repeating: 0x20, count: 4096))
        defer { server.stop() }

        await #expect(throws: RelayError.unreachable) {
            try await URLSessionRelayTransport().send(request(to: server), limit: 1024)
        }
    }
}
