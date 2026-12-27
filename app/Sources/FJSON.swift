import Foundation

/// Order-preserving JSON value that re-serializes exactly like cbang's JSON::Value::toString()
/// (used by fah-client-bastet). Folding@home signatures are computed over that text, so key
/// order and number formatting must survive a parse/serialize round trip.
indirect enum FJSON {
    case null
    case bool(Bool)
    case int(String)        // integer, kept as its original digits
    case double(Double)
    case string(String)
    case list([FJSON])
    case dict([(String, FJSON)])

    // MARK: access
    subscript(key: String) -> FJSON? {
        if case .dict(let kv) = self { return kv.first { $0.0 == key }?.1 }
        return nil
    }
    func path(_ p: String) -> FJSON? {
        var v: FJSON? = self
        for k in p.split(separator: ".") { v = v?[String(k)] }
        return v
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int? {
        switch self { case .int(let s): return Int(s); case .double(let d): return Int(d); default: return nil }
    }
    var list: [FJSON]? { if case .list(let l) = self { return l }; return nil }

    mutating func set(_ key: String, _ value: FJSON) {
        guard case .dict(var kv) = self else { return }
        if let i = kv.firstIndex(where: { $0.0 == key }) { kv[i].1 = value } else { kv.append((key, value)) }
        self = .dict(kv)
    }
    mutating func remove(_ key: String) {
        guard case .dict(var kv) = self else { return }
        kv.removeAll { $0.0 == key }
        self = .dict(kv)
    }

    static func i(_ v: Int) -> FJSON { .int(String(v)) }
    static func u(_ v: UInt64) -> FJSON { .int(String(v)) }

    // MARK: serialize (cbang Writer: 2-space indent; containers without nested containers are "simple" and inline)
    var isContainer: Bool { switch self { case .list, .dict: return true; default: return false } }
    var isSimple: Bool {
        switch self {
        case .list(let l): return !l.contains { $0.isContainer }
        case .dict(let kv): return !kv.contains { $0.1.isContainer }
        default: return true
        }
    }

    func toString(compact: Bool = false) -> String {
        var out = ""
        write(&out, depth: 0, compact: compact)
        return out
    }

    private func write(_ o: inout String, depth: Int, compact: Bool) {
        switch self {
        case .null: o += "null"
        case .bool(let b): o += b ? "true" : "false"
        case .int(let s): o += s
        case .double(let d): o += FJSON.formatDouble(d)
        case .string(let s): o += "\""; o += FJSON.escape(s); o += "\""
        case .list(let l):
            let simple = isSimple
            o += "["
            for (n, v) in l.enumerated() {
                if n > 0 { o += ","; if simple && !compact { o += " " } }
                if !compact && !simple { o += "\n"; o += String(repeating: " ", count: (depth + 1) * 2) }
                v.write(&o, depth: depth + 1, compact: compact)
            }
            if !(compact || simple) && !l.isEmpty { o += "\n"; o += String(repeating: " ", count: depth * 2) }
            o += "]"
        case .dict(let kv):
            let simple = isSimple
            o += "{"
            for (n, (k, v)) in kv.enumerated() {
                if n > 0 { o += ","; if simple && !compact { o += " " } }
                if !simple && !compact { o += "\n"; o += String(repeating: " ", count: (depth + 1) * 2) }
                o += "\""; o += FJSON.escape(k); o += "\":"
                if !compact { o += " " }
                v.write(&o, depth: depth + 1, compact: compact)
            }
            if !(simple || compact) && !kv.isEmpty { o += "\n"; o += String(repeating: " ", count: depth * 2) }
            o += "}"
        }
    }

    /// cb::String::toString(double, 6): "%.6f" (or "%.6e" beyond 1e20), trailing zeros chopped
    static func formatDouble(_ x: Double) -> String {
        if x.isNaN { return "\"NaN\"" }
        if x.isInfinite { return x > 0 ? "\"Infinity\"" : "\"-Infinity\"" }
        let big = x < -1e20 || 1e20 < x
        var s = String(format: big ? "%.6e" : "%.6f", x)
        var chop = 0
        for c in s.reversed() {
            if c == "0" || c == "." { chop += 1; if c == "." { break } } else { break }
        }
        if chop > 0 { s.removeLast(chop) }
        return s == "-0" ? "0" : s
    }

    static func escape(_ s: String) -> String {
        if !s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value > 0x7e || $0 == "\"" || $0 == "\\" }) { return s }
        var r = ""
        for u in s.unicodeScalars {
            switch u {
            case "\\": r += "\\\\"
            case "\"": r += "\\\""
            case "\u{08}": r += "\\b"
            case "\u{0C}": r += "\\f"
            case "\n": r += "\\n"
            case "\r": r += "\\r"
            case "\t": r += "\\t"
            default:
                if u.value < 0x20 { r += String(format: "\\u%04x", u.value) }
                else if u.value <= 0x7e { r.unicodeScalars.append(u) }
                else if u.value <= 0xffff { r += String(format: "\\u%04x", u.value) }
                else {
                    let v = u.value - 0x10000
                    r += String(format: "\\u%04x\\u%04x", 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff))
                }
            }
        }
        return r
    }

    // MARK: parse
    static func parse(_ data: Data) throws -> FJSON {
        var p = Parser(bytes: [UInt8](data))
        let v = try p.value()
        p.ws()
        if p.i != p.bytes.count { throw p.err("trailing data") }
        return v
    }

    struct Parser {
        let bytes: [UInt8]
        var i = 0
        init(bytes: [UInt8]) { self.bytes = bytes }
        func err(_ m: String) -> NSError { NSError(domain: "FJSON", code: 1, userInfo: [NSLocalizedDescriptionKey: "JSON \(m) at \(i)"]) }
        mutating func ws() { while i < bytes.count, [0x20, 0x0a, 0x0d, 0x09].contains(bytes[i]) { i += 1 } }
        mutating func value() throws -> FJSON {
            ws()
            guard i < bytes.count else { throw err("unexpected end") }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1; var kv: [(String, FJSON)] = []
                ws(); if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .dict(kv) }
                while true {
                    ws(); let k = try str(); ws()
                    guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw err("expected :") }
                    i += 1
                    kv.append((k, try value())); ws()
                    guard i < bytes.count else { throw err("unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "}") { i += 1; return .dict(kv) }
                    throw err("expected , or }")
                }
            case UInt8(ascii: "["):
                i += 1; var l: [FJSON] = []
                ws(); if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .list(l) }
                while true {
                    l.append(try value()); ws()
                    guard i < bytes.count else { throw err("unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "]") { i += 1; return .list(l) }
                    throw err("expected , or ]")
                }
            case UInt8(ascii: "\""): return .string(try str())
            case UInt8(ascii: "t"): try lit("true"); return .bool(true)
            case UInt8(ascii: "f"): try lit("false"); return .bool(false)
            case UInt8(ascii: "n"): try lit("null"); return .null
            default: return try num()
            }
        }
        mutating func lit(_ s: String) throws {
            let b = Array(s.utf8)
            guard i + b.count <= bytes.count, Array(bytes[i..<i + b.count]) == b else { throw err("bad literal") }
            i += b.count
        }
        mutating func num() throws -> FJSON {
            let start = i; var decimal = false
            if i < bytes.count, bytes[i] == UInt8(ascii: "-") { i += 1 }
            while i < bytes.count {
                let c = bytes[i]
                if c >= 0x30 && c <= 0x39 { i += 1 }
                else if c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") || c == UInt8(ascii: "+") || c == UInt8(ascii: "-") { decimal = true; i += 1 }
                else { break }
            }
            let s = String(decoding: bytes[start..<i], as: UTF8.self)
            if s.isEmpty { throw err("bad value") }
            if !decimal, Int64(s) != nil || UInt64(s) != nil { return .int(s) }
            guard let d = Double(s) else { throw err("bad number \(s)") }
            return .double(d)
        }
        mutating func str() throws -> String {
            guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw err("expected string") }
            i += 1
            var out = [UInt8]()
            while i < bytes.count {
                let c = bytes[i]; i += 1
                if c == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                if c != UInt8(ascii: "\\") { out.append(c); continue }
                guard i < bytes.count else { break }
                let e = bytes[i]; i += 1
                switch e {
                case UInt8(ascii: "n"): out.append(0x0a)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "r"): out.append(0x0d)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0c)
                case UInt8(ascii: "u"):
                    guard i + 4 <= bytes.count, var v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else { throw err("bad \\u") }
                    i += 4
                    if v >= 0xd800 && v < 0xdc00, i + 6 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u"),
                       let lo = UInt32(String(decoding: bytes[i + 2..<i + 6], as: UTF8.self), radix: 16) {
                        i += 6; v = 0x10000 + ((v - 0xd800) << 10) + (lo - 0xdc00)
                    }
                    out.append(contentsOf: Array(String(UnicodeScalar(v).map { Character($0) } ?? "?").utf8))
                default: out.append(e)
                }
            }
            throw err("unterminated string")
        }
    }
}
