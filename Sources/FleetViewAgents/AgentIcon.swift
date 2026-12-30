import Foundation

/// An adapter's mark: the `d` of one SVG path, filled, on a 24×24 grid.
///
/// A path and not an SVG file, because it comes in pull requests and is put into the web page as it is:
/// path data has no scripts, no links and no colours of its own, so there is nothing in it to review
/// but how it looks, and it takes the card's colour like the built-in marks.
public enum AgentIcon {
    public static let grid = 24.0
    /// It travels in every `/state` that has such a card on it, to phones on slow links too, and is
    /// drawn 13 points wide.
    static let maxLength = 2048

    /// What is wrong with it, or nil. Read all the way through, though the drawing is done by AppKit and
    /// the browser: both stop at the first thing they cannot read, and neither says so.
    public static func problem(with d: String) -> String? {
        guard d.utf8.count <= maxLength else { return "is over \(maxLength) characters; simplify it, it is drawn 13 points wide" }
        var scan = Scanner(d)
        guard let ends = scan.run() else {
            return "is not SVG path data: cannot read it at character \(scan.at + 1)\(scan.near)"
        }
        // Drawn on another grid — 512 is as common as 24 — it would be a corner of itself, or a speck.
        let slack = 1.0
        if ends.min < -slack || ends.max > grid + slack {
            return "reaches from \(tidy(ends.min)) to \(tidy(ends.max)); it must be drawn on a 24×24 grid"
        }
        if ends.max < grid * 0.75 { return "only reaches \(tidy(ends.max)) of the 24×24 grid; scale it up" }
        return nil
    }

    private static func tidy(_ v: Double) -> String { String(format: "%g", (v * 10).rounded() / 10) }

    /// Walks the path, following where each command ends. Control points are not looked at: they may lie
    /// well outside a curve that does not.
    private struct Scanner {
        let s: [UInt8]
        var at = 0

        init(_ d: String) { s = Array(d.utf8) }

        var near: String {
            guard at < s.count else { return "" }
            return " (\"\(String(decoding: s[at...].prefix(12), as: UTF8.self))\")"
        }

        /// How many numbers each command takes, and `a`'s two flags, which may be written with nothing
        /// between them and the number after (`a1 1 0 01.5.5`).
        private static let arity: [UInt8: Int] = [
            UInt8(ascii: "m"): 2, UInt8(ascii: "l"): 2, UInt8(ascii: "h"): 1, UInt8(ascii: "v"): 1, UInt8(ascii: "c"): 6,
            UInt8(ascii: "s"): 4, UInt8(ascii: "q"): 4, UInt8(ascii: "t"): 2, UInt8(ascii: "a"): 7, UInt8(ascii: "z"): 0,
        ]

        mutating func run() -> (min: Double, max: Double)? {
            var x = 0.0, y = 0.0, startX = 0.0, startY = 0.0
            var lo = Double.infinity, hi = -Double.infinity
            var first = true
            skip(commas: false)
            guard at < s.count else { return nil }
            while at < s.count {
                let command = s[at], lower = command | 0x20, relative = command == lower
                guard let n = Self.arity[lower], !first || lower == UInt8(ascii: "m") else { return nil }
                first = false
                at += 1
                skip(commas: false)
                if n == 0 { x = startX; y = startY; continue }
                var opening = true
                repeat {
                    var v: [Double] = []
                    while v.count < n {
                        let flag = lower == UInt8(ascii: "a") && (v.count == 3 || v.count == 4)
                        guard let value = flag ? self.flag() : number() else { return nil }
                        v.append(value)
                        skip(commas: true)
                    }
                    switch lower {
                    case UInt8(ascii: "h"): x = v[0] + (relative ? x : 0)
                    case UInt8(ascii: "v"): y = v[0] + (relative ? y : 0)
                    default:
                        x = v[n - 2] + (relative ? x : 0)
                        y = v[n - 1] + (relative ? y : 0)
                    }
                    if lower == UInt8(ascii: "m"), opening { startX = x; startY = y }
                    opening = false
                    lo = Swift.min(lo, x, y); hi = Swift.max(hi, x, y)
                } while at < s.count && Self.arity[s[at] | 0x20] == nil
            }
            return (lo, hi)
        }

        private mutating func skip(commas: Bool) {
            while at < s.count, [0x20, 0x09, 0x0A, 0x0D].contains(s[at]) || (commas && s[at] == UInt8(ascii: ",")) { at += 1 }
        }

        private mutating func flag() -> Double? {
            guard at < s.count, s[at] == UInt8(ascii: "0") || s[at] == UInt8(ascii: "1") else { return nil }
            at += 1
            return Double(s[at - 1] - UInt8(ascii: "0"))
        }

        private mutating func number() -> Double? {
            var i = at, digits = 0
            func isDigit(_ i: Int) -> Bool { i < s.count && (0x30...0x39).contains(s[i]) }
            func isSign(_ i: Int) -> Bool { i < s.count && (s[i] == UInt8(ascii: "-") || s[i] == UInt8(ascii: "+")) }
            if isSign(i) { i += 1 }
            while isDigit(i) { i += 1; digits += 1 }
            if i < s.count, s[i] == UInt8(ascii: ".") {
                i += 1
                while isDigit(i) { i += 1; digits += 1 }
            }
            guard digits > 0 else { return nil }
            if i < s.count, s[i] | 0x20 == UInt8(ascii: "e") {
                let e = isSign(i + 1) ? i + 2 : i + 1
                if isDigit(e) { i = e; while isDigit(i) { i += 1 } }
            }
            guard let value = Double(String(decoding: s[at..<i], as: UTF8.self)), value.isFinite else { return nil }
            at = i
            return value
        }
    }
}
