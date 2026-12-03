import SwiftUI

indirect enum MathNode: Equatable {
    case text(String, italic: Bool)
    case number(String)
    case op(String)
    case row([MathNode])
    case fraction(MathNode, MathNode)
    case sqrt(index: MathNode?, body: MathNode)
    case script(base: MathNode, sup: MathNode?, sub: MathNode?)
    case bigOp(symbol: String, lower: MathNode?, upper: MathNode?)
    case accent(kind: String, body: MathNode)
    case styled(style: String, body: MathNode)
    case delimited(left: String, right: String, body: MathNode)
    case matrix(rows: [[MathNode]], style: String)
}

enum MathParser {
    private static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ",
        "varepsilon": "ε", "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ",
        "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν",
        "xi": "ξ", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ",
        "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ",
        "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ",
        "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "pm": "±", "mp": "∓", "times": "×", "div": "÷", "cdot": "·", "ast": "∗",
        "star": "⋆", "circ": "∘", "bullet": "•", "oplus": "⊕", "otimes": "⊗",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "ne": "≠", "neq": "≠",
        "approx": "≈", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝",
        "ll": "≪", "gg": "≫", "infty": "∞", "partial": "∂", "nabla": "∇",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔", "iff": "⟺",
        "implies": "⟹", "mapsto": "↦", "forall": "∀", "exists": "∃", "nexists": "∄",
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆",
        "supset": "⊃", "supseteq": "⊇", "cup": "∪", "cap": "∩", "emptyset": "∅",
        "varnothing": "∅", "land": "∧", "lor": "∨", "neg": "¬", "lnot": "¬",
        "therefore": "∴", "because": "∵", "dots": "…", "ldots": "…", "cdots": "⋯",
        "vdots": "⋮", "ddots": "⋱", "angle": "∠", "perp": "⊥", "parallel": "∥",
        "degree": "°", "prime": "′", "ell": "ℓ", "hbar": "ℏ", "Re": "ℜ", "Im": "ℑ",
        "aleph": "ℵ", "quad": "  ", "qquad": "    ", ",": " ", ";": " ", ":": " ", "!": "",
        "%": "%", "{": "{", "}": "}", "&": "&", "#": "#", "_": "_", "$": "$",
    ]

    private static let bigOps: [String: String] = [
        "sum": "∑", "prod": "∏", "coprod": "∐",
        "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
        "bigcup": "⋃", "bigcap": "⋂", "bigoplus": "⨁", "bigotimes": "⨂",
    ]

    private static let functions: Set<String> = [
        "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan",
        "sinh", "cosh", "tanh", "log", "ln", "lg", "exp", "lim", "limsup", "liminf",
        "max", "min", "sup", "inf", "det", "dim", "gcd", "arg", "mod", "bmod", "pmod",
        "ker", "deg", "hom", "Pr",
    ]

    static func parse(_ source: String) -> MathNode {
        var scanner = Scanner(source)
        return scanner.parseSequence(stopAt: nil)
    }

    private struct Scanner {
        let chars: [Character]
        var index: Int = 0

        init(_ source: String) {
            self.chars = Array(source.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var isAtEnd: Bool { index >= chars.count }
        var current: Character? { isAtEnd ? nil : chars[index] }

        mutating func skipSpaces() {
            while let c = current, c.isWhitespace { index += 1 }
        }

        mutating func startsWith(_ s: String) -> Bool {
            let arr = Array(s)
            guard index + arr.count <= chars.count else { return false }
            return Array(chars[index..<(index + arr.count)]) == arr
        }

        mutating func parseSequence(stopAt: String?) -> MathNode {
            var nodes: [MathNode] = []
            while !isAtEnd {
                if let stopAt, startsWith(stopAt) {
                    break
                }
                if stopAt == "}", current == "}" {
                    break
                }
                if stopAt == "]", current == "]" {
                    break
                }
                if current == "{" {
                    nodes.append(parseBracedGroup())
                    continue
                }
                if current == "}" {
                    index += 1
                    continue
                }
                nodes.append(parseScriptable())
            }
            return nodes.count == 1 ? nodes[0] : .row(nodes)
        }

        mutating func parseBracedGroup() -> MathNode {
            skipSpaces()
            guard current == "{" else { return parseAtom() }
            index += 1
            let inner = parseSequence(stopAt: "}")
            if current == "}" { index += 1 }
            return inner
        }

        mutating func parseBracketArg() -> MathNode? {
            skipSpaces()
            guard current == "[" else { return nil }
            index += 1
            let inner = parseSequence(stopAt: "]")
            if current == "]" { index += 1 }
            return inner
        }

        mutating func parseScriptable() -> MathNode {
            var base = parseAtom()
            var sup: MathNode?
            var sub: MathNode?
            while true {
                skipSpaces()
                if current == "^", sup == nil {
                    index += 1
                    sup = parseBracedGroup()
                } else if current == "_", sub == nil {
                    index += 1
                    sub = parseBracedGroup()
                } else {
                    break
                }
            }
            if sup != nil || sub != nil {
                if case .op(let sym) = base, bigOps.values.contains(sym) {
                    return .bigOp(symbol: sym, lower: sub, upper: sup)
                }
                if case .text(let fn, false) = base, fn == "lim" {
                    return .bigOp(symbol: "lim", lower: sub, upper: sup)
                }
                base = .script(base: base, sup: sup, sub: sub)
            }
            return base
        }

        mutating func parseAtom() -> MathNode {
            skipSpaces()
            guard let ch = current else { return .text("", italic: false) }
            if ch == "{" {
                return parseBracedGroup()
            }
            if ch == "\\" {
                return parseCommand()
            }
            if ch.isNumber {
                var num = ""
                while let c = current, c.isNumber || c == "." {
                    num.append(c)
                    index += 1
                }
                return .number(num)
            }
            if ch.isLetter {
                index += 1
                return .text(String(ch), italic: true)
            }
            index += 1
            if "+-=<>*/|!,:;()[]".contains(ch) {
                return .op(String(ch))
            }
            return .text(String(ch), italic: false)
        }

        mutating func parseRawBracedText() -> String {
            skipSpaces()
            guard current == "{" else { return "" }
            index += 1
            var out = ""
            var depth = 1
            while let c = current {
                index += 1
                if c == "{" { depth += 1 }
                else if c == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                out.append(c)
            }
            return out
        }

        mutating func parseCommand() -> MathNode {
            index += 1 // skip '\'
            guard let first = current else { return .text("\\", italic: false) }
            if !first.isLetter {
                index += 1
                if first == "\\" { return .text("\n", italic: false) }
                if first == "(" || first == "[" { return .op(String(first)) }
                if first == ")" || first == "]" { return .op(String(first)) }
                return .op(symbols[String(first)] ?? String(first))
            }
            var cmd = ""
            while let c = current, c.isLetter {
                cmd.append(c)
                index += 1
            }
            switch cmd {
            case "frac", "dfrac", "tfrac":
                let num = parseBracedGroup()
                let den = parseBracedGroup()
                return .fraction(num, den)
            case "sqrt":
                let idx = parseBracketArg()
                let body = parseBracedGroup()
                return .sqrt(index: idx, body: body)
            case "left":
                skipSpaces()
                let leftDelim = readDelimiter()
                let body = parseSequence(stopAt: "\\right")
                var rightDelim = ""
                if startsWith("\\right") {
                    index += 6
                    skipSpaces()
                    rightDelim = readDelimiter()
                }
                return .delimited(left: leftDelim, right: rightDelim, body: body)
            case "begin":
                let env = parseRawBracedText()
                return parseEnvironment(env)
            case "vec", "hat", "bar", "tilde", "overline", "underline":
                return .accent(kind: cmd, body: parseBracedGroup())
            case "text", "textrm":
                return .text(parseRawBracedText(), italic: false)
            case "mathrm", "mathbf", "boldsymbol", "mathbb", "mathcal", "mathsf", "mathtt":
                return .styled(style: cmd, body: parseBracedGroup())
            default:
                if let big = bigOps[cmd] {
                    return .op(big)
                }
                if functions.contains(cmd) {
                    return .text(cmd, italic: false)
                }
                if let sym = symbols[cmd] {
                    return .op(sym)
                }
                return .text(cmd, italic: false)
            }
        }

        mutating func readDelimiter() -> String {
            guard let c = current else { return "" }
            if c == "." { index += 1; return "" }
            if c == "\\" {
                index += 1
                if let next = current {
                    index += 1
                    if next == "{" { return "{" }
                    if next == "}" { return "}" }
                    return String(next)
                }
                return ""
            }
            index += 1
            return String(c)
        }

        mutating func parseEnvironment(_ env: String) -> MathNode {
            let endTag = "\\end{\(env)}"
            var raw = ""
            while !isAtEnd && !startsWith(endTag) {
                raw.append(chars[index])
                index += 1
            }
            if startsWith(endTag) {
                index += endTag.count
            }
            let rowStrings = raw.components(separatedBy: "\\\\")
            let rows: [[MathNode]] = rowStrings.compactMap { rowStr in
                let trimmed = rowStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return nil }
                return trimmed.components(separatedBy: "&").map { MathParser.parse($0) }
            }
            return .matrix(rows: rows, style: env)
        }
    }
}

