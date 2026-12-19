import Foundation

/// XMLTV `start` / `stop` timestamp fast path. Ported from Android
/// core/parser/XmltvDate.kt (2a79c88d).
///
/// It runs twice per programme (150k+ programmes on a large guide), and a
/// feed whose timestamps carry no zone suffix made the first DateFormatter
/// fail on every call before the second one succeeded. `parse` decodes the
/// two shapes feeds actually use by hand:
///   `yyyyMMddHHmmss`          -> UTC
///   `yyyyMMddHHmmss +HHMM`    -> that offset
/// and returns nil for EVERYTHING else (odd widths, "GMT+01:00", trailing
/// text, out-of-range fields a lenient formatter would roll over, pre-1900
/// dates), so the caller falls back to its formatters. The fast path can only
/// ever be a faster route to the same answer; Scripts/xmltv-date-tests pins
/// that.
enum XMLTVDateFastPath {

    /// Nil means "not a shape I am certain about": the caller falls back.
    static func parse(_ s: String) -> Date? {
        var u = Substring(s).utf8
        // Trim surrounding spaces and tabs (the caller's old trim).
        while let f = u.first, f == 0x20 || f == 0x09 { u = u.dropFirst() }
        while let l = u.last, l == 0x20 || l == 0x09 { u = u.dropLast() }
        let b = Array(u)
        let n = b.count
        guard n == 14 || n == 20 else { return nil }
        for i in 0..<14 where !(0x30...0x39).contains(b[i]) { return nil }
        func num(_ start: Int, _ len: Int) -> Int {
            var v = 0
            for i in start..<(start + len) { v = v * 10 + Int(b[i] - 0x30) }
            return v
        }
        let year = num(0, 4), month = num(4, 2), day = num(6, 2)
        let hour = num(8, 2), minute = num(10, 2), second = num(12, 2)
        guard year >= 1900, (1...12).contains(month), hour <= 23, minute <= 59, second <= 59 else { return nil }
        guard day >= 1, day <= daysInMonth(year, month) else { return nil }
        var offset = 0
        if n == 20 {
            guard b[14] == 0x20 else { return nil }
            let sign: Int
            switch b[15] {
            case 0x2B: sign = 1
            case 0x2D: sign = -1
            default: return nil
            }
            for i in 16..<20 where !(0x30...0x39).contains(b[i]) { return nil }
            let oh = num(16, 2), om = num(18, 2)
            guard oh <= 23, om <= 59 else { return nil }
            offset = sign * (oh * 3600 + om * 60)
        }
        let epoch = daysFromCivil(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }

    private static func isLeap(_ y: Int) -> Bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }

    private static func daysInMonth(_ y: Int, _ m: Int) -> Int {
        switch m {
        case 2: return isLeap(y) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 for a proleptic-Gregorian date (Howard Hinnant's algorithm).
    private static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
