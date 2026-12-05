import Foundation

public enum PM5Error: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    case notConnected
    case timeout
    case frameTooLarge(Int)
    case unexpectedResponse
    case invalidArgument(String)
    case commandFailed(UInt16, Int8)
    case transport(String)

    public var description: String {
        switch self {
        case .notConnected: "Proxmark 5 is not connected"
        case .timeout: "Proxmark 5 did not answer in time"
        case .frameTooLarge(let size): "Proxmark 5 frame too large (\(size) bytes)"
        case .unexpectedResponse: "Proxmark 5 returned an unexpected response"
        case .invalidArgument(let reason): "Invalid Proxmark 5 argument: \(reason)"
        case .commandFailed(let cmd, let status):
            "Proxmark 5 command 0x\(String(cmd, radix: 16, uppercase: true)) failed with status \(status)"
        case .transport(let reason): "Proxmark 5 transport error: \(reason)"
        }
    }

    public var errorDescription: String? { description }
}

public enum PM5Command {
    public static let debugPrintString: UInt16 = 0x0100
    public static let version: UInt16 = 0x0107
    public static let ping: UInt16 = 0x0109
    public static let capabilities: UInt16 = 0x0112
    public static let rgbSet: UInt16 = 0x0178
    public static let bwmAutoOff: UInt16 = 0x017B
    public static let bwmWifi: UInt16 = 0x017C
    public static let bwmBleName: UInt16 = 0x017F
    public static let bwmPowersave: UInt16 = 0x0181
    public static let bwmBle: UInt16 = 0x0183
    public static let bwmGetBattery: UInt16 = 0x0184
    public static let cepStatus: UInt16 = 0x0185
    public static let rtttl: UInt16 = 0x0186
    public static let hfIso14443aReader: UInt16 = 0x0385
    public static let measureAntennaTuning: UInt16 = 0x0400

    public static let bwmAutoOffActionGet: UInt8 = 0x01
    public static let bwmAutoOffActionSet: UInt8 = 0x02
    public static let bwmAutoOffKeepU8: UInt8 = 0xFF
    public static let bwmAutoOffKeepU32: UInt32 = 0xFFFF_FFFF

    public static let bwmWifiActionStart: UInt8 = 0x00
    public static let bwmWifiActionStop: UInt8 = 0x01
    public static let bwmWifiActionStatus: UInt8 = 0x02
    public static let bwmWifiStateOff: UInt8 = 0xFF

    public static let bwmBleNameActionGet: UInt8 = 0x00
    public static let bwmBleNameActionSet: UInt8 = 0x01
    public static let bwmBleNameMaxLen = 15

    public static let bwmPowersaveActionGet: UInt8 = 0x00
    public static let bwmPowersaveActionSet: UInt8 = 0x01

    public static let bwmBleActionStatus: UInt8 = 0x00
    public static let bwmBleActionEnable: UInt8 = 0x01
    public static let bwmBleActionPairing: UInt8 = 0x02
    public static let bwmBleActionKey: UInt8 = 0x03
    public static let bwmBleActionForget: UInt8 = 0x04

    public static let iso14aConnect: UInt32 = 1 << 0
    public static let iso14aCleartrace: UInt32 = 1 << 17

    public static let pm3Success: Int8 = 0
}

public enum PM5Text {
    public static func stripANSI(_ input: String) -> String {
        var out = String.UnicodeScalarView()
        let scalars = input.unicodeScalars
        out.reserveCapacity(scalars.count)
        var i = scalars.startIndex
        while i < scalars.endIndex {
            let scalar = scalars[i]
            if scalar.value == 0x1B {
                let next = scalars.index(after: i)
                if next < scalars.endIndex, scalars[next].value == 0x5B {
                    var cursor = scalars.index(after: next)
                    while cursor < scalars.endIndex {
                        let code = scalars[cursor].value
                        cursor = scalars.index(after: cursor)
                        if (0x40 ... 0x7E).contains(code) { break }
                    }
                    i = cursor
                    continue
                }
                i = next
                continue
            }
            if scalar.value != 0x0D {
                out.append(scalar)
            }
            i = scalars.index(after: i)
        }
        return String(out)
    }
}

public struct PM5Capabilities: Sendable, Equatable {
    public let version: UInt8
    public let baudrate: UInt32
    public let bigbufSize: UInt32
    public let viaFpc: Bool
    public let viaUsb: Bool
    public let hwAvailableFpgaFlash: Bool
    public let hwAvailableI2cEeprom: Bool
    public let isPm5: Bool
    public let isPm5StdAnt: Bool
    public let maxCmdDataSize: UInt16
    public let emSize: UInt16
    public let emAllocated: Bool
    public let compiledWithBwm: Bool
    public let compiledWithCep: Bool

