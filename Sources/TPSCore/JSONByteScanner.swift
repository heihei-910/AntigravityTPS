import Foundation
import Darwin

/// Zero-allocation byte-level JSONL header scanners replacing NSRegularExpression
/// and String decoding on millions of skipped log lines.
public enum JSONByteScanner {
    @inline(__always)
    public static func contains(_ haystack: UnsafeRawBufferPointer, needle: StaticString) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= needle.utf8CodeUnitCount else { return false }
        return memmem(base, haystack.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }

    /// Finds the unescaped string value for a JSON key token like `"type"` within the buffer.
    /// Zero heap allocation until a match is actually found and extracted.
    public static func stringValue(in haystack: UnsafeRawBufferPointer, key: StaticString) -> String? {
        guard let valueRange = rawValueRange(in: haystack, key: key) else { return nil }
        return String(decoding: haystack[valueRange], as: UTF8.self)
    }

    public static func rawValueRange(in haystack: UnsafeRawBufferPointer, key: StaticString) -> Range<Int>? {
        guard let base = haystack.baseAddress else { return nil }
        let keyLen = key.utf8CodeUnitCount
        var searchStart = 0
        while searchStart + keyLen < haystack.count {
            guard let found = memmem(base.advanced(by: searchStart), haystack.count - searchStart, key.utf8Start, keyLen) else {
                return nil
            }
            var idx = base.distance(to: found) + keyLen
            // Skip ASCII whitespace
            while idx < haystack.count && isWS(haystack[idx]) { idx += 1 }
            guard idx < haystack.count && haystack[idx] == 58 /* ':' */ else {
                searchStart = base.distance(to: found) + 1
                continue
            }
            idx += 1
            while idx < haystack.count && isWS(haystack[idx]) { idx += 1 }
            guard idx < haystack.count && haystack[idx] == 34 /* '"' */ else {
                return nil
            }
            let valStart = idx + 1
            var valEnd = valStart
            while valEnd < haystack.count {
                let b = haystack[valEnd]
                if b == 92 /* '\\' */ {
                    valEnd += 2
                    continue
                }
                if b == 34 /* '"' */ {
                    return valStart..<valEnd
                }
                valEnd += 1
            }
            return nil
        }
        return nil
    }

    /// Zero-allocation fast comparison of a JSON key's string value against a literal.
    @inline(__always)
    public static func equals(_ haystack: UnsafeRawBufferPointer, range: Range<Int>, _ literal: StaticString) -> Bool {
        guard range.count == literal.utf8CodeUnitCount, let base = haystack.baseAddress else { return false }
        return memcmp(base.advanced(by: range.lowerBound), literal.utf8Start, literal.utf8CodeUnitCount) == 0
    }

    @inline(__always)
    private static func isWS(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }
}
