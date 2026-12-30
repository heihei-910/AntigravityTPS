import Foundation

public enum GlobalDateRange: String, CaseIterable {
    case today = "今天"
    case all = "全部历史"
}

public enum DateZone {
    public static let key = "codexTotalsDateZone"

    public static let defaultIdentifier = "Asia/Shanghai"

    public static func zone(_ identifier: String?) -> TimeZone {
        TimeZone(identifier: identifier ?? defaultIdentifier) ?? TimeZone(identifier: "Asia/Shanghai") ?? .gmt
    }

    public static var current: TimeZone {
        zone(defaultIdentifier)
    }

    public static func label(_ zone: TimeZone = DateZone.current) -> String {
        switch zone.identifier {
        case "UTC", "GMT": return "UTC"
        case "Asia/Shanghai": return "上海时间"
        default: return zone.identifier
        }
    }

    public static func dayKey(_ date: Date = Date(), zone: TimeZone = DateZone.current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    /// "today" starts at local midnight, "all" includes all history.
    public static func cutoff(_ range: GlobalDateRange, zone: TimeZone, now: Date = Date()) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        switch range {
        case .today: return today.timeIntervalSince1970
        case .all: return 0
        }
    }
}

/// Fast lock-free date formatting for UTC and Asia/Shanghai (no ObjC DateFormatter overhead).
/// Falls back to a locked DateFormatter cache for custom IANA timezones or custom patterns.
public final class DateFormatterCache {
    public static let shared = DateFormatterCache()

    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]
    private let isoFractional: ISO8601DateFormatter
    private let isoPlain: ISO8601DateFormatter

    private init() {
        isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
    }

    @inline(__always)
    private static func twoDigits(_ value: Int) -> (UInt8, UInt8) {
        let clamped = max(0, min(99, value))
        return (UInt8(48 + clamped / 10), UInt8(48 + clamped % 10))
    }

    @inline(__always)
    private static func fourDigits(_ value: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let c = max(0, min(9999, value))
        return (
            UInt8(48 + (c / 1000) % 10),
            UInt8(48 + (c / 100) % 10),
            UInt8(48 + (c / 10) % 10),
            UInt8(48 + c % 10)
        )
    }

    private func fastFormat(_ stamp: Double, format: String, offsetSeconds: Int64) -> String? {
        var secs = time_t(Int64(stamp.rounded(.towardZero)) + offsetSeconds)
        var tmVal = tm()
        guard gmtime_r(&secs, &tmVal) != nil else { return nil }
        let year = Int(tmVal.tm_year) + 1900
        let month = Int(tmVal.tm_mon) + 1
        let day = Int(tmVal.tm_mday)
        let hour = Int(tmVal.tm_hour)
        let min = Int(tmVal.tm_min)
        let sec = Int(tmVal.tm_sec)

        let (m1, m2) = Self.twoDigits(month)
        let (d1, d2) = Self.twoDigits(day)
        let (h1, h2) = Self.twoDigits(hour)
        let (n1, n2) = Self.twoDigits(min)
        let (s1, s2) = Self.twoDigits(sec)

        switch format {
        case "MM-dd HH:mm:ss":
            let bytes: [UInt8] = [m1, m2, 45, d1, d2, 32, h1, h2, 58, n1, n2, 58, s1, s2]
            return String(decoding: bytes, as: UTF8.self)
        case "yyyy-MM-dd HH:mm:ss":
            let (y1, y2, y3, y4) = Self.fourDigits(year)
            let bytes: [UInt8] = [y1, y2, y3, y4, 45, m1, m2, 45, d1, d2, 32, h1, h2, 58, n1, n2, 58, s1, s2]
            return String(decoding: bytes, as: UTF8.self)
        case "HH:mm:ss":
            let bytes: [UInt8] = [h1, h2, 58, n1, n2, 58, s1, s2]
            return String(decoding: bytes, as: UTF8.self)
        case "HH:mm":
            let bytes: [UInt8] = [h1, h2, 58, n1, n2]
            return String(decoding: bytes, as: UTF8.self)
        case "MM-dd HH:mm":
            let bytes: [UInt8] = [m1, m2, 45, d1, d2, 32, h1, h2, 58, n1, n2]
            return String(decoding: bytes, as: UTF8.self)
        default:
            return nil
        }
    }

    public func format(_ stamp: Double?, format: String = "MM-dd HH:mm:ss", zone: TimeZone? = nil) -> String {
        guard let stamp, stamp > 0 else { return "—" }
        let resolvedZone = zone ?? DateZone.current
        switch resolvedZone.identifier {
        case "UTC", "GMT":
            if let fast = fastFormat(stamp, format: format, offsetSeconds: 0) { return fast }
        case "Asia/Shanghai":
            // Asia/Shanghai has been fixed UTC+8 since 1992.
            if stamp >= 694_224_000, let fast = fastFormat(stamp, format: format, offsetSeconds: 28_800) { return fast }
        default:
            break
        }
        let cacheKey = resolvedZone.identifier + "|" + format
        lock.lock()
        defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = formatters[cacheKey] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = resolvedZone
            formatter.dateFormat = format
            formatters[cacheKey] = formatter
        }
        return formatter.string(from: Date(timeIntervalSince1970: stamp))
    }

    /// Fast lock-free parser for standard ISO-8601 UTC timestamps like "2026-12-30T01:00:00.123Z".
    public func parseISO8601(_ text: String?) -> Double? {
        guard let text else { return nil }
        return text.utf8.withContiguousStorageIfAvailable { buf -> Double? in
            Self.parseISO8601UTF8(UnsafeRawBufferPointer(buf))
        } ?? parseISO8601Fallback(text)
    }

    /// Zero-allocation ISO-8601 UTC parser operating directly on raw UTF-8 bytes.
    public static func parseISO8601UTF8(_ bytes: UnsafeRawBufferPointer) -> Double? {
        let count = bytes.count
        guard count >= 20 else { return nil }
        @inline(__always) func digit(_ i: Int) -> Int? {
            let b = bytes[i]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        guard bytes[4] == 45, bytes[7] == 45, (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58 else { return nil }
        guard let y1 = digit(0), let y2 = digit(1), let y3 = digit(2), let y4 = digit(3),
              let mo1 = digit(5), let mo2 = digit(6),
              let d1 = digit(8), let d2 = digit(9),
              let h1 = digit(11), let h2 = digit(12),
              let mi1 = digit(14), let mi2 = digit(15),
              let s1 = digit(17), let s2 = digit(18) else { return nil }

        let year = y1 * 1000 + y2 * 100 + y3 * 10 + y4
        let month = mo1 * 10 + mo2
        let day = d1 * 10 + d2
        let hour = h1 * 10 + h2
        let minute = mi1 * 10 + mi2
        let second = s1 * 10 + s2
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }

        var idx = 19
        var frac = 0.0
        if idx < count && bytes[idx] == 46 {
            idx += 1
            var scale = 0.1
            while idx < count, let d = digit(idx) {
                frac += Double(d) * scale
                scale *= 0.1
                idx += 1
            }
        }
        guard idx < count else { return nil }
        var offset: Int64 = 0
        let tz = bytes[idx]
        if tz == 90 || tz == 122 {
            // 'Z' / 'z'
            guard idx + 1 == count else { return nil }
        } else if tz == 43 || tz == 45 {
            let sign: Int64 = (tz == 43) ? 1 : -1
            guard idx + 5 <= count,
                  let oh1 = digit(idx + 1), let oh2 = digit(idx + 2) else { return nil }
            let minStart = (bytes[idx + 3] == 58) ? idx + 4 : idx + 3
            guard minStart + 2 == count,
                  let om1 = digit(minStart), let om2 = digit(minStart + 1) else { return nil }
            offset = sign * Int64((oh1 * 10 + oh2) * 3600 + (om1 * 10 + om2) * 60)
        } else {
            return nil
        }

        // Howard Hinnant's civil-from-days inverse algorithm (exact for Gregorian calendar).
        let yAdj = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (yAdj >= 0 ? yAdj : yAdj - 399) / 400
        let yoe = yAdj - era * 400
        let mp = Int64(month) + (month > 2 ? -3 : 9)
        let doy = (153 * mp + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let totalSecs = days * 86_400 + Int64(hour) * 3600 + Int64(minute) * 60 + Int64(second) - offset
        return Double(totalSecs) + frac
    }

    private func parseISO8601Fallback(_ text: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return (isoFractional.date(from: text) ?? isoPlain.date(from: text))?.timeIntervalSince1970
    }
}

public func number(_ value: Int) -> String {
    if value < 0 { return "-" + number(-value) }
    if value < 1000 { return String(value) }
    let digits = Array(String(value).utf8)
    var out: [UInt8] = []
    out.reserveCapacity(digits.count + digits.count / 3)
    for (i, d) in digits.enumerated() {
        let remaining = digits.count - i
        if i > 0 && remaining % 3 == 0 { out.append(44) } // ','
        out.append(d)
    }
    return String(decoding: out, as: UTF8.self)
}

public func rate(_ value: Double?) -> String {
    value.map { String(format: "%.1f", $0) } ?? "—"
}

public func seconds(_ value: Double?) -> String {
    value.map { String(format: "%.2f s", $0) } ?? "—"
}

public func percent(_ value: Double?) -> String {
    value.map { String(format: "%.1f%%", $0 * 100) } ?? "—"
}

public func dateText(_ stamp: Double?, format: String = "MM-dd HH:mm:ss", zone: TimeZone? = nil) -> String {
    DateFormatterCache.shared.format(stamp, format: format, zone: zone)
}