    public static func parse(_ data: Data) throws -> PM5Capabilities {
        guard data.count >= 13 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        let bits = readUInt32LE(data, at: 9)
        let maxCmd = data.count >= 15 ? readUInt16LE(data, at: 13) : 512
        let emSize = data.count >= 17 ? readUInt16LE(data, at: 15) : 0
        let flags2 = data.count >= 18 ? data[b + 17] : 0
        return PM5Capabilities(
            version: data[b],
            baudrate: readUInt32LE(data, at: 1),
            bigbufSize: readUInt32LE(data, at: 5),
            viaFpc: (bits & (1 << 0)) != 0,
            viaUsb: (bits & (1 << 1)) != 0,
            hwAvailableFpgaFlash: (bits & (1 << 26)) != 0,
            hwAvailableI2cEeprom: (bits & (1 << 27)) != 0,
            isPm5: (bits & (1 << 28)) != 0,
            isPm5StdAnt: (bits & (1 << 29)) != 0,
            maxCmdDataSize: maxCmd,
            emSize: emSize,
            emAllocated: (flags2 & (1 << 0)) != 0,
            compiledWithBwm: (flags2 & (1 << 1)) != 0,
            compiledWithCep: (flags2 & (1 << 2)) != 0
        )
    }
}

public struct PM5Version: Sendable, Equatable {
    public let chipId: UInt32
    public let sectionSize: UInt32
    public let flashSize: UInt32
    public let armText: String
    public let bootrom: String?
    public let os: String?
    public let fpgaUsercode: String?

