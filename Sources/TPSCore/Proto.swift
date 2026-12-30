import Foundation

// Zero-copy Protocol Buffers wire decoder for Antigravity SQLite metadata blobs.
public struct ProtoMessage {
    public let bytes: UnsafeBufferPointer<UInt8>
    public var start: Int = 0
    public let end: Int

    public enum Value {
        case integer(UInt64)
        case message(ProtoMessage)
    }

    public init(_ pointer: UnsafeRawPointer, count: Int) {
        bytes = UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: UInt8.self), count: count)
        end = count
    }

    private init(bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) {
        self.bytes = bytes
        self.start = start
        self.end = end
    }

    private func varint(_ position: inout Int) -> UInt64? {
        var result: UInt64 = 0
        for shift in 0..<10 {
            guard position < end else { return nil }
            let byte = bytes[position]
            position += 1
            guard shift < 9 || byte & 0x7f <= 1 else { return nil }
            result |= UInt64(byte & 0x7f) << (shift * 7)
            if byte & 0x80 == 0 { return result }
        }
        return nil
    }

    public func values(_ wanted: Int) -> [Value] {
        var position = start
        var results: [Value] = []
        while position < end {
            guard let tag = varint(&position), tag >> 3 > 0 else { return [] }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = varint(&position) else { return [] }
                if field == wanted { results.append(.integer(value)) }
            case 2:
                guard let length = varint(&position), length <= UInt64(end - position) else { return [] }
                let next = position + Int(length)
                if field == wanted {
                    results.append(.message(ProtoMessage(bytes: bytes, start: position, end: next)))
                }
                position = next
            case 1, 5:
                let length = (tag & 7 == 1) ? 8 : 4
                guard end - position >= length else { return [] }
                position += length
            default:
                return []
            }
        }
        return results
    }

    public func message(_ number: Int) -> ProtoMessage? {
        guard let value = values(number).first, case .message(let message) = value else { return nil }
        return message
    }

    public func integer(_ number: Int) -> Int? {
        guard let value = values(number).first, case .integer(let integer) = value else { return nil }
        return Int(exactly: integer)
    }

    public func string(_ number: Int) -> String? {
        guard let m = message(number) else { return nil }
        let value = String(bytes: m.bytes[m.start..<m.end], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    public var packedIntegers: [Int]? {
        var position = start
        var result: [Int] = []
        while position < end {
            guard let raw = varint(&position), let value = Int(exactly: raw) else { return nil }
            result.append(value)
        }
        return result
    }

    public var seconds: Double? {
        let whole = integer(1) ?? 0
        let nanos = integer(2) ?? 0
        guard whole >= 0, nanos >= 0, nanos < 1_000_000_000 else { return nil }
        let total = Double(whole) + Double(nanos) / 1_000_000_000
        return total > 0 ? total : nil
    }
}
