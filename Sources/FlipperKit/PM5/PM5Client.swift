import Foundation

/// Async Proxmark 5 NG client layered over `FlipperTransport`.
public actor PM5Client {
    public nonisolated let closed: AsyncStream<Void>
    private let closedContinuation: AsyncStream<Void>.Continuation

    private let transport: FlipperTransport
    private let defaultTimeout: Duration
    private let useCRC: Bool

    private var readerTask: Task<Void, Never>?
    private var decoder = PM5Decoder()
    private var isClosed = false
    private var inFlight = false
    private var callWaiters: [CheckedContinuation<Void, Error>] = []

    private struct PendingExchange {
        let id: UUID
        let expectedCmd: UInt16
        var debugLines: [String]
        let continuation: CheckedContinuation<(PM5Response, [String]), Error>
    }

    private var pending: PendingExchange?

    public init(transport: FlipperTransport, defaultTimeout: Duration = .seconds(10), useCRC: Bool = true) {
        var cont: AsyncStream<Void>.Continuation!
        closed = AsyncStream { cont = $0 }
        closedContinuation = cont
        self.transport = transport
        self.defaultTimeout = defaultTimeout
        self.useCRC = useCRC
    }

    public func start() {
        guard readerTask == nil, !isClosed else { return }
        readerTask = Task { [weak self] in
            await self?.runReader()
        }
    }

    public func stop() async {
        readerTask?.cancel()
        readerTask = nil
        handleDisconnect()
        await transport.close()
    }

    private func runReader() async {
        do {
            for await chunk in transport.incoming {
                if Task.isCancelled { break }
                let frames = try decoder.push(chunk)
                for frame in frames {
                    dispatch(frame)
                }
            }
        } catch {
            // Link closed or corrupt stream past buffer cap.
        }
        handleDisconnect()
    }

    private func handleDisconnect() {
        guard !isClosed else { return }
        isClosed = true
        if let active = pending {
            pending = nil
            active.continuation.resume(throwing: PM5Error.notConnected)
        }
        let waiters = callWaiters
        callWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: PM5Error.notConnected)
        }
        closedContinuation.yield(())
        closedContinuation.finish()
    }

    private func dispatch(_ frame: PM5Response) {
        guard var current = pending else { return }
        if frame.cmd == PM5Command.debugPrintString {
            let text = frame.data.count >= 2
                ? String(decoding: frame.data.dropFirst(2), as: UTF8.self)
                : ""
            current.debugLines.append(PM5Text.stripANSI(text))
            pending = current
            return
        }
        if frame.cmd == current.expectedCmd {
            pending = nil
            current.continuation.resume(returning: (frame, current.debugLines))
        }
    }

    private func acquireCallLock() async throws {
        if isClosed { throw PM5Error.notConnected }
        if !inFlight {
            inFlight = true
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if isClosed {
                continuation.resume(throwing: PM5Error.notConnected)
            } else {
                callWaiters.append(continuation)
            }
        }
    }

    private func releaseCallLock() {
        if !isClosed, !callWaiters.isEmpty {
            callWaiters.removeFirst().resume()
        } else {
            inFlight = false
        }
    }

    private func failPending(id: UUID, error: Error) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        current.continuation.resume(throwing: error)
    }

    public func exchange(
        cmd: UInt16,
        payload: Data = Data(),
        timeout: Duration? = nil
    ) async throws -> (PM5Response, [String]) {
        start()
        try await acquireCallLock()
        defer { releaseCallLock() }
        guard !isClosed else { throw PM5Error.notConnected }

        let encoded = try encodePM5NGCommand(cmd: cmd, payload: payload, useCRC: useCRC)
        let callID = UUID()
        let effectiveTimeout = timeout ?? defaultTimeout

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: effectiveTimeout)
                await self?.failPending(id: callID, error: PM5Error.timeout)
            } catch {
                // Cancelled when response completes or caller cancels.
            }
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(PM5Response, [String]), Error>) in
                if isClosed {
                    continuation.resume(throwing: PM5Error.notConnected)
                    return
                }
                pending = PendingExchange(id: callID, expectedCmd: cmd, debugLines: [], continuation: continuation)
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.transport.send(encoded)
                    } catch {
                        await self.failPending(id: callID, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: callID, error: CancellationError())
            }
        }
    }

    private func callChecked(
        cmd: UInt16,
        payload: Data = Data(),
        timeout: Duration? = nil
    ) async throws -> PM5Response {
        let (resp, _) = try await exchange(cmd: cmd, payload: payload, timeout: timeout)
        guard resp.status == PM5Command.pm3Success else {
            throw PM5Error.commandFailed(cmd, resp.status)
        }
        return resp
    }

    public func ping(_ token: Data) async throws -> Data {
        try await callChecked(cmd: PM5Command.ping, payload: token).data
    }

    public func version() async throws -> PM5Version {
        let resp = try await callChecked(cmd: PM5Command.version)
        return try PM5Version.parse(resp.data)
    }

    public func capabilities() async throws -> PM5Capabilities {
        let resp = try await callChecked(cmd: PM5Command.capabilities)
        return try PM5Capabilities.parse(resp.data)
    }

    public func battery() async throws -> PM5Battery {
        let resp = try await callChecked(cmd: PM5Command.bwmGetBattery)
        return try PM5Battery.parse(resp.data)
    }

    public func cepStatus() async throws -> PM5CepStatus {
        let resp = try await callChecked(cmd: PM5Command.cepStatus)
        return try PM5CepStatus.parse(resp.data)
    }

    public func bleStatus() async throws -> PM5BleStatus {
        let resp = try await callChecked(cmd: PM5Command.bwmBle, payload: Data([PM5Command.bwmBleActionStatus]))
        return try PM5BleStatus.parse(resp.data)
    }

    public func bleGetName() async throws -> String {
        let resp = try await callChecked(cmd: PM5Command.bwmBleName, payload: Data([PM5Command.bwmBleNameActionGet]))
        let end = resp.data.firstIndex(of: 0) ?? resp.data.endIndex
        return String(decoding: resp.data[resp.data.startIndex ..< end], as: UTF8.self)
    }

    public func bleSetName(_ name: String) async throws {
        let utf8 = Data(name.utf8)
        guard !utf8.isEmpty, utf8.count <= PM5Command.bwmBleNameMaxLen else {
            throw PM5Error.invalidArgument("BLE name must be 1...\(PM5Command.bwmBleNameMaxLen) bytes")
        }
        var payload = Data([PM5Command.bwmBleNameActionSet])
        payload.append(utf8)
        _ = try await callChecked(cmd: PM5Command.bwmBleName, payload: payload)
    }

    public func wifiStatus() async throws -> PM5WifiStatus {
        let resp = try await callChecked(cmd: PM5Command.bwmWifi, payload: Data([PM5Command.bwmWifiActionStatus]))
        return try PM5WifiStatus.parseStatus(resp.data)
    }

    public func wifiStart(
        ssid: String,
        password: String,
        hostname: String = "Proxmark5",
        port: UInt16 = 18888
    ) async throws -> PM5WifiStatus {
        guard !ssid.isEmpty else {
            throw PM5Error.invalidArgument("Wi-Fi SSID cannot be empty")
        }
        var payload = Data([PM5Command.bwmWifiActionStart])
        appendUInt16LE(port, to: &payload)
        payload.append(Data(ssid.utf8))
        payload.append(0)
        payload.append(Data(password.utf8))
        payload.append(0)
        payload.append(Data(hostname.utf8))
        payload.append(0)

        let resp = try await callChecked(cmd: PM5Command.bwmWifi, payload: payload, timeout: .seconds(30))
        guard resp.data.count >= 4 else { throw PM5Error.unexpectedResponse }
        let b = resp.data.startIndex
        let ip = "\(resp.data[b]).\(resp.data[b + 1]).\(resp.data[b + 2]).\(resp.data[b + 3])"
        return PM5WifiStatus(
            connected: ip != "0.0.0.0",
            state: 2,
            stateName: "connected",
            ip: ip == "0.0.0.0" ? nil : ip
        )
    }

    public func wifiStop() async throws {
        _ = try await callChecked(cmd: PM5Command.bwmWifi, payload: Data([PM5Command.bwmWifiActionStop]), timeout: .seconds(20))
    }

    public func autooffStatus() async throws -> PM5AutoOffStatus {
        let resp = try await callChecked(cmd: PM5Command.bwmAutoOff, payload: Data([PM5Command.bwmAutoOffActionGet]))
        return try PM5AutoOffStatus.parse(resp.data)
    }

    public func autooffSet(enabled: Bool?, idleSeconds: UInt32?, unplug: Bool?) async throws -> PM5AutoOffStatus {
        var payload = Data([
            PM5Command.bwmAutoOffActionSet,
            enabled.map { $0 ? 1 : 0 } ?? PM5Command.bwmAutoOffKeepU8,
        ])
        appendUInt32LE(idleSeconds ?? PM5Command.bwmAutoOffKeepU32, to: &payload)
        if let unplug {
            payload.append(unplug ? 1 : 0)
        }
        let resp = try await callChecked(cmd: PM5Command.bwmAutoOff, payload: payload)
        return try PM5AutoOffStatus.parse(resp.data)
    }

    public func powersaveStatus() async throws -> Bool {
        let resp = try await callChecked(cmd: PM5Command.bwmPowersave, payload: Data([PM5Command.bwmPowersaveActionGet]))
        return (resp.data.first ?? 0) != 0
    }

    public func powersaveSet(_ enabled: Bool) async throws -> Bool {
        let resp = try await callChecked(
            cmd: PM5Command.bwmPowersave,
            payload: Data([PM5Command.bwmPowersaveActionSet, enabled ? 1 : 0])
        )
        return (resp.data.first ?? 0) != 0
    }

    public func rgbSet(r: UInt8, g: UInt8, b: UInt8) async throws {
        _ = try await callChecked(cmd: PM5Command.rgbSet, payload: Data([r, g, b]))
    }

    public func rtttl(_ tune: String) async throws {
        let utf8 = Data(tune.utf8)
        guard !utf8.isEmpty, utf8.count <= 2047 else {
            throw PM5Error.invalidArgument("RTTTL tune must be 1...2047 bytes")
        }
        var payload = utf8
        payload.append(0)
        _ = try await callChecked(cmd: PM5Command.rtttl, payload: payload, timeout: .seconds(20))
    }

    public func tune() async throws -> PM5AntennaTuning {
        let resp = try await callChecked(cmd: PM5Command.measureAntennaTuning, timeout: .seconds(25))
        return try PM5AntennaTuning.parse(resp.data)
    }

    public func hf14aRead() async throws -> PM5Iso14aCard? {
        var payload = Data(capacity: 16)
        appendUInt32LE(PM5Command.iso14aConnect | PM5Command.iso14aCleartrace, to: &payload)
        appendUInt32LE(0, to: &payload)
        appendUInt32LE(0, to: &payload)
        appendUInt16LE(0, to: &payload)
        appendUInt16LE(0, to: &payload)
        let resp = try await callChecked(cmd: PM5Command.hfIso14443aReader, payload: payload)
        return try PM5Iso14aCard.parseReaderReply(resp.data)
    }

    public func info() async throws -> PM5Info {
        let ver = try await version()
        let caps = try await capabilities()
        let bat = caps.compiledWithBwm ? (try? await battery()) : nil
        let cep = caps.compiledWithCep ? (try? await cepStatus()) : nil
        let ble = caps.compiledWithBwm ? (try? await bleStatus()) : nil
        let wifi = caps.compiledWithBwm ? (try? await wifiStatus()) : nil
        return PM5Info(version: ver, capabilities: caps, battery: bat, cep: cep, ble: ble, wifi: wifi)
    }

    /// Runs a high-level agent or UI operation and returns structured human-readable output.
    public func run(_ operation: PM5Operation) async throws -> String {
        switch operation {
        case .info:
            let s = try await info()
            var lines = [s.version.armText]
            lines.append("capabilities: pm5=\(s.capabilities.isPm5) bwm=\(s.capabilities.compiledWithBwm) cep=\(s.capabilities.compiledWithCep) bigbuf=\(s.capabilities.bigbufSize) max_cmd=\(s.capabilities.maxCmdDataSize)")
            if let bat = s.battery {
                lines.append("battery: \(bat.socPct)% (\(bat.voltageMv) mV, \(bat.currentMa) mA, \(bat.chargeStatus), \(bat.remainingMah)/\(bat.fullChargeMah) mAh, health \(bat.healthPct)%, \(String(format: "%.1f", bat.tempC)) C)")
            }
            if let cep = s.cep {
                lines.append("cep: active=\(cep.cepActive) fw=\(cep.fwVersion)")
            }
            if let ble = s.ble {
                lines.append("ble: \(ble.state) (name=\(ble.name), addr=\(ble.address ?? "?"), pairing=\(ble.bonding.map { $0 ? "on" : "off" } ?? "?"))")
            }
            if let wifi = s.wifi {
                lines.append("wifi: \(wifi.stateName) (\(wifi.ip ?? "no ip"))")
            }
            return lines.joined(separator: "\n")

        case .battery:
            let bat = try await battery()
            return "battery: \(bat.socPct)% (\(bat.voltageMv) mV, \(bat.currentMa) mA, \(bat.chargeStatus), \(bat.remainingMah)/\(bat.fullChargeMah) mAh, health \(bat.healthPct)%, \(String(format: "%.1f", bat.tempC)) C)"

        case .bleStatus:
            let ble = try await bleStatus()
            return "BLE: \(ble.state) (name=\(ble.name), addr=\(ble.address ?? "?"), pairing=\(ble.bonding.map { $0 ? "on" : "off" } ?? "?"), bonded=\(ble.bondedCount.map(String.init) ?? "?"))"

        case .wifiStatus:
            let wifi = try await wifiStatus()
            return "WiFi: \(wifi.stateName) (\(wifi.ip ?? "no ip"))"

        case .autooffStatus:
            let a = try await autooffStatus()
            return "autooff: enabled=\(a.enabled), idle=\(a.idleSeconds)s, unplug=\(a.unplugEnabled), usb=\(a.usb)"

        case .powersaveStatus:
            let ps = try await powersaveStatus()
            return "BWM powersave: \(ps ? "on" : "off")"

        case .tune:
            let t = try await tune()
            return """
            LF 125 kHz: \(String(format: "%.2f", Float(t.lf125Mv) / 1000.0)) V
            LF 134 kHz: \(String(format: "%.2f", Float(t.lf134Mv) / 1000.0)) V
            LF peak: \(String(format: "%.2f", Float(t.peakMv) / 1000.0)) V @ \(String(format: "%.2f", t.peakKhz)) kHz (\(t.lfOk ? "ok" : "low"))
            HF 13.56 MHz: \(String(format: "%.2f", Float(t.hfMv) / 1000.0)) V (\(t.hfOk ? "ok" : "low"))
            """

        case .hf14aRead:
            guard let card = try await hf14aRead() else {
                return "No ISO 14443-A tag found in the HF field."
            }
            var lines = [
                "UID: \(card.uidHex)",
                "ATQA: \(card.atqaHex)",
                "SAK: \(card.sakHex)",
            ]
            if let ats = card.atsHex { lines.append("ATS: \(ats)") }
            lines.append("flipper_nfc:\n\(card.flipperNFCFile())")
            return lines.joined(separator: "\n")

        case .alert:
            try await rgbSet(r: 255, g: 110, b: 0)
            do {
                try await rtttl("fh:d=8,o=6,b=200:c,e,g")
            } catch {
                try? await rgbSet(r: 0, g: 0, b: 0)
                throw error
            }
            try await rgbSet(r: 0, g: 0, b: 0)
            return "Flashed PM5 RGB LED and played chime."

        case .rgb(let r, let g, let b):
            try await rgbSet(r: r, g: g, b: b)
            return "PM5 RGB LED set to (\(r), \(g), \(b))."

        case .bleSetName(let name):
            try await bleSetName(name)
            return "PM5 BLE name set to '\(name)' (BWM rebooted)."

        case .wifiStart(let ssid, let password, let hostname, let port):
            let s = try await wifiStart(ssid: ssid, password: password, hostname: hostname, port: port)
            return "PM5 Wi-Fi connected: ip=\(s.ip ?? "unknown") port=\(port) hostname=\(hostname)"

        case .wifiStop:
            try await wifiStop()
            return "PM5 Wi-Fi stopped (BLE only)."

        case .autooffSet(let enabled, let idleSeconds, let unplug):
            let a = try await autooffSet(enabled: enabled, idleSeconds: idleSeconds, unplug: unplug)
            return "autooff updated: enabled=\(a.enabled), idle=\(a.idleSeconds)s, unplug=\(a.unplugEnabled)"

        case .powersaveSet(let enabled):
            let ps = try await powersaveSet(enabled)
            return "BWM powersave set to: \(ps ? "on" : "off")"
        }
    }
}
