import XCTest
import Network
import FlipperProto
@testable import FlipperKit

private func encodePM5Response(cmd: UInt16, status: Int8 = 0, reason: Int8 = 0, payload: Data = Data(), useCRC: Bool = true) -> Data {
    let lenNG = UInt16(payload.count & 0x7FFF) | 0x8000
    var frame = Data([0x50, 0x4D, 0x33, 0x62]) // "PM3b"
    frame.append(UInt8(lenNG & 0xFF))
    frame.append(UInt8(lenNG >> 8))
    frame.append(UInt8(bitPattern: status))
    frame.append(UInt8(bitPattern: reason))
    frame.append(UInt8(cmd & 0xFF))
    frame.append(UInt8(cmd >> 8))
    frame.append(payload)
    if useCRC {
        let crc = pm5CRC14443A(frame)
        frame.append(UInt8(crc >> 8))
        frame.append(UInt8(crc & 0xFF))
    } else {
        frame.append(0x62)
        frame.append(0x33)
    }
    return frame
}

private func hexData(_ hex: String) -> Data {
    var out = Data()
    var i = hex.startIndex
    while i < hex.endIndex {
        let next = hex.index(i, offsetBy: 2)
        out.append(UInt8(hex[i ..< next], radix: 16)!)
        i = next
    }
    return out
}

private final class SimPM5State: @unchecked Sendable {
    private let lock = NSLock()
    var cardPresent = true

    func handle(cmd: UInt16, payload: Data) -> [Data] {
        switch cmd {
        case PM5Command.ping:
            return [encodePM5Response(cmd: PM5Command.ping, payload: payload)]
        case PM5Command.capabilities:
            var d = Data(count: 18)
            d[0] = 13
            let bigbuf: UInt32 = 389_724
            d[5] = UInt8(bigbuf & 0xFF)
            d[6] = UInt8((bigbuf >> 8) & 0xFF)
            d[7] = UInt8((bigbuf >> 16) & 0xFF)
            d[8] = UInt8((bigbuf >> 24) & 0xFF)
            let bits: UInt32 = (1 << 1) | (1 << 26) | (1 << 27) | (1 << 28) | (1 << 29)
            d[9] = UInt8(bits & 0xFF)
            d[10] = UInt8((bits >> 8) & 0xFF)
            d[11] = UInt8((bits >> 16) & 0xFF)
            d[12] = UInt8((bits >> 24) & 0xFF)
            d[13] = 0xE0; d[14] = 0x0F // 4064
            d[17] = 0x06 // bwm + cep
            return [encodePM5Response(cmd: PM5Command.capabilities, payload: d)]
        case PM5Command.version:
            let text = Data("\u{1B}[32mBootrom.... v4.21611\r\nOS......... v4.21611-pm5\r\nUsercode... 0x0000FF8F\u{1B}[0m\0".utf8)
            var d = Data()
            appendUInt32LE(0x289B_0960, to: &d)
            appendUInt32LE(512, to: &d)
            appendUInt32LE(UInt32(text.count), to: &d)
            d.append(text)
            appendUInt32LE(1_048_576, to: &d)
            return [encodePM5Response(cmd: PM5Command.version, payload: d)]
        case PM5Command.bwmGetBattery:
            return [encodePM5Response(cmd: PM5Command.bwmGetBattery, payload: simBattery())]
        case PM5Command.cepStatus:
            var d = Data(count: 44)
            d[0] = 0
            d.replaceSubrange(1 ..< 20, with: simBattery())
            d.replaceSubrange(20 ..< 22, with: Data("V5".utf8))
            return [encodePM5Response(cmd: PM5Command.cepStatus, payload: d)]
        case PM5Command.bwmBle:
            var d = Data(count: 34)
            d[0] = 1; d[1] = 1; d[2] = 0
            d.replaceSubrange(3 ..< 9, with: Data("123456".utf8))
            d[9] = 11; d[10] = 11
            d.replaceSubrange(11 ..< 17, with: Data([0xF0, 0x16, 0x1D, 0xE8, 0xD1, 0x16]))
            d.replaceSubrange(17 ..< 26, with: Data("Proxmark5".utf8))
            return [encodePM5Response(cmd: PM5Command.bwmBle, payload: d)]
        case PM5Command.bwmWifi:
            let action = payload.first ?? PM5Command.bwmWifiActionStatus
            if action == PM5Command.bwmWifiActionStatus {
                return [encodePM5Response(cmd: PM5Command.bwmWifi, payload: Data([0xFF, 0, 0, 0, 0]))]
            } else if action == PM5Command.bwmWifiActionStart {
                return [encodePM5Response(cmd: PM5Command.bwmWifi, payload: Data([192, 168, 1, 55]))]
            }
            return [encodePM5Response(cmd: PM5Command.bwmWifi, payload: Data())]
        case PM5Command.bwmAutoOff:
            var d = Data(count: 15)
            d[0] = 1
            d[1] = 0x2C; d[2] = 0x01 // 300 s
            d[11] = 1; d[14] = 1
            return [encodePM5Response(cmd: PM5Command.bwmAutoOff, payload: d)]
        case PM5Command.bwmPowersave:
            return [encodePM5Response(cmd: PM5Command.bwmPowersave, payload: Data([1]))]
        case PM5Command.measureAntennaTuning:
            var d = Data(count: 284)
            appendLE32(21_920, to: &d, at: 0)
            appendLE32(22_620, to: &d, at: 4)
            appendLE32(22_620, to: &d, at: 8)
            appendLE32(40_220, to: &d, at: 12)
            appendLE32(23_600, to: &d, at: 16)
            appendLE32(99, to: &d, at: 20)
            appendLE32(95, to: &d, at: 24)
            return [encodePM5Response(cmd: PM5Command.measureAntennaTuning, payload: d)]
        case PM5Command.hfIso14443aReader:
            let dbg = encodePM5Response(cmd: PM5Command.debugPrintString, payload: Data([0, 0]) + Data("\u{1B}[36m[+] tag\u{1B}[0m".utf8))
            let present = lock.withLock { cardPresent }
            if !present {
                return [dbg, encodePM5Response(cmd: PM5Command.hfIso14443aReader, payload: Data(count: 4))]
            }
            var d = Data(count: 4 + 271)
            d[2] = 1
            d.replaceSubrange(4 ..< 11, with: Data([0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]))
            d[14] = 7
            d[15] = 0x44; d[16] = 0x00 // ATQA wire LE
            d[17] = 0x08 // SAK
            d[18] = 2
            d[19] = 0x75; d[20] = 0x77
            return [dbg, encodePM5Response(cmd: PM5Command.hfIso14443aReader, payload: d)]
        default:
            return [encodePM5Response(cmd: cmd, status: -1)]
        }
    }

