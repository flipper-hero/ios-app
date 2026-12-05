import Foundation

public enum PM5FrameConstants {
    /// Preamble magic bytes for NG host -> device commands (`"PM3a"` LE).
    public static let cmdMagic: UInt32 = 0x6133_4D50
    /// Preamble magic bytes for NG device -> host responses (`"PM3b"` LE).
    public static let respMagic: UInt32 = 0x6233_4D50
    /// Placeholder postamble magic when CRC is omitted (`"a3"` LE).
    public static let cmdPostambleMagic: UInt16 = 0x3361
    /// Placeholder postamble magic when CRC is omitted (`"b3"` LE).
    public static let respPostambleMagic: UInt16 = 0x3362
    public static let maxNGDataSize = 4064
    public static let maxRespDataSize = 4096
    public static let maxBufferBytes = 64 * 1024

    static let cmdHeaderLen = 8
    static let respHeaderLen = 10
    static let postambleLen = 2
}

/// ISO/IEC 14443-A 16-bit CRC (`init = 0x6363`, reflected polynomial `0x8408`).
/// Proxmark NG wire postamble carries the two CRC bytes big-endian (high byte first).
public func pm5CRC14443A(_ data: Data) -> UInt16 {
    var crc: UInt16 = 0x6363
    for byte in data {
        var ch = byte ^ UInt8(crc & 0xFF)
        ch ^= ch << 4
        let wide = UInt16(ch)
        crc = (crc >> 8) ^ (wide << 8) ^ (wide << 3) ^ (wide >> 4)
    }
    return crc
}

/// Encodes one Proxmark NG command frame (`PM3a` + `len|0x8000` + `cmd` + `payload` + postamble).
public func encodePM5NGCommand(cmd: UInt16, payload: Data = Data(), useCRC: Bool = true) throws -> Data {
    guard payload.count <= PM5FrameConstants.maxNGDataSize else {
        throw PM5Error.frameTooLarge(payload.count)
    }
    let lenNG = UInt16(payload.count & 0x7FFF) | 0x8000
    var frame = Data(capacity: PM5FrameConstants.cmdHeaderLen + payload.count + PM5FrameConstants.postambleLen)
    appendUInt32LE(PM5FrameConstants.cmdMagic, to: &frame)
    appendUInt16LE(lenNG, to: &frame)
    appendUInt16LE(cmd, to: &frame)
    frame.append(payload)
    if useCRC {
        let crc = pm5CRC14443A(frame)
        frame.append(UInt8(crc >> 8))
        frame.append(UInt8(crc & 0xFF))
    } else {
        appendUInt16LE(PM5FrameConstants.cmdPostambleMagic, to: &frame)
    }
    return frame
}

public struct PM5Response: Sendable, Equatable {
    public let cmd: UInt16
    public let ng: Bool
    public let status: Int8
    public let reason: Int8
    public let data: Data

    public init(cmd: UInt16, ng: Bool, status: Int8, reason: Int8, data: Data) {
        self.cmd = cmd
        self.ng = ng
        self.status = status
        self.reason = reason
        self.data = data
    }
}

/// Streaming decoder that resynchronizes on `"PM3b"` across arbitrary chunk boundaries.
public struct PM5Decoder: Sendable {
    private var buf = Data()

    public init() {}

    public var buffered: Int { buf.count }

    public mutating func push(_ chunk: Data) throws -> [PM5Response] {
        guard buf.count + chunk.count <= PM5FrameConstants.maxBufferBytes else {
            buf.removeAll()
            throw PM5Error.frameTooLarge(PM5FrameConstants.maxBufferBytes)
        }
        buf.append(chunk)

        var frames: [PM5Response] = []
        let magic = Data([0x50, 0x4D, 0x33, 0x62]) // "PM3b"
        let placeholderPost = Data([
            UInt8(PM5FrameConstants.respPostambleMagic & 0xFF),
            UInt8(PM5FrameConstants.respPostambleMagic >> 8),
        ])

        while true {
            guard let range = buf.firstRange(of: magic) else {
                if buf.count > 3 {
                    buf = Data(buf.suffix(3))
                }
                break
            }
            if range.lowerBound > buf.startIndex {
                buf.removeSubrange(buf.startIndex ..< range.lowerBound)
            }
            if buf.count < PM5FrameConstants.respHeaderLen {
                break
            }

            let lenNG = UInt16(buf[buf.startIndex + 4]) | (UInt16(buf[buf.startIndex + 5]) << 8)
            let length = Int(lenNG & 0x7FFF)
            if length > PM5FrameConstants.maxRespDataSize {
                buf.removeFirst(1)
                continue
            }

            let total = PM5FrameConstants.respHeaderLen + length + PM5FrameConstants.postambleLen
            if buf.count < total {
                break
            }

            let headerAndPayloadEnd = buf.startIndex + PM5FrameConstants.respHeaderLen + length
            let postStart = headerAndPayloadEnd
            let post = buf.subdata(in: postStart ..< (postStart + 2))
            let expectedCRC = pm5CRC14443A(buf.subdata(in: buf.startIndex ..< headerAndPayloadEnd))
            let expectedPost = Data([UInt8(expectedCRC >> 8), UInt8(expectedCRC & 0xFF)])
            if post != placeholderPost && post != expectedPost {
                buf.removeFirst(1)
                continue
            }

            let status = Int8(bitPattern: buf[buf.startIndex + 6])
            let reason = Int8(bitPattern: buf[buf.startIndex + 7])
            let cmd = UInt16(buf[buf.startIndex + 8]) | (UInt16(buf[buf.startIndex + 9]) << 8)
            let payloadStart = buf.startIndex + PM5FrameConstants.respHeaderLen
            let data = buf.subdata(in: payloadStart ..< headerAndPayloadEnd)
            buf.removeFirst(total)

            frames.append(PM5Response(
                cmd: cmd,
                ng: (lenNG & 0x8000) != 0,
                status: status,
                reason: reason,
                data: data
            ))
        }

        return frames
    }
}

@inline(__always)
func appendUInt16LE(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8(value >> 8))
}

@inline(__always)
func appendUInt32LE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}
