import Foundation
#if canImport(zlib)
import zlib
#endif

/// Minimal gzip + ustar reader for firmware update packages. Only regular files and folders.
public enum TarGz {
    public struct Entry: Sendable, Equatable {
        public var path: String
        public var data: Data
    }

    public enum ArchiveError: Error, Equatable, CustomStringConvertible, LocalizedError {
        case notGzip
        case corrupt(String)
        case tooLarge

        public var description: String {
            switch self {
            case .notGzip: L("The package is not a gzip archive")
            case .corrupt(let why): L("The package is damaged: \(why)")
            case .tooLarge: L("The package is unexpectedly large")
            }
        }

        public var errorDescription: String? { description }
    }

    public static let maxUnpackedBytes = 64 * 1024 * 1024

    public static func extract(_ gz: Data) throws -> [Entry] {
        try untar(gunzip(gz))
    }

    /// Strips the gzip framing (RFC 1952) and inflates the raw deflate stream inside with bounded memory + trailer verification.
    public static func gunzip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw ArchiveError.notGzip }
        let flags = bytes[3]
        var offset = 10
        let trailer = bytes.count - 8
        if flags & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= trailer else { throw ArchiveError.corrupt("extra field") }
            let extraLength = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLength
            guard offset <= trailer else { throw ArchiveError.corrupt("extra field") }
        }
        if flags & 0x08 != 0 { // FNAME
            while offset < trailer, bytes[offset] != 0 { offset += 1 }
            guard offset < trailer else { throw ArchiveError.corrupt("filename") }
            offset += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while offset < trailer, bytes[offset] != 0 { offset += 1 }
            guard offset < trailer else { throw ArchiveError.corrupt("comment") }
            offset += 1
        }
        if flags & 0x02 != 0 { // FHCRC
            guard offset + 2 <= trailer else { throw ArchiveError.corrupt("header crc") }
            offset += 2
        }
        guard offset <= trailer else { throw ArchiveError.corrupt("header") }

        let expectedCRC = UInt32(bytes[trailer])
            | (UInt32(bytes[trailer + 1]) << 8)
            | (UInt32(bytes[trailer + 2]) << 16)
            | (UInt32(bytes[trailer + 3]) << 24)
        let expectedISIZE = UInt32(bytes[trailer + 4])
            | (UInt32(bytes[trailer + 5]) << 8)
            | (UInt32(bytes[trailer + 6]) << 16)
            | (UInt32(bytes[trailer + 7]) << 24)

#if canImport(zlib)
        return try inflateBounded(bytes[offset ..< trailer], expectedCRC: expectedCRC, expectedISIZE: expectedISIZE)
#else
        let deflated = data.subdata(in: data.startIndex + offset ..< data.endIndex - 8)
        guard let inflated = try? (deflated as NSData).decompressed(using: .zlib) as Data else {
            throw ArchiveError.corrupt("deflate stream")
        }
        guard inflated.count <= maxUnpackedBytes else { throw ArchiveError.tooLarge }
        return inflated
#endif
    }

#if canImport(zlib)
    private static func inflateBounded(_ compressed: ArraySlice<UInt8>, expectedCRC: UInt32, expectedISIZE: UInt32) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw ArchiveError.corrupt("zlib init") }
        defer { inflateEnd(&stream) }

        let chunkSize = 64 * 1024
        var scratch = [UInt8](repeating: 0, count: chunkSize)
        var output = Data()
        var crc = UInt32(zlib.crc32(0, nil, 0))

        let status: Int32 = try compressed.withUnsafeBufferPointer { inBuffer in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBuffer.baseAddress)
            stream.avail_in = uInt(inBuffer.count)

            while true {
                let stepStatus = scratch.withUnsafeMutableBufferPointer { outBuffer -> Int32 in
                    stream.next_out = outBuffer.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxUnpackedBytes { throw ArchiveError.tooLarge }
                    crc = scratch.withUnsafeBufferPointer { buf in
                        UInt32(zlib.crc32(uLong(crc), buf.baseAddress, uInt(produced)))
                    }
                    output.append(contentsOf: scratch.prefix(produced))
                }
                if stepStatus == Z_STREAM_END { return stepStatus }
                if stepStatus != Z_OK { throw ArchiveError.corrupt("deflate stream") }
                if stream.avail_in == 0 && stream.avail_out > 0 {
                    throw ArchiveError.corrupt("truncated deflate stream")
                }
            }
        }
        guard status == Z_STREAM_END else { throw ArchiveError.corrupt("deflate stream") }
        guard crc == expectedCRC, UInt32(truncatingIfNeeded: output.count) == expectedISIZE else {
            throw ArchiveError.corrupt("checksum")
        }
        return output
    }
#endif

    public static func untar(_ tar: Data) throws -> [Entry] {
        var entries: [Entry] = []
        var offset = tar.startIndex
        while offset + 512 <= tar.endIndex {
            let header = tar.subdata(in: offset ..< offset + 512)
            if header.allSatisfy({ $0 == 0 }) { break } // end-of-archive marker
            let name = field(header, 0, 100)
            let prefix = field(header, 345, 155)
            let path = prefix.isEmpty ? name : prefix + "/" + name
            guard let size = Int(field(header, 124, 12).trimmingCharacters(in: .whitespaces), radix: 8),
                  size >= 0, size <= maxUnpackedBytes else {
                throw ArchiveError.corrupt("size of \(path)")
            }
            let type = header[header.startIndex + 156]
            let dataStart = offset + 512
            let (dataEnd, overflow) = dataStart.addingReportingOverflow(size)
            guard !overflow, dataEnd <= tar.endIndex else { throw ArchiveError.corrupt("truncated \(path)") }
            if type == UInt8(ascii: "0") || type == 0 {
                entries.append(Entry(path: path, data: tar.subdata(in: dataStart ..< dataEnd)))
            }
            let paddedBlocks = ((size + 511) / 512) * 512
            let (nextOffset, offsetOverflow) = dataStart.addingReportingOverflow(paddedBlocks)
            guard !offsetOverflow else { throw ArchiveError.corrupt("offset \(path)") }
            offset = nextOffset
        }
        return entries
    }

    private static func field(_ header: Data, _ start: Int, _ length: Int) -> String {
        let slice = header.subdata(in: header.startIndex + start ..< header.startIndex + start + length)
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[slice.startIndex..<end], as: UTF8.self)
    }
}