    private func simBattery() -> Data {
        var d = Data(count: 19)
        d[0] = 1; d[1] = 1
        d[2] = 99; d[3] = 0
        d[4] = 0x5E; d[5] = 0x10 // 4190 mV
        d[8] = 0xEF; d[9] = 0x01 // 495
        d[10] = 0xF4; d[11] = 0x01 // 500
        d[12] = 0xF4; d[13] = 0x01 // 500
        d[14] = 0x09; d[15] = 0x01 // 26.5 C
        d[17] = 3; d[18] = 94
        return d
    }

    private func appendLE32(_ v: UInt32, to d: inout Data, at offset: Int) {
        d[offset] = UInt8(v & 0xFF)
        d[offset + 1] = UInt8((v >> 8) & 0xFF)
        d[offset + 2] = UInt8((v >> 16) & 0xFF)
        d[offset + 3] = UInt8((v >> 24) & 0xFF)
    }
}

private final class SimulatedPM5Transport: FlipperTransport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let cont: AsyncStream<Data>.Continuation
    private let state: SimPM5State

    init(state: SimPM5State) {
        self.state = state
        var c: AsyncStream<Data>.Continuation!
        incoming = AsyncStream { c = $0 }
        cont = c
    }

    func send(_ data: Data) async throws {
        guard data.count >= 10, data.prefix(4) == Data("PM3a".utf8) else {
            throw PM5Error.unexpectedResponse
        }
        let b = data.startIndex
        let len = Int((UInt16(data[b + 4]) | (UInt16(data[b + 5]) << 8)) & 0x7FFF)
        let cmd = UInt16(data[b + 6]) | (UInt16(data[b + 7]) << 8)
        let payload = data.subdata(in: (b + 8) ..< (b + 8 + len))
        for reply in state.handle(cmd: cmd, payload: payload) {
            for index in reply.indices {
                cont.yield(Data([reply[index]]))
            }
        }
    }

    func close() async {
        cont.finish()
    }
}

