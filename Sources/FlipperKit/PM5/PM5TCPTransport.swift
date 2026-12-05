#if canImport(Network)
import Foundation
import Network

public enum PM5TCPTarget {
    public static let defaultPort: UInt16 = 18888

    public static func parse(_ raw: String) throws -> (host: String, port: UInt16) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("tcp:") {
            trimmed = String(trimmed.dropFirst(4))
        }
        guard !trimmed.isEmpty else {
            throw PM5Error.invalidArgument("TCP host cannot be empty")
        }
        if trimmed.hasPrefix("[") {
            guard let closeBracket = trimmed.firstIndex(of: "]") else {
                throw PM5Error.invalidArgument("Invalid IPv6 host syntax")
            }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeBracket])
            let rest = trimmed[trimmed.index(after: closeBracket)...]
            if rest.isEmpty {
                return (host, defaultPort)
            }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else {
                throw PM5Error.invalidArgument("Invalid TCP port")
            }
            return (host, port)
        }
        let colonCount = trimmed.filter { $0 == ":" }.count
        if colonCount == 1, let idx = trimmed.firstIndex(of: ":") {
            let host = String(trimmed[..<idx])
            let portStr = String(trimmed[trimmed.index(after: idx)...])
            guard !host.isEmpty, let port = UInt16(portStr), port > 0 else {
                throw PM5Error.invalidArgument("Invalid TCP host or port")
            }
            return (host, port)
        }
        return (trimmed, defaultPort)
    }
}

/// Raw TCP byte-stream transport for Proxmark 5 BWM Wi-Fi (`host[:18888]`).
public final class PM5TCPTransport: FlipperTransport, @unchecked Sendable {
    public let incoming: AsyncStream<Data>
    private let incomingContinuation: AsyncStream<Data>.Continuation
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "pm5.tcp.transport")
    private var isClosed = false
    private var isSending = false
    private var sendWaiters: [CheckedContinuation<Void, Error>] = []

    private init(connection: NWConnection) {
        var cont: AsyncStream<Data>.Continuation!
        incoming = AsyncStream { cont = $0 }
        incomingContinuation = cont
        self.connection = connection
    }

    public static func connect(target: String, timeout: Duration = .seconds(8)) async throws -> PM5TCPTransport {
        let parsed = try PM5TCPTarget.parse(target)
        guard let port = NWEndpoint.Port(rawValue: parsed.port) else {
            throw PM5Error.invalidArgument("Invalid TCP port \(parsed.port)")
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(parsed.host), port: port, using: params)
        let transport = PM5TCPTransport(connection: conn)
        try await transport.awaitConnected(timeout: timeout)
        return transport
    }

    private func awaitConnected(timeout: Duration) async throws {
        final class ConnectBox: @unchecked Sendable {
            var settled = false
            var workItem: DispatchWorkItem?
        }
        let box = ConnectBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    self.connection.stateUpdateHandler = { [weak self] state in
                        guard let self, !box.settled else { return }
                        switch state {
                        case .ready:
                            box.settled = true
                            box.workItem?.cancel()
                            self.installClosedHandler()
                            self.startReceiveLoop()
                            continuation.resume()
                        case .failed(let error):
                            box.settled = true
                            box.workItem?.cancel()
                            self.finish(error: error)
                            continuation.resume(throwing: PM5Error.transport(error.localizedDescription))
                        case .cancelled:
                            box.settled = true
                            box.workItem?.cancel()
                            self.finish(error: nil)
                            continuation.resume(throwing: PM5Error.notConnected)
                        default:
                            break
                        }
                    }

                    let nanoseconds = max(1, Int64(timeout.components.seconds) * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000)
                    let timer = DispatchWorkItem { [weak self] in
                        guard let self, !box.settled else { return }
                        box.settled = true
                        self.connection.cancel()
                        self.finish(error: nil)
                        continuation.resume(throwing: PM5Error.timeout)
                    }
                    box.workItem = timer
                    self.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: nanoseconds)), execute: timer)
                    self.connection.start(queue: self.queue)
                }
            }
        } onCancel: {
            queue.async {
                guard !box.settled else { return }
                box.settled = true
                box.workItem?.cancel()
                self.connection.cancel()
                self.finish(error: nil)
            }
        }
    }

    private func installClosedHandler() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                self?.finish(error: error)
            case .cancelled:
                self?.finish(error: nil)
            default:
                break
            }
        }
    }

    private func startReceiveLoop() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.incomingContinuation.yield(data)
            }
            if error != nil || isComplete {
                self.finish(error: error)
                return
            }
            self.startReceiveLoop()
        }
    }

    private func finish(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        let err = error.map { PM5Error.transport($0.localizedDescription) } ?? PM5Error.notConnected
        for waiter in sendWaiters { waiter.resume(throwing: err) }
        sendWaiters.removeAll()
        isSending = false
        incomingContinuation.finish()
    }

    private func acquireSend() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.isClosed {
                    continuation.resume(throwing: PM5Error.notConnected)
                } else if self.isSending {
                    self.sendWaiters.append(continuation)
                } else {
                    self.isSending = true
                    continuation.resume()
                }
            }
        }
    }

    private func releaseSend() {
        queue.async {
            if !self.isClosed, !self.sendWaiters.isEmpty {
                self.sendWaiters.removeFirst().resume()
            } else {
                self.isSending = false
            }
        }
    }

    public func send(_ data: Data) async throws {
        try await acquireSend()
        defer { releaseSend() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed else {
                    continuation.resume(throwing: PM5Error.notConnected)
                    return
                }
                self.connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: PM5Error.transport(error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                })
            }
        }
    }

    public func close() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                self.connection.cancel()
                self.finish(error: nil)
                done.resume()
            }
        }
    }
}
#endif
