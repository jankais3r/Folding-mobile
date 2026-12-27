import Foundation

/// The little HTML in the projects' descriptions as text: paragraphs, lists, links, bold and italic
enum HTML {
    static func text(_ html: String) -> AttributedString {
        var out = AttributedString()
        var breaks = 0, space = false        // to come before the next text
        var bold = 0, italic = 0, link: URL?, hidden: String?
        var rest = Substring(html)

        func add(_ s: String) {
            guard !s.isEmpty else { return }
            if !out.characters.isEmpty && breaks > 0 { out += AttributedString(String(repeating: "\n", count: min(breaks, 2))) }
            else if space && !out.characters.isEmpty { out += AttributedString(" ") }
            (breaks, space) = (0, false)
            var a = AttributedString(s)
            if bold > 0 || italic > 0 { a.inlinePresentationIntent = (bold > 0 ? InlinePresentationIntent.stronglyEmphasized : []).union(italic > 0 ? .emphasized : []) }
            if let link { a.link = link }
            out += a
        }

        while !rest.isEmpty {
            if rest.hasPrefix("<!--") {
                rest = rest.range(of: "-->").map { rest[$0.upperBound...] } ?? ""
            } else if rest.first == "<", let c = rest.dropFirst().first, c.isLetter || c == "/" || c == "!", let end = rest.firstIndex(of: ">") {
                let tag = rest[rest.index(after: rest.startIndex)..<end]
                rest = rest[rest.index(after: end)...]
                let closes = tag.hasPrefix("/")
                let name = tag.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased()
                if let h = hidden { if closes && name == h { hidden = nil }; continue }
                switch name {
                case "br": breaks += 1
                case "li": breaks = max(breaks, 1); if !closes { add("•"); space = true }
                case "p", "div", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "table", "blockquote": breaks = max(breaks, 2)
                case "tr": breaks = max(breaks, 1)
                case "td", "th": space = true
                case "b", "strong": bold = max(0, bold + (closes ? -1 : 1))
                case "i", "em": italic = max(0, italic + (closes ? -1 : 1))
                case "a": link = closes ? nil : address(tag)
                case "script", "style": if !closes { hidden = name }
                default: break
                }
            } else {
                let next = rest.dropFirst().firstIndex(of: "<") ?? rest.endIndex, piece = rest[..<next]
                rest = rest[next...]
                if hidden != nil { continue }
                let s = decoded(piece)
                let words = s.split(whereSeparator: \.isWhitespace)
                if s.first?.isWhitespace == true { space = true }
                add(words.joined(separator: " "))
                if s.last?.isWhitespace == true { space = true }
            }
        }
        return out
    }

    private static func address(_ tag: Substring) -> URL? {
        guard let r = tag.range(of: #"href\s*=\s*("[^"]*"|'[^']*'|[^\s"'>]+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let value = tag[r].drop { $0 != "=" }.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n\t"))
        guard let u = URL(string: decoded(value[...])), ["https", "http"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }

    private static let entities: [Substring: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "hellip": "…", "deg": "°", "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "Delta": "Δ", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "micro": "µ", "omega": "ω", "Aring": "Å", "aring": "å", "auml": "ä", "ouml": "ö", "uuml": "ü", "eacute": "é",
        "egrave": "è", "iuml": "ï", "times": "×", "middot": "·", "bull": "•", "plusmn": "±", "le": "≤", "ge": "≥", "rarr": "→", "reg": "®",
        "trade": "™", "copy": "©", "shy": "", "zwnj": "", "thinsp": " ", "ensp": " ", "emsp": " "]

    private static func decoded(_ s: Substring) -> String {
        var out = "", rest = s
        while let i = rest.firstIndex(of: "&") {
            out += rest[..<i]
            rest = rest[rest.index(after: i)...]
            guard let end = rest.prefix(12).firstIndex(of: ";") else { out += "&"; continue }
            let name = rest[..<end]
            var text = entities[name]
            if name.hasPrefix("#") {
                let hex = name.dropFirst().first.map { "xX".contains($0) } == true
                text = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            }
            if let text { out += text; rest = rest[rest.index(after: end)...] } else { out += "&" }
        }
        return out + rest
    }
}