final class PM5Tests: XCTestCase {
    func testCRC14443AAndCommandEncodingMatchPM5WireFormat() throws {
        let headerAndPayload = hexData("504d33610480090148454c4f")
        let crc = pm5CRC14443A(headerAndPayload)
        XCTAssertEqual(crc, 0x639D)

        let withCRC = try encodePM5NGCommand(cmd: PM5Command.ping, payload: Data("HELO".utf8), useCRC: true)
        XCTAssertEqual(withCRC, hexData("504d33610480090148454c4f639d"))

        let withoutCRC = try encodePM5NGCommand(cmd: PM5Command.ping, payload: Data("HELO".utf8), useCRC: false)
        XCTAssertEqual(withoutCRC, hexData("504d33610480090148454c4f6133"))
    }

    func testDecoderResynchronizesAcrossJunkBadCRCAndOneByteChunks() throws {
        var decoder = PM5Decoder()
        let frame1 = encodePM5Response(cmd: PM5Command.ping, payload: Data("HELO".utf8), useCRC: true)
        let frame2 = encodePM5Response(cmd: PM5Command.ping, payload: Data("B3".utf8), useCRC: false)

        var stream = Data([0x00, 0xFF, 0x13, 0x37])
        stream.append(Data("PM3b".utf8))
        stream.append(Data([0xFF, 0xFF, 0x00, 0x00, 0x09, 0x01])) // false magic with oversized len
        stream.append(Data("PM3b".utf8))
        stream.append(Data([0x01, 0x80, 0x00, 0x00, 0x09, 0x01, 0xAA, 0x00, 0x00])) // bad CRC
        stream.append(frame1)
        stream.append(frame2)

        var decoded: [PM5Response] = []
        for byte in stream {
            decoded.append(contentsOf: try decoder.push(Data([byte])))
        }
        XCTAssertEqual(decoder.buffered, 0)
        XCTAssertEqual(decoded, [
            PM5Response(cmd: PM5Command.ping, ng: true, status: 0, reason: 0, data: Data("HELO".utf8)),
            PM5Response(cmd: PM5Command.ping, ng: true, status: 0, reason: 0, data: Data("B3".utf8)),
        ])
    }

    func testDecoderRejectsBufferOverflow() throws {
        var decoder = PM5Decoder()
        let oversized = Data(repeating: 0xAA, count: PM5FrameConstants.maxBufferBytes + 1)
        XCTAssertThrowsError(try decoder.push(oversized)) { err in
            XCTAssertEqual(err as? PM5Error, .frameTooLarge(PM5FrameConstants.maxBufferBytes))
        }
        XCTAssertEqual(decoder.buffered, 0)
    }

