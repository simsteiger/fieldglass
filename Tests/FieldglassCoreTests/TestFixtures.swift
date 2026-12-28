import Foundation
@testable import FieldglassCore
// Synthetic classic TIFFs. No fixtures on disk: every byte is written here.
// Inline field values are left-justified in the 4-byte slot, matching TIFF 6.0.

struct BuiltTIFF {
    var data: Data
    var ifdOffset: Int
    var ifdSize: Int
}

enum TIFFBytes {
    static let xmpPacket = Data(
        """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\
        <x:xmpmeta xmlns:x="adobe:ns:meta/">\
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/>\
        </x:xmpmeta><?xpacket end="w"?>
        """.utf8
    )

    static func malformedBigTIFF() -> Data {
        // BigTIFF with an offset-size word of zero instead of eight.
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0x49
        bytes[1] = 0x49
        bytes[2] = 43
        bytes[4] = 8
        return Data(bytes)
    }

    static func grayscale(
        width: Int,
        height: Int,
        samples: [UInt16],
        bitsPerSample: Int = 16,
        samplesPerPixel: Int = 1,
        compression: UInt16 = 1,
        rowsPerStrip: Int? = nil,
        bigEndian: Bool = false,
        ifdAtEOF: Bool = false,
        xmp: Data? = nil,
        includePixels: Bool = true,
        predictor: UInt16? = nil,
        encodedBlocks: [[UInt8]]? = nil,
        tileWidth: Int? = nil,
        description: String? = nil,
        imageJLabels: [String] = []
    ) -> BuiltTIFF {
        precondition(samples.count == width * height)
        precondition(bitsPerSample == 8 || bitsPerSample == 16 || (bitsPerSample == 32 && encodedBlocks != nil))
        let bytesPerSample = bitsPerSample / 8
        let rps = rowsPerStrip ?? height
        precondition(rps > 0)

        var strips: [[UInt8]] = []
        var row = 0
        while row < height {
            let rows = min(rps, height - row)
            var strip: [UInt8] = []
            strip.reserveCapacity(rows * width * bytesPerSample)
            for y in row..<(row + rows) {
                for x in 0..<width {
                    let sample = samples[y * width + x]
                    if bitsPerSample == 8 {
                        strip.append(UInt8(truncatingIfNeeded: sample))
                    } else if bigEndian {
                        strip.append(UInt8(sample >> 8))
                        strip.append(UInt8(sample & 0xff))
                    } else {
                        strip.append(UInt8(sample & 0xff))
                        strip.append(UInt8(sample >> 8))
                    }
                }
            }
            strips.append(strip)
            row += rows
        }

        if let encodedBlocks { strips = encodedBlocks }
        let pixelBytes = strips.reduce(0) { $0 + $1.count }
        let trailer = ifdAtEOF ? (xmp ?? Data()) : Data()

        struct Field {
            var tag: UInt16
            var type: UInt16
            var values: [UInt32]
        }

        var fields: [Field] = [
            Field(tag: 256, type: 4, values: [UInt32(width)]),
            Field(tag: 257, type: 4, values: [UInt32(height)]),
            Field(tag: 258, type: 3, values: [UInt32(bitsPerSample)]),
            Field(tag: 259, type: 3, values: [UInt32(compression)]),
            Field(tag: 262, type: 3, values: [samplesPerPixel >= 3 ? 2 : 1]),
            Field(tag: 277, type: 3, values: [UInt32(samplesPerPixel)]),
            Field(tag: tileWidth == nil ? 278 : 323, type: 4, values: [UInt32(rps)]),
        ]
        if bitsPerSample == 32 { fields.append(Field(tag: 339, type: 3, values: [3])) }
        if let tileWidth { fields.append(Field(tag: 322, type: 4, values: [UInt32(tileWidth)])) }
        if let predictor { fields.append(Field(tag: 317, type: 3, values: [UInt32(predictor)])) }

        if let description { fields.append(Field(tag: 270, type: 2, values: description.utf8.map(UInt32.init) + [0])) }
        if !imageJLabels.isEmpty {
            let strings = imageJLabels.map { Array($0.data(using: bigEndian ? .utf16BigEndian : .utf16LittleEndian)!) }
            let counts = [UInt32(12)] + strings.map { UInt32($0.count) }
            let prefix = Array((bigEndian ? "IJIJlabl" : "JIJIlbal").utf8) + u32(UInt32(strings.count))
            fields.append(Field(tag: 50838, type: 4, values: counts))
            fields.append(Field(tag: 50839, type: 7, values: (prefix + strings.flatMap { $0 }).map(UInt32.init)))
        }

        func storedSize(_ field: Field) -> Int {
            field.values.count * (field.type == 3 ? 2 : (field.type == 4 ? 4 : 1))
        }

        // StripOffsets (273) and StripByteCounts (279) join the directory after we know where pixels sit.
        let directoryCount = fields.count + 2
        let ifdSize = 2 + directoryCount * 12 + 4
        var externalSize = 0
        for field in fields where storedSize(field) > 4 {
            externalSize += storedSize(field)
        }
        let stripCount = strips.count
        if stripCount > 1 {
            externalSize += stripCount * 4 * 2
        }

        let ifdOffset: Int
        let externalBase: Int
        let pixelBase: Int
        if ifdAtEOF {
            pixelBase = 8
            ifdOffset = 8 + pixelBytes + trailer.count
            externalBase = ifdOffset + ifdSize
        } else {
            ifdOffset = 8
            externalBase = 8 + ifdSize
            pixelBase = externalBase + externalSize
        }
        // EOF layout is header, pixels, XMP, IFD, then any out-of-line tables.
        // Classic layout ends at the pixels, so dropping them leaves a short strip.
        let fileSize: Int
        if ifdAtEOF {
            fileSize = externalBase + externalSize
        } else if includePixels {
            fileSize = pixelBase + pixelBytes
        } else {
            fileSize = pixelBase
        }

        var stripOffsets: [UInt32] = []
        var stripCounts: [UInt32] = []
        var cursor = pixelBase
        for strip in strips {
            stripOffsets.append(UInt32(cursor))
            stripCounts.append(UInt32(strip.count))
            cursor += strip.count
        }

        var buffer = [UInt8](repeating: 0, count: fileSize)
        func poke(_ bytes: [UInt8], at offset: Int) {
            precondition(offset >= 0 && offset + bytes.count <= buffer.count)
            for (i, byte) in bytes.enumerated() { buffer[offset + i] = byte }
        }
        func u16(_ value: UInt16) -> [UInt8] {
            bigEndian
                ? [UInt8(value >> 8), UInt8(value & 0xff)]
                : [UInt8(value & 0xff), UInt8(value >> 8)]
        }
        func u32(_ value: UInt32) -> [UInt8] {
            bigEndian
                ? [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
                   UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
                : [UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
                   UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
        }
        func payload(_ field: Field) -> [UInt8] {
            var bytes: [UInt8] = []
            for value in field.values {
                if field.type == 3 { bytes.append(contentsOf: u16(UInt16(value))) }
                else if field.type == 4 { bytes.append(contentsOf: u32(value)) }
                else { bytes.append(UInt8(value)) }
            }
            return bytes
        }

        poke(bigEndian ? [0x4D, 0x4D] : [0x49, 0x49], at: 0)
        poke(u16(42), at: 2)
        poke(u32(UInt32(ifdOffset)), at: 4)

        var externalAt: [UInt16: Int] = [:]
        var externalCursor = externalBase
        if externalBase + externalSize <= buffer.count {
            for field in fields where storedSize(field) > 4 {
                let bytes = payload(field)
                poke(bytes, at: externalCursor)
                externalAt[field.tag] = externalCursor
                externalCursor += bytes.count
            }
        }

        var directory: [(tag: UInt16, type: UInt16, count: UInt32, inline: [UInt8], external: Int?)] = []
        for field in fields {
            let bytes = payload(field)
            if bytes.count <= 4 {
                var inline = [UInt8](repeating: 0, count: 4)
                for (i, byte) in bytes.enumerated() { inline[i] = byte }
                directory.append((field.tag, field.type, UInt32(field.values.count), inline, nil))
            } else {
                directory.append((field.tag, field.type, UInt32(field.values.count), u32(0), externalAt[field.tag]))
            }
        }

        func longField(tag: UInt16, values: [UInt32]) {
            let bytes = values.flatMap { u32($0) }
            if bytes.count <= 4 {
                var inline = [UInt8](repeating: 0, count: 4)
                for (i, byte) in bytes.enumerated() { inline[i] = byte }
                directory.append((tag, 4, UInt32(values.count), inline, nil))
            } else {
                let at = externalCursor
                poke(bytes, at: at)
                externalCursor += bytes.count
                directory.append((tag, 4, UInt32(values.count), u32(UInt32(at)), nil))
            }
        }
        longField(tag: tileWidth == nil ? 273 : 324, values: stripOffsets)
        longField(tag: tileWidth == nil ? 279 : 325, values: stripCounts)
        directory.sort { $0.tag < $1.tag }

        precondition(directory.count == directoryCount)
        poke(u16(UInt16(directory.count)), at: ifdOffset)
        for (index, entry) in directory.enumerated() {
            let at = ifdOffset + 2 + index * 12
            poke(u16(entry.tag), at: at)
            poke(u16(entry.type), at: at + 2)
            poke(u32(entry.count), at: at + 4)
            if let external = entry.external {
                poke(u32(UInt32(external)), at: at + 8)
            } else {
                poke(entry.inline, at: at + 8)
            }
        }
        poke(u32(0), at: ifdOffset + 2 + directory.count * 12)

        if !trailer.isEmpty {
            poke(Array(trailer), at: pixelBase + pixelBytes)
        }
        if includePixels {
            var at = pixelBase
            for strip in strips {
                poke(strip, at: at)
                at += strip.count
            }
        }

        return BuiltTIFF(data: Data(buffer), ifdOffset: ifdOffset, ifdSize: ifdSize)
    }
}

final class TempDir {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func close() { try? FileManager.default.removeItem(at: url) }
    func write(_ data: Data, _ name: String) throws -> URL {
        let file = url.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }
}

extension TIFFBytes {
    // Separate fixture writer for linked directories and inline LONG8 values.
    static func stack(wide: Bool, bigEndian: Bool = false, pages: Int = 4, cyclic: Bool = false, description: String? = nil) -> Data {
        let xml = description ?? """
        <?xml version="1.0"?><OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
        <Image><Pixels DimensionOrder="XYZCT" SizeZ="1" PhysicalSizeX="120.5859375" PhysicalSizeXUnit="nm">
        <Channel Name="637nm" Color="-16776961"/><Channel Name="561nm"/>
        <Channel Name="488nm"/><Channel Name="DNA &amp; RNA" Color="65535"/>
        </Pixels></Image></OME>
        """
        let slot = wide ? 8 : 4
        let headerSize = wide ? 16 : 8
        let directorySize = (wide ? 8 : 2) + 10 * (wide ? 20 : 12) + slot
        let pixelStart = headerSize + directorySize * pages
        let xmlStart = pixelStart + 8 * pages
        var data = Data(bigEndian ? [77, 77] : [73, 73])
        func append(_ value: Int, _ size: Int) {
            for i in 0..<size {
                let shift = 8 * (bigEndian ? size - i - 1 : i)
                data.append(UInt8(truncatingIfNeeded: value >> shift))
            }
        }
        append(wide ? 43 : 42, 2)
        if wide { append(8, 2); append(0, 2) }
        append(headerSize, slot)
        for i in 0..<pages {
            append(10, wide ? 8 : 2)
            func entry(_ tag: Int, _ type: Int, _ value: Int, count: Int = 1) {
                append(tag, 2)
                append(type, 2)
                append(count, slot)
                let size = type == 3 ? 2 : slot
                append(value, size)
                append(0, slot - size)
            }
            entry(256, 3, 2)
            entry(257, 3, 2)
            entry(258, 3, 16)
            entry(259, 3, 1)
            entry(262, 3, 1)
            entry(270, 2, xmlStart, count: xml.utf8.count + 1)
            entry(273, wide ? 16 : 4, pixelStart + i * 8)
            entry(277, 3, 1)
            entry(278, 3, 2)
            entry(279, wide ? 16 : 4, 8)
            append(i + 1 < pages ? headerSize + (i + 1) * directorySize : (cyclic ? headerSize : 0), slot)
        }
        for i in 0..<(pages * 4) { append(1000 + i, 2) }
        data.append(contentsOf: xml.utf8)
        data.append(0)
        return data
    }
}