struct MathFormulaView: View {
    let latex: String
    var displayMode: Bool = false
    var fontSize: CGFloat = 16

    var body: some View {
        let ast = MathParser.parse(latex)
        Group {
            if displayMode {
                ScrollView(.horizontal, showsIndicators: false) {
                    MathNodeView(node: ast, fontSize: fontSize + 1, displayMode: true)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            } else {
                MathNodeView(node: ast, fontSize: fontSize, displayMode: false)
            }
        }
        .contextMenu {
            Button {
                ChatClipboard.copy(latex)
            } label: {
                Label("复制 LaTeX 公式", systemImage: "doc.on.document")
            }
        }
    }
}

private struct MathNodeView: View {
    let node: MathNode
    let fontSize: CGFloat
    let displayMode: Bool

    var body: some View {
        switch node {
        case .text(let str, let italic):
            Text(verbatim: str)
                .font(.system(size: fontSize, design: .serif))
                .italic(italic)
        case .number(let num):
            Text(verbatim: num)
                .font(.system(size: fontSize, design: .serif))
        case .op(let sym):
            Text(verbatim: "=\u{2260}\u{2264}\u{2265}\u{2248}\u{2261}+-×÷→⇒⇔∈⊂".contains(sym) ? " \(sym) " : sym)
                .font(.system(size: fontSize, design: .serif))
        case .row(let items):
            HStack(alignment: .center, spacing: 1.5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, child in
                    MathNodeView(node: child, fontSize: fontSize, displayMode: displayMode)
                }
            }
        case .fraction(let num, let den):
            VStack(spacing: 2) {
                MathNodeView(node: num, fontSize: max(11, fontSize * 0.84), displayMode: false)
                Rectangle()
                    .frame(height: 1)
                    .foregroundStyle(.primary.opacity(0.85))
                MathNodeView(node: den, fontSize: max(11, fontSize * 0.84), displayMode: false)
            }
            .fixedSize()
        case .sqrt(let idx, let body):
            HStack(alignment: .center, spacing: 1) {
                if let idx {
                    MathNodeView(node: idx, fontSize: max(9, fontSize * 0.58), displayMode: false)
                        .offset(y: -fontSize * 0.28)
                }
                Text(verbatim: "√")
                    .font(.system(size: fontSize * 1.18, weight: .light, design: .serif))
                VStack(spacing: 1) {
                    Rectangle()
                        .frame(height: 1)
                        .foregroundStyle(.primary.opacity(0.85))
                    MathNodeView(node: body, fontSize: fontSize, displayMode: false)
                        .padding(.horizontal, 2)
                }
                .fixedSize()
            }
        case .script(let base, let sup, let sub):
            HStack(alignment: .center, spacing: 1) {
                MathNodeView(node: base, fontSize: fontSize, displayMode: displayMode)
                VStack(alignment: .leading, spacing: 0) {
                    if let sup {
                        MathNodeView(node: sup, fontSize: max(9, fontSize * 0.68), displayMode: false)
                            .offset(y: -fontSize * 0.18)
                    }
                    if let sub {
                        MathNodeView(node: sub, fontSize: max(9, fontSize * 0.68), displayMode: false)
                            .offset(y: fontSize * 0.16)
                    }
                }
            }
        case .bigOp(let symbol, let lower, let upper):
            if displayMode {
                VStack(spacing: 1) {
                    if let upper {
                        MathNodeView(node: upper, fontSize: max(10, fontSize * 0.66), displayMode: false)
                    }
                    Text(verbatim: symbol)
                        .font(.system(size: symbol == "lim" ? fontSize : fontSize * 1.45, design: .serif))
                    if let lower {
                        MathNodeView(node: lower, fontSize: max(10, fontSize * 0.66), displayMode: false)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 1) {
                    Text(verbatim: symbol)
                        .font(.system(size: fontSize * 1.15, design: .serif))
                    VStack(alignment: .leading, spacing: 0) {
                        if let upper {
                            MathNodeView(node: upper, fontSize: max(9, fontSize * 0.62), displayMode: false)
                        }
                        if let lower {
                            MathNodeView(node: lower, fontSize: max(9, fontSize * 0.62), displayMode: false)
                        }
                    }
                }
            }
        case .accent(let kind, let body):
            VStack(spacing: 0) {
                if kind == "underline" {
                    MathNodeView(node: body, fontSize: fontSize, displayMode: displayMode)
                    Rectangle().frame(height: 1).foregroundStyle(.primary.opacity(0.85))
                } else {
                    let mark = switch kind {
                    case "vec": "→"
                    case "hat": "ˆ"
                    case "tilde": "˜"
                    default: "¯"
                    }
                    if kind == "overline" {
                        Rectangle().frame(height: 1).foregroundStyle(.primary.opacity(0.85))
                    } else {
                        Text(verbatim: mark).font(.system(size: max(9, fontSize * 0.65)))
                    }
                    MathNodeView(node: body, fontSize: fontSize, displayMode: displayMode)
                }
            }
            .fixedSize()
        case .styled(let style, let body):
            MathNodeView(node: body, fontSize: fontSize, displayMode: displayMode)
                .fontWeight(style == "mathbf" || style == "boldsymbol" ? .bold : .regular)
        case .delimited(let left, let right, let body):
            HStack(alignment: .center, spacing: 2) {
                if !left.isEmpty {
                    Text(verbatim: left).font(.system(size: fontSize * 1.2, design: .serif))
                }
                MathNodeView(node: body, fontSize: fontSize, displayMode: displayMode)
                if !right.isEmpty {
                    Text(verbatim: right).font(.system(size: fontSize * 1.2, design: .serif))
                }
            }
        case .matrix(let rows, let style):
            let delims: (String, String) = switch style {
            case "pmatrix": ("(", ")")
            case "bmatrix": ("[", "]")
            case "vmatrix": ("|", "|")
            case "Bmatrix": ("{", "}")
            case "cases": ("{", "")
            default: ("", "")
            }
            HStack(alignment: .center, spacing: 4) {
                if !delims.0.isEmpty {
                    Text(verbatim: delims.0).font(.system(size: fontSize * CGFloat(max(1, rows.count)) * 0.9, weight: .ultraLight, design: .serif))
                }
                VStack(alignment: style == "cases" || style == "aligned" ? .leading : .center, spacing: 4) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 10) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                MathNodeView(node: cell, fontSize: max(12, fontSize * 0.92), displayMode: false)
                            }
                        }
                    }
                }
                if !delims.1.isEmpty {
                    Text(verbatim: delims.1).font(.system(size: fontSize * CGFloat(max(1, rows.count)) * 0.9, weight: .ultraLight, design: .serif))
                }
            }
        }
    }
}