    func testClientSimulatedSessionAndFlipperNFCExport() async throws {
        let state = SimPM5State()
        let client = PM5Client(transport: SimulatedPM5Transport(state: state), defaultTimeout: .seconds(2), useCRC: true)
        await client.start()

        let echoed = try await client.ping(Data("HELO".utf8))
        XCTAssertEqual(echoed, Data("HELO".utf8))

        let info = try await client.info()
        XCTAssertTrue(info.capabilities.isPm5)
        XCTAssertTrue(info.capabilities.compiledWithBwm)
        XCTAssertTrue(info.capabilities.compiledWithCep)
        XCTAssertEqual(info.version.bootrom, "v4.21611")
        XCTAssertEqual(info.version.fpgaUsercode, "0x0000FF8F")
        XCTAssertEqual(info.battery?.socPct, 99)
        XCTAssertEqual(info.battery?.voltageMv, 4190)
        XCTAssertEqual(info.cep?.fwVersion, "V5")
        XCTAssertEqual(info.ble?.address, "F0:16:1D:E8:D1:16")
        XCTAssertEqual(info.wifi?.stateName, "off")

        let autooff = try await client.autooffStatus()
        XCTAssertTrue(autooff.enabled)
        XCTAssertEqual(autooff.idleSeconds, 300)
        let powersave = try await client.powersaveStatus()
        XCTAssertTrue(powersave)

        let tune = try await client.tune()
        XCTAssertTrue(tune.lfOk)
        XCTAssertTrue(tune.hfOk)
        XCTAssertEqual(tune.sweep.count, 256)

        let card = try await client.hf14aRead()
        XCTAssertEqual(card?.uidHex, "04 11 22 33 44 55 66")
        XCTAssertEqual(card?.atqaHex, "00 44")
        XCTAssertEqual(card?.sakHex, "08")
        XCTAssertEqual(card?.atsHex, "75 77")
        let nfc = card?.flipperNFCFile() ?? ""
        XCTAssertTrue(nfc.contains("Version: 4\n"))
        XCTAssertTrue(nfc.contains("ATQA: 00 44\n"))
        XCTAssertTrue(nfc.contains("UID: 04 11 22 33 44 55 66\n"))

        state.cardPresent = false
        let noCard = try await client.hf14aRead()
        XCTAssertNil(noCard)
        await client.stop()
    }

    func testTCPTargetParsingAndLoopbackRoundtrip() async throws {
        let p1 = try PM5TCPTarget.parse("192.168.1.50")
        XCTAssertEqual(p1.host, "192.168.1.50")
        XCTAssertEqual(p1.port, 18888)
        let p2 = try PM5TCPTarget.parse("tcp:10.0.0.5:19999")
        XCTAssertEqual(p2.host, "10.0.0.5")
        XCTAssertEqual(p2.port, 19999)
        let p3 = try PM5TCPTarget.parse("[::1]")
        XCTAssertEqual(p3.host, "::1")
        XCTAssertEqual(p3.port, 18888)

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "pm5.test.listener")
        let state = SimPM5State()

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class Box: @unchecked Sendable { var settled = false }
            let box = Box()
            listener.stateUpdateHandler = { lState in
                guard !box.settled else { return }
                switch lState {
                case .ready:
                    if let assigned = listener.port?.rawValue {
                        box.settled = true
                        continuation.resume(returning: assigned)
                    }
                case .failed(let error):
                    box.settled = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                @Sendable func pump(_ buf: Data) {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { chunk, _, isComplete, error in
                        var acc = Data(buf)
                        if let chunk { acc.append(chunk) }
                        while acc.count >= 10, acc.prefix(4) == Data("PM3a".utf8) {
                            let b = acc.startIndex
                            let len = Int((UInt16(acc[b + 4]) | (UInt16(acc[b + 5]) << 8)) & 0x7FFF)
                            guard acc.count >= 10 + len else { break }
                            let cmd = UInt16(acc[b + 6]) | (UInt16(acc[b + 7]) << 8)
                            let payload = Data(acc[(b + 8) ..< (b + 8 + len)])
                            acc = Data(acc.dropFirst(10 + len))
                            for resp in state.handle(cmd: cmd, payload: payload) {
                                conn.send(content: resp, completion: .contentProcessed { _ in })
                            }
                        }
                        if error == nil && !isComplete {
                            pump(acc)
                        }
                    }
                }
                pump(Data())
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let transport = try await PM5TCPTransport.connect(target: "127.0.0.1:\(port)", timeout: .seconds(4))
        let client = PM5Client(transport: transport, defaultTimeout: .seconds(4), useCRC: true)
        await client.start()
        let ping = try await client.ping(Data("LOOP".utf8))
        XCTAssertEqual(ping, Data("LOOP".utf8))
        let bat = try await client.battery()
        XCTAssertEqual(bat.socPct, 99)
        await client.stop()
    }

#if !FLIPPERHERO_STORE
    func testFlipperBridgeTransportRoundtripAndCleanExit() async throws {
        let state = SimPM5State()
        let mock = MockFlipperBridgeTransport(state: state)
        let flipper = FlipperRPCClient(transport: mock, timeout: .seconds(2))
        await flipper.start()

        let transport = try await PM5FlipperTransport.connect(flipper: flipper, startupTimeout: .seconds(2))
        let client = PM5Client(transport: transport, defaultTimeout: .seconds(2), useCRC: true)
        await client.start()

        let ping = try await client.ping(Data("CEP1".utf8))
        XCTAssertEqual(ping, Data("CEP1".utf8))
        let bat = try await client.battery()
        XCTAssertEqual(bat.socPct, 99)

        await client.stop()
        XCTAssertEqual(mock.recordedExitCount, 1)
        await flipper.stop()
    }
#endif
}

#if !FLIPPERHERO_STORE
private final class MockFlipperBridgeTransport: FlipperTransport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let state: SimPM5State
    private let lock = NSLock()
    private var decoder = FrameDecoder()
    private var exitCount = 0

