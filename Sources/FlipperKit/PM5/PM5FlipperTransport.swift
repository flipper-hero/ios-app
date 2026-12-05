#if !FLIPPERHERO_STORE
import Foundation
import FlipperProto

/// Bridges a proxied Proxmark 5 session over a connected Flipper Zero running
/// `/ext/apps/GPIO/pm5_bridge.fap` via RPC `AppDataExchangeRequest`.
public final class PM5FlipperTransport: FlipperTransport, @unchecked Sendable {
    public static let appPath = "/ext/apps/GPIO/pm5_bridge.fap"

    public let incoming: AsyncStream<Data>

    private enum StartSignal: Sendable {
        case started
        case closed
        case streamEnded
    }

    private let flipper: FlipperRPCClient
    private let incomingContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var readerTask: Task<Void, Never>?
    private var isClosed = false

    private init(
        flipper: FlipperRPCClient,
        incoming: AsyncStream<Data>,
        continuation: AsyncStream<Data>.Continuation
    ) {
        self.flipper = flipper
        self.incoming = incoming
        self.incomingContinuation = continuation
    }

    public static func connect(
        flipper: FlipperRPCClient,
        startupTimeout: Duration = .seconds(12)
    ) async throws -> PM5FlipperTransport {
        let (stream, incomingContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (signalStream, signalContinuation) = AsyncStream<StartSignal>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let transport = PM5FlipperTransport(
            flipper: flipper,
            incoming: stream,
            continuation: incomingContinuation
        )

        let unsolicited = await flipper.unsolicitedMessages(bufferLimit: 256)
        let task = Task { [weak transport] in
            var signaled = false
            for await message in unsolicited {
                switch message.content {
                case .appStateResponse(let state):
                    if state.state == .appStarted {
                        if !signaled {
                            signaled = true
                            signalContinuation.yield(.started)
                            signalContinuation.finish()
                        }
                    } else if state.state == .appClosed {
                        if !signaled {
                            signaled = true
                            signalContinuation.yield(.closed)
                            signalContinuation.finish()
                        }
                        transport?.finishIncoming()
                        return
                    }
                case .appDataExchangeRequest(let packet):
                    if !packet.data.isEmpty {
                        incomingContinuation.yield(packet.data)
                    }
                default:
                    break
                }
            }
            if !signaled {
                signaled = true
                signalContinuation.yield(.streamEnded)
                signalContinuation.finish()
            }
            transport?.finishIncoming()
        }
        transport.setReaderTask(task)

        do {
            for attempt in 0 ..< 6 {
                do {
                    try await flipper.startApp(name: Self.appPath, args: "RPC")
                    break
                } catch FlipperError.rpc(let status)
                    where (status.contains("APP_SYSTEM_LOCKED") || status.lowercased().contains("systemlocked")) && attempt < 5 {
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch {
            signalContinuation.finish()
            task.cancel()
            transport.finishIncoming()
            throw error
        }

        let result: StartSignal?
        do {
            result = try await withThrowingTaskGroup(of: StartSignal?.self) { group in
                group.addTask {
                    var iterator = signalStream.makeAsyncIterator()
                    return await iterator.next() ?? .streamEnded
                }
                group.addTask {
                    try await Task.sleep(for: startupTimeout)
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
        } catch {
            signalContinuation.finish()
            task.cancel()
            transport.finishIncoming()
            try? await flipper.exitApp()
            throw error
        }

        switch result {
        case .started:
            return transport
        case .closed:
            signalContinuation.finish()
            task.cancel()
            transport.finishIncoming()
            let detail = try? await flipper.appError()
            throw PM5Error.transport(
                detail ?? "Proxmark 5 CEP bridge closed before starting (check adapter orientation and side CEP cable)"
            )
        case .streamEnded:
            signalContinuation.finish()
            task.cancel()
            transport.finishIncoming()
            throw PM5Error.notConnected
        case nil:
            signalContinuation.finish()
            task.cancel()
            transport.finishIncoming()
            try? await flipper.exitApp()
            throw PM5Error.timeout
        }
    }

    private func setReaderTask(_ task: Task<Void, Never>) {
        lock.withLock {
            if isClosed {
                task.cancel()
            } else {
                readerTask = task
            }
        }
    }

    private func finishIncoming() {
        lock.withLock {
            isClosed = true
        }
        incomingContinuation.finish()
    }

    private func checkClosed() -> Bool {
        lock.withLock { isClosed }
    }

    public func send(_ data: Data) async throws {
        guard !checkClosed() else { throw PM5Error.notConnected }
        var req = PBApp_DataExchangeRequest()
        req.data = data
        _ = try await flipper.call(.appDataExchangeRequest(req), timeout: .seconds(15))
    }

    public func close() async {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            guard !isClosed else { return nil }
            isClosed = true
            let task = readerTask
            readerTask = nil
            return task
        }
        guard taskToCancel != nil else { return }
        taskToCancel?.cancel()
        incomingContinuation.finish()

        let waitClose = await flipper.unsolicitedMessages(bufferLimit: 16)
        do {
            try await flipper.exitApp()
        } catch {
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await message in waitClose {
                    if case .appStateResponse(let state)? = message.content, state.state == .appClosed {
                        return
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }
}
#endif
