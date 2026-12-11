import Foundation

enum MeshBleWire {
    static let wideHeader = 10
    static let maxEnvelopeBytes = 65_536
    static let maxWideChunks = (maxEnvelopeBytes + 9) / 10
    private static let legacyHeader = 8
    private static let maxWrite = 168

    struct Chunk {
        let messageId: UInt32
        let index: Int
        let total: Int
        let wide: Bool
        let payload: Data
    }

    static func fragment(_ envelope: Data, messageId: UInt32, maximumWrite: Int, allowWide: Bool) -> [Data] {
        let writeBytes = min(maximumWrite, maxWrite)
        guard !envelope.isEmpty, envelope.count <= maxEnvelopeBytes, writeBytes > legacyHeader else { return [] }
        let wide = envelope.count > (writeBytes - legacyHeader) * 255
        guard !wide || allowWide else { return [] }
        let header = wide ? wideHeader : legacyHeader
        let payloadBytes = writeBytes - header
        guard payloadBytes > 0 else { return [] }
        let total = (envelope.count + payloadBytes - 1) / payloadBytes
        guard total <= maxWideChunks else { return [] }

        let prefix: [UInt8] = [
            0x4d, wide ? 2 : 1,
            UInt8(truncatingIfNeeded: messageId >> 24), UInt8(truncatingIfNeeded: messageId >> 16),
            UInt8(truncatingIfNeeded: messageId >> 8), UInt8(truncatingIfNeeded: messageId)
        ]
        return (0..<total).map { index in
            var chunk = Data(prefix)
            if wide {
                chunk.append(UInt8(truncatingIfNeeded: index >> 8))
                chunk.append(UInt8(truncatingIfNeeded: index))
                chunk.append(UInt8(truncatingIfNeeded: total >> 8))
                chunk.append(UInt8(truncatingIfNeeded: total))
            } else {
                chunk.append(UInt8(index))
                chunk.append(UInt8(total))
            }
            let start = envelope.startIndex + index * payloadBytes
            chunk.append(contentsOf: envelope[start..<min(envelope.endIndex, start + payloadBytes)])
            return chunk
        }
    }

    static func parse(_ data: Data, allowWide: Bool) -> Chunk? {
        guard data.count > legacyHeader, data.count <= maxWrite else { return nil }
        let bytes = [UInt8](data)
        let wide = bytes[1] == 2
        let header = wide ? wideHeader : legacyHeader
        guard bytes[0] == 0x4d, bytes[1] == 1 || (wide && allowWide && bytes.count > header) else { return nil }
        let messageId = UInt32(bytes[2]) << 24 | UInt32(bytes[3]) << 16 | UInt32(bytes[4]) << 8 | UInt32(bytes[5])
        let index = wide ? (Int(bytes[6]) << 8) | Int(bytes[7]) : Int(bytes[6])
        let total = wide ? (Int(bytes[8]) << 8) | Int(bytes[9]) : Int(bytes[7])
        guard index < total, total <= maxWideChunks else { return nil }
        return Chunk(messageId: messageId, index: index, total: total, wide: wide, payload: Data(bytes.dropFirst(header)))
    }
}