    init(state: SimPM5State) {
        self.state = state
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        self.continuation = cont
    }

    var recordedExitCount: Int {
        lock.withLock { exitCount }
    }

    private func push(_ message: PB_Main) throws {
        let encoded = try FrameCodec.encode(message)
        continuation.yield(encoded)
    }

    func send(_ data: Data) async throws {
        let messages = try lock.withLock { try decoder.append(data) }
        for message in messages {
            let cmdID = message.commandID
            switch message.content {
            case .appStartRequest(let req):
                XCTAssertEqual(req.name, PM5FlipperTransport.appPath)
                XCTAssertEqual(req.args, "RPC")
                var ack = PB_Main()
                ack.commandID = cmdID
                ack.commandStatus = .ok
                ack.content = .empty(PB_Empty())
                try push(ack)

                var started = PB_Main()
                started.commandID = 0
                started.commandStatus = .ok
                var st = PBApp_AppStateResponse()
                st.state = .appStarted
                started.content = .appStateResponse(st)
                try push(started)

            case .appDataExchangeRequest(let exchange):
                var ack = PB_Main()
                ack.commandID = cmdID
                ack.commandStatus = .ok
                ack.content = .empty(PB_Empty())
                try push(ack)

                let frame = exchange.data
                XCTAssertGreaterThanOrEqual(frame.count, 10)
                XCTAssertEqual(frame.prefix(4), Data("PM3a".utf8))
                let rawLen = UInt16(frame[frame.startIndex + 4]) | (UInt16(frame[frame.startIndex + 5]) << 8)
                let len = Int(rawLen & 0x7FFF)
                let cmd = UInt16(frame[frame.startIndex + 6]) | (UInt16(frame[frame.startIndex + 7]) << 8)
                let payload = Data(frame[(frame.startIndex + 8) ..< (frame.startIndex + 8 + len)])
                for reply in state.handle(cmd: cmd, payload: payload) {
                    var offset = 0
                    while offset < reply.count {
                        let end = min(offset + 5, reply.count)
                        var chunkMsg = PB_Main()
                        chunkMsg.commandID = 0
                        chunkMsg.commandStatus = .ok
                        var ex = PBApp_DataExchangeRequest()
                        ex.data = reply.subdata(in: offset ..< end)
                        chunkMsg.content = .appDataExchangeRequest(ex)
                        try push(chunkMsg)
                        offset = end
                    }
                }

            case .appExitRequest:
                lock.withLock { exitCount += 1 }
                var ack = PB_Main()
                ack.commandID = cmdID
                ack.commandStatus = .ok
                ack.content = .empty(PB_Empty())
                try push(ack)

                var closed = PB_Main()
                closed.commandID = 0
                closed.commandStatus = .ok
                var st = PBApp_AppStateResponse()
                st.state = .appClosed
                closed.content = .appStateResponse(st)
                try push(closed)

            default:
                var ack = PB_Main()
                ack.commandID = cmdID
                ack.commandStatus = .ok
                ack.content = .empty(PB_Empty())
                try push(ack)
            }
        }
    }

    func close() async {
        continuation.finish()
    }
}
#endif
