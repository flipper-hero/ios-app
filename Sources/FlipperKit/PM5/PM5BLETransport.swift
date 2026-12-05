#if canImport(CoreBluetooth)
import Foundation
import CoreBluetooth

public struct DiscoveredPM5: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var rssi: Int

    public init(id: UUID, name: String, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}

public enum PM5UUID {
    public static let service = CBUUID(string: "AE86")
    public static let dataChar = CBUUID(string: "AE88")
}

/// CoreBluetooth central manager wrapper for Proxmark 5 BWM peripherals (`0xAE86` / `0xAE88`).
public final class PM5BLE: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    public let devices: AsyncStream<[DiscoveredPM5]>
    public let status: AsyncStream<BLEStatus>

    private let devicesContinuation: AsyncStream<[DiscoveredPM5]>.Continuation
    private let statusContinuation: AsyncStream<BLEStatus>.Continuation
    private let queue = DispatchQueue(label: "pm5.ble.central")
    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var found: [UUID: DiscoveredPM5] = [:]
    private var wantsScan = false
    private var current: PM5BLETransport?
    private var connectContinuation: CheckedContinuation<PM5BLETransport, Error>?
    private var connectID: UUID?

    public override init() {
        var d: AsyncStream<[DiscoveredPM5]>.Continuation!
        var s: AsyncStream<BLEStatus>.Continuation!
        devices = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { d = $0 }
        status = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { s = $0 }
        devicesContinuation = d
        statusContinuation = s
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    public func startScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.peripherals.removeAll()
            self.found.removeAll()
            self.devicesContinuation.yield([])
            self.wantsScan = true
            self.beginScanIfPossible()
        }
    }

    public func stopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsScan = false
            self.central.stopScan()
        }
    }

    public func connect(to id: UUID, timeout: Duration = .seconds(30)) async throws -> PM5BLETransport {
        final class ConnectState: @unchecked Sendable {
            var workItem: DispatchWorkItem?
            var cancelled = false
        }
        let state = ConnectState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PM5BLETransport, Error>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !state.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard self.central.state == .poweredOn else {
                        continuation.resume(throwing: BLEError.bluetoothUnavailable(Self.map(self.central.state)))
                        return
                    }
                    if self.peripherals[id] == nil,
                       let known = self.central.retrievePeripherals(withIdentifiers: [id]).first {
                        self.peripherals[id] = known
                    }
                    guard let peripheral = self.peripherals[id] else {
                        continuation.resume(throwing: PM5Error.notConnected)
                        return
                    }
                    guard self.connectContinuation == nil else {
                        continuation.resume(throwing: BLEError.busy)
                        return
                    }
                    self.central.stopScan()
                    let transport = PM5BLETransport(peripheral: peripheral, central: self.central, queue: self.queue)
                    transport.onReady = { [weak self] result in
                        state.workItem?.cancel()
                        state.workItem = nil
                        self?.finishConnect(id: id, result)
                    }
                    self.current = transport
                    self.connectContinuation = continuation
                    self.connectID = id
                    self.central.connect(peripheral)

                    let nanoseconds = max(1, Int64(timeout.components.seconds) * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000)
                    let timeoutItem = DispatchWorkItem { [weak self] in
                        guard let self, self.connectID == id, self.connectContinuation != nil else { return }
                        self.central.cancelPeripheralConnection(peripheral)
                        self.finishConnect(id: id, .failure(PM5Error.timeout))
                    }
                    state.workItem = timeoutItem
                    self.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: nanoseconds)), execute: timeoutItem)
                }
            }
        } onCancel: {
            queue.async { [weak self] in
                state.cancelled = true
                state.workItem?.cancel()
                state.workItem = nil
                guard let self, self.connectID == id, self.connectContinuation != nil else { return }
                if let peripheral = self.peripherals[id] {
                    self.central.cancelPeripheralConnection(peripheral)
                }
                self.finishConnect(id: id, .failure(CancellationError()))
            }
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            self?.current?.shutdown(error: nil)
            self?.current = nil
        }
    }

    private func finishConnect(id: UUID, _ result: Result<PM5BLETransport, Error>) {
        guard connectID == id, let continuation = connectContinuation else { return }
        connectContinuation = nil
        connectID = nil
        if case .failure = result { current?.shutdown(error: nil) }
        continuation.resume(with: result)
    }

    private func beginScanIfPossible() {
        guard wantsScan, central.state == .poweredOn else { return }
        for peripheral in central.retrieveConnectedPeripherals(withServices: [PM5UUID.service]) {
            peripherals[peripheral.identifier] = peripheral
            found[peripheral.identifier] = DiscoveredPM5(
                id: peripheral.identifier,
                name: peripheral.name ?? "Proxmark5",
                rssi: 0
            )
        }
        if !found.isEmpty {
            devicesContinuation.yield(found.values.sorted { $0.rssi > $1.rssi })
        }
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    private static func map(_ state: CBManagerState) -> BLEStatus {
        switch state {
        case .poweredOn: .ready
        case .poweredOff: .poweredOff
        case .unauthorized: .unauthorized
        case .unsupported: .unsupported
        default: .unknown
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        statusContinuation.yield(Self.map(central.state))
        beginScanIfPossible()
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? localName ?? ""
        let isPM5 = services.contains(PM5UUID.service) || name.localizedCaseInsensitiveContains("proxmark")
        guard isPM5 else { return }
        peripherals[peripheral.identifier] = peripheral
        found[peripheral.identifier] = DiscoveredPM5(
            id: peripheral.identifier,
            name: name.isEmpty ? "Proxmark5" : name,
            rssi: RSSI.intValue
        )
        devicesContinuation.yield(found.values.sorted { $0.rssi > $1.rssi })
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == connectID else { return }
        current?.begin()
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == connectID else { return }
        finishConnect(id: peripheral.identifier, .failure(PM5Error.transport(error?.localizedDescription ?? "connect failed")))
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if connectID == peripheral.identifier {
            finishConnect(id: peripheral.identifier, .failure(PM5Error.transport(error?.localizedDescription ?? "disconnected")))
        }
        if current?.matches(peripheral) == true {
            current?.shutdown(error: error)
            current = nil
        }
    }
}

/// GATT transport over PM5 BWM BLE service `0xAE86` and combined RX/TX characteristic `0xAE88`.
public final class PM5BLETransport: NSObject, FlipperTransport, CBPeripheralDelegate, @unchecked Sendable {
    public let incoming: AsyncStream<Data>
    var onReady: ((Result<PM5BLETransport, Error>) -> Void)?

    private let incomingContinuation: AsyncStream<Data>.Continuation
    private let peripheral: CBPeripheral
    private let central: CBCentralManager
    private let queue: DispatchQueue

    private var dataChar: CBCharacteristic?
    private var writeType: CBCharacteristicWriteType = .withResponse
    private var isReady = false
    private var isClosed = false
    private var isSending = false
    private var sendWaiters: [CheckedContinuation<Void, Error>] = []
    private var writeContinuation: CheckedContinuation<Void, Error>?

    init(peripheral: CBPeripheral, central: CBCentralManager, queue: DispatchQueue) {
        var cont: AsyncStream<Data>.Continuation!
        incoming = AsyncStream { cont = $0 }
        incomingContinuation = cont
        self.peripheral = peripheral
        self.central = central
        self.queue = queue
        super.init()
        peripheral.delegate = self
    }

    func matches(_ other: CBPeripheral) -> Bool {
        peripheral.identifier == other.identifier
    }

    func begin() {
        peripheral.discoverServices([PM5UUID.service])
    }

    func shutdown(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        let failure: Error = error.map { PM5Error.transport($0.localizedDescription) } ?? PM5Error.notConnected
        if !isReady { onReady?(.failure(failure)) }
        for waiter in sendWaiters { waiter.resume(throwing: failure) }
        sendWaiters.removeAll()
        isSending = false
        writeContinuation?.resume(throwing: failure)
        writeContinuation = nil
        incomingContinuation.finish()
        central.cancelPeripheralConnection(peripheral)
    }

    public func close() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                self.shutdown(error: nil)
                done.resume()
            }
        }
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

    private func currentWriteParams() async throws -> (limit: Int, type: CBCharacteristicWriteType) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(limit: Int, type: CBCharacteristicWriteType), Error>) in
            queue.async {
                guard !self.isClosed else {
                    continuation.resume(throwing: PM5Error.notConnected)
                    return
                }
                let raw = self.peripheral.maximumWriteValueLength(for: self.writeType)
                let limit = min(max(raw, 20), 240)
                continuation.resume(returning: (limit, self.writeType))
            }
        }
    }

    public func send(_ data: Data) async throws {
        try await acquireSend()
        defer { releaseSend() }
        let (limit, chosenType) = try await currentWriteParams()
        var offset = 0
        while offset < data.count {
            let end = min(offset + limit, data.count)
            let chunk = data.subdata(in: offset ..< end)
            try await writeChunk(chunk, type: chosenType)
            offset = end
            if chosenType == .withoutResponse && data.count > limit && offset < data.count {
                try await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    private func writeChunk(_ chunk: Data, type: CBCharacteristicWriteType) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed, self.writeContinuation == nil, let char = self.dataChar else {
                    continuation.resume(throwing: PM5Error.notConnected)
                    return
                }
                if type == .withoutResponse {
                    self.peripheral.writeValue(chunk, for: char, type: .withoutResponse)
                    continuation.resume()
                } else {
                    self.writeContinuation = continuation
                    self.peripheral.writeValue(chunk, for: char, type: .withResponse)
                }
            }
        }
    }

    // MARK: CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { return failSetup(error) }
        guard let service = peripheral.services?.first(where: { $0.uuid == PM5UUID.service }) else {
            return failSetup(PM5Error.transport("PM5 BWM GATT service 0xAE86 missing"))
        }
        peripheral.discoverCharacteristics([PM5UUID.dataChar], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error { return failSetup(error) }
        guard let char = service.characteristics?.first(where: { $0.uuid == PM5UUID.dataChar }) else {
            return failSetup(PM5Error.transport("PM5 BWM characteristic 0xAE88 missing"))
        }
        dataChar = char
        writeType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.setNotifyValue(true, for: char)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { return failSetup(error) }
        if characteristic.uuid == PM5UUID.dataChar, characteristic.isNotifying, !isReady, !isClosed {
            isReady = true
            onReady?(.success(self))
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            if isReady { shutdown(error: error) } else { failSetup(error) }
            return
        }
        guard characteristic.uuid == PM5UUID.dataChar, let value = characteristic.value, !value.isEmpty else { return }
        incomingContinuation.yield(value)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == PM5UUID.dataChar else { return }
        let cont = writeContinuation
        writeContinuation = nil
        if let error {
            cont?.resume(throwing: PM5Error.transport(error.localizedDescription))
        } else {
            cont?.resume()
        }
    }

    private func failSetup(_ error: Error) {
        let mapped = (error as? PM5Error) ?? PM5Error.transport(error.localizedDescription)
        if !isReady { onReady?(.failure(mapped)) }
        shutdown(error: nil)
    }
}
#endif