    public static func parse(_ data: Data) throws -> PM5Version {
        guard data.count >= 12 else { throw PM5Error.unexpectedResponse }
        let chipId = readUInt32LE(data, at: 0)
        let sectionSize = readUInt32LE(data, at: 4)
        let textLen = Int(readUInt32LE(data, at: 8))
        guard data.count >= 12 + textLen else { throw PM5Error.unexpectedResponse }
        let rawText = readCString(data, offset: 12, count: textLen)
        let armText = PM5Text.stripANSI(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        let flashSize = data.count >= 12 + textLen + 4 ? readUInt32LE(data, at: 12 + textLen) : 0

        var bootrom: String?
        var os: String?
        var fpgaUsercode: String?
        for line in armText.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Bootrom....") {
                bootrom = String(trimmed.dropFirst("Bootrom....".count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("OS.........") {
                os = String(trimmed.dropFirst("OS.........".count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Usercode...") {
                fpgaUsercode = String(trimmed.dropFirst("Usercode...".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        return PM5Version(
            chipId: chipId,
            sectionSize: sectionSize,
            flashSize: flashSize,
            armText: armText,
            bootrom: bootrom,
            os: os,
            fpgaUsercode: fpgaUsercode
        )
    }
}

public struct PM5Battery: Sendable, Equatable {
    public let bwmPresent: Bool
    public let gaugeOk: Bool
    public let socPct: UInt16
    public let voltageMv: UInt16
    public let currentMa: Int16
    public let remainingMah: UInt16
    public let fullChargeMah: UInt16
    public let designCapMah: UInt16
    public let tempC: Float
    public let chargerFault: UInt8
    public let chargeStatus: String
    public let healthPct: UInt8

    public static func parse(_ data: Data) throws -> PM5Battery {
        guard data.count >= 19 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        let tempC10 = Int16(bitPattern: readUInt16LE(data, at: 14))
        let statusName: String = switch data[b + 17] {
        case 0: "not_charging"
        case 1: "pre_charge"
        case 2: "charging"
        case 3: "done"
        default: "unknown"
        }
        return PM5Battery(
            bwmPresent: data[b] != 0,
            gaugeOk: data[b + 1] != 0,
            socPct: readUInt16LE(data, at: 2),
            voltageMv: readUInt16LE(data, at: 4),
            currentMa: Int16(bitPattern: readUInt16LE(data, at: 6)),
            remainingMah: readUInt16LE(data, at: 8),
            fullChargeMah: readUInt16LE(data, at: 10),
            designCapMah: readUInt16LE(data, at: 12),
            tempC: Float(tempC10) / 10.0,
            chargerFault: data[b + 16],
            chargeStatus: statusName,
            healthPct: data[b + 18]
        )
    }
}

public struct PM5CepStatus: Sendable, Equatable {
    public let cepActive: Bool
    public let battery: PM5Battery
    public let fwVersion: String

    public static func parse(_ data: Data) throws -> PM5CepStatus {
        guard data.count >= 44 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        return PM5CepStatus(
            cepActive: data[b] != 0,
            battery: try PM5Battery.parse(data.subdata(in: (b + 1) ..< (b + 20))),
            fwVersion: readCString(data, offset: 20, count: 24)
        )
    }
}

public struct PM5BleStatus: Sendable, Equatable {
    public let enabled: Bool?
    public let state: String
    public let bonding: Bool?
    public let passkey: String?
    public let txpAdvDbm: Int8?
    public let txpConnDbm: Int8?
    public let address: String?
    public let name: String
    public let bondedCount: UInt8?

    public static func parse(_ data: Data) throws -> PM5BleStatus {
        guard data.count >= 34 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        let enabled: Bool? = data[b] == 0xFF ? nil : (data[b] != 0)
        let state: String = switch data[b + 1] {
        case 0: "off"
        case 1: "advertising"
        case 2: "connected"
        default: "unknown"
        }
        let bonding: Bool? = data[b + 2] == 0xFF ? nil : (data[b + 2] != 0)
        let passkeySlice = data.subdata(in: (b + 3) ..< (b + 9))
        let passkey = passkeySlice.allSatisfy { (0x30 ... 0x39).contains($0) }
            ? String(decoding: passkeySlice, as: UTF8.self)
            : nil
        let addrSlice = data.subdata(in: (b + 11) ..< (b + 17))
        let address = addrSlice.allSatisfy { $0 == 0xFF }
            ? nil
            : addrSlice.map { String(format: "%02X", $0) }.joined(separator: ":")
        let name = readCString(data, offset: 17, count: 16)
        let bondedCount: UInt8? = data[b + 33] == 0xFF ? nil : data[b + 33]

        return PM5BleStatus(
            enabled: enabled,
            state: state,
            bonding: bonding,
            passkey: passkey,
            txpAdvDbm: espTxPowerDbm(data[b + 9]),
            txpConnDbm: espTxPowerDbm(data[b + 10]),
            address: address,
            name: name,
            bondedCount: bondedCount
        )
    }
}

public struct PM5WifiStatus: Sendable, Equatable {
    public let connected: Bool
    public let state: UInt8
    public let stateName: String
    public let ip: String?

    public static func parseStatus(_ data: Data) throws -> PM5WifiStatus {
        guard data.count >= 5 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        let state = data[b]
        let ipRaw = readUInt32LE(data, at: 1)
        let ip = ipRaw == 0 ? nil : "\(data[b + 1]).\(data[b + 2]).\(data[b + 3]).\(data[b + 4])"
        let stateName: String = switch state {
        case 0: "disconnected"
        case 1: "connecting"
        case 2: "connected"
        case 3: "reconnecting"
        case 4: "stopped"
        case PM5Command.bwmWifiStateOff: "off"
        default: "unknown"
        }
        return PM5WifiStatus(
            connected: state == 2 && ip != nil,
            state: state,
            stateName: stateName,
            ip: ip
        )
    }
}

public struct PM5AutoOffStatus: Sendable, Equatable {
    public let enabled: Bool
    public let idleSeconds: UInt32
    public let idleNowSeconds: UInt32
    public let link: UInt8
    public let bleLive: UInt8
    public let usb: Bool
    public let usbSeen: Bool
    public let persisted: Bool
    public let unplugEnabled: Bool

    public static func parse(_ data: Data) throws -> PM5AutoOffStatus {
        guard data.count >= 15 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        return PM5AutoOffStatus(
            enabled: data[b] != 0,
            idleSeconds: readUInt32LE(data, at: 1),
            idleNowSeconds: readUInt32LE(data, at: 5),
            link: data[b + 9],
            bleLive: data[b + 10],
            usb: data[b + 11] != 0,
            usbSeen: data[b + 12] != 0,
            persisted: data[b + 13] != 0,
            unplugEnabled: data[b + 14] != 0
        )
    }
}

public struct PM5AntennaTuning: Sendable, Equatable {
    public let lf134Mv: UInt32
    public let lf125Mv: UInt32
    public let lfConfiguredMv: UInt32
    public let hfMv: UInt32
    public let peakMv: UInt32
    public let peakDivisor: UInt32
    public let peakKhz: Float
    public let configuredDivisor: Int32
    public let lfOk: Bool
    public let hfOk: Bool
    public let sweep: [UInt8]

    public static func parse(_ data: Data) throws -> PM5AntennaTuning {
        guard data.count >= 284 else { throw PM5Error.unexpectedResponse }
        let lf134 = readUInt32LE(data, at: 0)
        let lf125 = readUInt32LE(data, at: 4)
        let lfConfigured = readUInt32LE(data, at: 8)
        let hf = readUInt32LE(data, at: 12)
        let peakMv = readUInt32LE(data, at: 16)
        let peakDivisor = readUInt32LE(data, at: 20)
        let configuredDivisor = Int32(bitPattern: readUInt32LE(data, at: 24))
        let peakKhz = Float(12_000.0) / (Float(peakDivisor) + 1.0)
        let b = data.startIndex
        let sweep = Array(data[(b + 28) ..< (b + 284)])
        return PM5AntennaTuning(
            lf134Mv: lf134,
            lf125Mv: lf125,
            lfConfiguredMv: lfConfigured,
            hfMv: hf,
            peakMv: peakMv,
            peakDivisor: peakDivisor,
            peakKhz: peakKhz,
            configuredDivisor: configuredDivisor,
            lfOk: lf125 >= 10_000 || peakMv >= 10_000,
            hfOk: hf >= 5_000,
            sweep: sweep
        )
    }
}

public struct PM5Iso14aCard: Sendable, Equatable {
    public let uidBytes: [UInt8]
    public let uidHex: String
    public let atqaWire: [UInt8]
    public let atqaHex: String
    public let sak: UInt8
    public let sakHex: String
    public let atsHex: String?
    public let selectStatus: UInt8

    public static func parseReaderReply(_ data: Data) throws -> PM5Iso14aCard? {
        guard data.count >= 4 else { throw PM5Error.unexpectedResponse }
        let b = data.startIndex
        let selectStatus = data[b + 2]
        if selectStatus == 0 { return nil }
        let cardOffset = b + 4
        guard data.endIndex - cardOffset >= 15 else { throw PM5Error.unexpectedResponse }
        let uidLen = min(Int(data[cardOffset + 10]), 10)
        if uidLen == 0 { return nil }
        let uidBytes = Array(data[cardOffset ..< (cardOffset + uidLen)])
        let atqaWire = [data[cardOffset + 11], data[cardOffset + 12]]
        let atqaMsb = [atqaWire[1], atqaWire[0]]
        let sak = data[cardOffset + 13]
        let availableAts = max(0, (data.endIndex - cardOffset) - 15)
        let atsLen = min(Int(data[cardOffset + 14]), availableAts)
        let atsHex: String? = atsLen > 0
            ? formatHexSpaced(data[(cardOffset + 15) ..< (cardOffset + 15 + atsLen)])
            : nil
        return PM5Iso14aCard(
            uidBytes: uidBytes,
            uidHex: formatHexSpaced(uidBytes),
            atqaWire: atqaWire,
            atqaHex: formatHexSpaced(atqaMsb),
            sak: sak,
            sakHex: String(format: "%02X", sak),
            atsHex: atsHex,
            selectStatus: selectStatus
        )
    }

    /// Formats the read tag as a Flipper Zero `.nfc` v4 ISO14443-3A file.
    public func flipperNFCFile() -> String {
        let atqaMsb = [atqaWire[1], atqaWire[0]]
        return """
        Filetype: Flipper NFC device
        Version: 4
        # Generated from Proxmark 5 ISO14443-A read
        Device type: ISO14443-3A
        UID: \(formatHexSpaced(uidBytes))
        ATQA: \(formatHexSpaced(atqaMsb))
        SAK: \(String(format: "%02X", sak))
        """ + "\n"
    }
}

public struct PM5Info: Sendable, Equatable {
    public let version: PM5Version
    public let capabilities: PM5Capabilities
    public let battery: PM5Battery?
    public let cep: PM5CepStatus?
    public let ble: PM5BleStatus?
    public let wifi: PM5WifiStatus?
}

#if DEBUG
public extension PM5Info {
    static let demoSample = PM5Info(
        version: PM5Version(
            chipId: 0x28900A60,
            sectionSize: 0x40000,
            flashSize: 0x80000,
            armText: "Iceman/master/9c168a8",
            bootrom: "Iceman/master/9c168a8",
            os: "Iceman/master/9c168a8",
            fpgaUsercode: "0000FF8F"
        ),
        capabilities: PM5Capabilities(
            version: 1,
            baudrate: 460800,
            bigbufSize: 40960,
            viaFpc: false,
            viaUsb: false,
            hwAvailableFpgaFlash: true,
            hwAvailableI2cEeprom: true,
            isPm5: true,
            isPm5StdAnt: true,
            maxCmdDataSize: 512,
            emSize: 0,
            emAllocated: false,
            compiledWithBwm: true,
            compiledWithCep: true
        ),
        battery: PM5Battery(
            bwmPresent: true,
            gaugeOk: true,
            socPct: 99,
            voltageMv: 4195,
            currentMa: 0,
            remainingMah: 1188,
            fullChargeMah: 1200,
            designCapMah: 1200,
            tempC: 27.4,
            chargerFault: 0,
            chargeStatus: "done",
            healthPct: 100
        ),
        cep: PM5CepStatus(
            cepActive: true,
            battery: PM5Battery(
                bwmPresent: true,
                gaugeOk: true,
                socPct: 99,
                voltageMv: 4195,
                currentMa: 0,
                remainingMah: 1188,
                fullChargeMah: 1200,
                designCapMah: 1200,
                tempC: 27.4,
                chargerFault: 0,
                chargeStatus: "done",
                healthPct: 100
            ),
            fwVersion: "CEP-1.0"
        ),
        ble: PM5BleStatus(
            enabled: true,
            state: "connected",
            bonding: true,
            passkey: nil,
            txpAdvDbm: 0,
            txpConnDbm: 0,
            address: "F0:16:1D:E8:D1:16",
            name: "Proxmark5",
            bondedCount: 1
        ),
        wifi: PM5WifiStatus(
            connected: true,
            state: 2,
            stateName: "connected",
            ip: "192.168.1.42"
        )
    )
}

public extension PM5AntennaTuning {
    static let demoSample = PM5AntennaTuning(
        lf134Mv: 18420,
        lf125Mv: 22621,
        lfConfiguredMv: 22621,
        hfMv: 40815,
        peakMv: 22621,
        peakDivisor: 95,
        peakKhz: 125.0,
        configuredDivisor: 95,
        lfOk: true,
        hfOk: true,
        sweep: []
    )
}
#endif

public enum PM5Operation: Sendable, Equatable {
    case info
    case battery
    case bleStatus
    case wifiStatus
    case autooffStatus
    case powersaveStatus
    case tune
    case hf14aRead
    case alert
    case rgb(r: UInt8, g: UInt8, b: UInt8)
    case bleSetName(String)
    case wifiStart(ssid: String, password: String, hostname: String, port: UInt16)
    case wifiStop
    case autooffSet(enabled: Bool?, idleSeconds: UInt32?, unplug: Bool?)
    case powersaveSet(Bool)

    public var auditName: String {
        switch self {
        case .info: "info"
        case .battery: "battery"
        case .bleStatus: "ble_status"
        case .wifiStatus: "wifi_status"
        case .autooffStatus: "autooff_status"
        case .powersaveStatus: "powersave_status"
        case .tune: "tune"
        case .hf14aRead: "hf14a_read"
        case .alert: "alert"
        case .rgb(let r, let g, let b): "rgb \(r),\(g),\(b)"
        case .bleSetName(let name): "ble_set_name \(name)"
        case .wifiStart(let ssid, _, _, let port): "wifi_start \(ssid) port \(port)"
        case .wifiStop: "wifi_stop"
        case .autooffSet: "autooff_set"
        case .powersaveSet(let enabled): "powersave_set \(enabled ? "on" : "off")"
        }
    }
}

private func espTxPowerDbm(_ level: UInt8) -> Int8? {
    if level <= 14 {
        return -24 + Int8(level) * 3
    } else if level == 15 {
        return 20
    }
    return nil
}

private func formatHexSpaced<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

private func readCString(_ data: Data, offset: Int, count: Int) -> String {
    let start = data.startIndex + offset
    let end = min(data.endIndex, start + count)
    guard start < end else { return "" }
    let slice = data[start ..< end]
    let terminator = slice.firstIndex(of: 0) ?? end
    return String(decoding: slice[start ..< terminator], as: UTF8.self)
}

@inline(__always)
private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
    let b = data.startIndex + offset
    return UInt16(data[b]) | (UInt16(data[b + 1]) << 8)
}

@inline(__always)
private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
    let b = data.startIndex + offset
    return UInt32(data[b])
        | (UInt32(data[b + 1]) << 8)
        | (UInt32(data[b + 2]) << 16)
        | (UInt32(data[b + 3]) << 24)
}
