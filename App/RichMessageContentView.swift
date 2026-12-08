import SwiftUI

enum RichBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case mathBlock(String)
    case blockquote([RichBlock])
    case list(ordered: Bool, items: [RichListItem])
    case table(headers: [String], rows: [[String]])
    case thematicBreak
}

struct RichListItem: Equatable {
    let index: Int
    let checked: Bool?
    let text: String
}

enum RichInlineSegment: Equatable {
    case text(String)
    case math(String)
}

enum RichMessageParser {
    fileprivate final class CacheBox<T>: NSObject {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private static let richCheckCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 1024
        return c
    }()
    private static let blocksCache: NSCache<NSString, CacheBox<[RichBlock]>> = {
        let c = NSCache<NSString, CacheBox<[RichBlock]>>()
        c.countLimit = 256
        return c
    }()
    fileprivate static let markdownCache: NSCache<NSString, CacheBox<AttributedString>> = {
        let c = NSCache<NSString, CacheBox<AttributedString>>()
        c.countLimit = 512
        return c
    }()

    static func containsRichSyntax(_ source: String) -> Bool {
        guard !source.isEmpty else { return false }
        let key = source as NSString
        if let cached = richCheckCache.object(forKey: key) {
            return cached.boolValue
        }
        let result = computeContainsRichSyntax(source)
        richCheckCache.setObject(NSNumber(value: result), forKey: key)
        return result
    }

    private static func computeContainsRichSyntax(_ source: String) -> Bool {
        let markers = ["```", "**", "__", "~~", "$$", "\\(", "\\[", "`", "](http"]
        if markers.contains(where: { source.contains($0) }) { return true }
        if hasInlineDollarMath(source) { return true }
        var lineStart = source.startIndex
        while lineStart < source.endIndex {
            let lineEnd = source[lineStart...].firstIndex(of: "\n") ?? source.endIndex
            let line = source[lineStart..<lineEnd]
            let trimmed = line.drop(while: { $0 == " " })
            if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") ||
                trimmed.hasPrefix("#### ") || trimmed.hasPrefix("> ") ||
                trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") ||
                trimmed == "---" || trimmed == "***" || trimmed.hasPrefix("|") {
                return true
            }
            if let dot = trimmed.firstIndex(of: "."),
               dot != trimmed.startIndex,
               trimmed[..<dot].allSatisfy(\.isNumber),
               trimmed[trimmed.index(after: dot)...].hasPrefix(" ") {
                return true
            }
            if lineEnd == source.endIndex { break }
            lineStart = source.index(after: lineEnd)
        }
        return false
    }

    private static func hasInlineDollarMath(_ s: String) -> Bool {
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "$" {
                let next = s.index(after: i)
                if next < s.endIndex, s[next] != "$", !s[next].isWhitespace,
                   let close = s[next...].firstIndex(of: "$"),
                   close > next {
                    let prevBeforeClose = s.index(before: close)
                    if !s[prevBeforeClose].isWhitespace, !s[next..<close].contains("\n") {
                        return true
                    }
                }
            }
            i = s.index(after: i)
        }
        return false
    }

    static func parseBlocks(_ source: String) -> [RichBlock] {
        let key = source as NSString
        if let cached = blocksCache.object(forKey: key) {
            return cached.value
        }
        let blocks = computeParseBlocks(source)
        blocksCache.setObject(CacheBox(blocks), forKey: key)
        return blocks
    }

    private static func computeParseBlocks(_ source: String) -> [RichBlock] {
        let lines = source.components(separatedBy: "\n")
        var blocks: [RichBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block ```
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Display math block $$...$$ or \[...\]
            if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[") {
                let isBracket = trimmed.hasPrefix("\\[")
                let openToken = isBracket ? "\\[" : "$$"
                let closeToken = isBracket ? "\\]" : "$$"
                let afterOpen = String(trimmed.dropFirst(openToken.count))
                if let endRange = afterOpen.range(of: closeToken) {
                    let latex = String(afterOpen[..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !latex.isEmpty { blocks.append(.mathBlock(latex)) }
                    i += 1
                    continue
                }
                var mathLines: [String] = afterOpen.isEmpty ? [] : [afterOpen]
                i += 1
                while i < lines.count {
                    let cur = lines[i]
                    if let endRange = cur.range(of: closeToken) {
                        let tail = String(cur[..<endRange.lowerBound])
                        if !tail.isEmpty { mathLines.append(tail) }
                        i += 1
                        break
                    }
                    mathLines.append(cur)
                    i += 1
                }
                let latex = mathLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !latex.isEmpty { blocks.append(.mathBlock(latex)) }
                continue
            }

            // Thematic break
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // Heading
            if let heading = parseHeading(trimmed) {
                blocks.append(heading)
                i += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let q = lines[i].trimmingCharacters(in: .whitespaces)
                    guard q.hasPrefix(">") else { break }
                    let stripped = q.dropFirst().trimmingCharacters(in: .whitespaces)
                    quoteLines.append(stripped)
                    i += 1
                }
                blocks.append(.blockquote(parseBlocks(quoteLines.joined(separator: "\n"))))
                continue
            }

            // Table
            if trimmed.hasPrefix("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let r = lines[i].trimmingCharacters(in: .whitespaces)
                    guard r.hasPrefix("|") else { break }
                    rows.append(splitTableRow(r))
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // List (unordered or ordered)
            if let firstItem = parseListLine(trimmed) {
                var items = [firstItem.item]
                let ordered = firstItem.ordered
                i += 1
                while i < lines.count {
                    let nextTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let next = parseListLine(nextTrimmed), next.ordered == ordered else { break }
                    items.append(next.item)
                    i += 1
                }
                blocks.append(.list(ordered: ordered, items: items))
                continue
            }

            // Paragraph
            var paraLines: [String] = []
            while i < lines.count {
                let p = lines[i]
                let pt = p.trimmingCharacters(in: .whitespaces)
                if pt.isEmpty || pt.hasPrefix("```") || pt.hasPrefix("$$") || pt.hasPrefix("\\[") ||
                    pt.hasPrefix(">") || parseHeading(pt) != nil || parseListLine(pt) != nil ||
                    pt == "---" || pt == "***" {
                    break
                }
                paraLines.append(p)
                i += 1
            }
            if !paraLines.isEmpty {
                blocks.append(.paragraph(paraLines.joined(separator: "\n")))
            } else {
                i += 1
            }
        }
        return blocks
    }

    private static func parseHeading(_ line: String) -> RichBlock? {
        for level in (1...4).reversed() {
            let prefix = String(repeating: "#", count: level) + " "
            if line.hasPrefix(prefix) {
                return .heading(level: level, text: String(line.dropFirst(prefix.count)))
            }
        }
        return nil
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("|") && t.contains("---") &&
            t.allSatisfy { "|:- ".contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseListLine(_ line: String) -> (ordered: Bool, item: RichListItem)? {
        if line.hasPrefix("- [ ] ") {
            return (false, .init(index: 0, checked: false, text: String(line.dropFirst(6))))
        }
        if line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") {
            return (false, .init(index: 0, checked: true, text: String(line.dropFirst(6))))
        }
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            return (false, .init(index: 0, checked: nil, text: String(line.dropFirst(2))))
        }
        if let dot = line.firstIndex(of: "."),
           dot != line.startIndex,
           let num = Int(line[..<dot]),
           line[line.index(after: dot)...].hasPrefix(" ") {
            let rest = String(line[line.index(dot, offsetBy: 2)...])
            return (true, .init(index: num, checked: nil, text: rest))
        }
        return nil
    }

    static func splitInlineMath(_ text: String) -> [RichInlineSegment] {
        var result: [RichInlineSegment] = []
        var buffer = ""
        var i = text.startIndex
        while i < text.endIndex {
            // \( ... \)
            if text[i...].hasPrefix("\\("),
               let close = text[text.index(i, offsetBy: 2)...].range(of: "\\)") {
                if !buffer.isEmpty { result.append(.text(buffer)); buffer = "" }
                let latex = String(text[text.index(i, offsetBy: 2)..<close.lowerBound])
                result.append(.math(latex))
                i = close.upperBound
                continue
            }
            // $ ... $
            if text[i] == "$" {
                let after = text.index(after: i)
                if after < text.endIndex, text[after] != "$", !text[after].isWhitespace,
                   let close = text[after...].firstIndex(of: "$"),
                   close > after,
                   !text[text.index(before: close)].isWhitespace,
                   !text[after..<close].contains("\n") {
                    if !buffer.isEmpty { result.append(.text(buffer)); buffer = "" }
                    result.append(.math(String(text[after..<close])))
                    i = text.index(after: close)
                    continue
                }
            }
            buffer.append(text[i])
            i = text.index(after: i)
        }
        if !buffer.isEmpty { result.append(.text(buffer)) }
        return result
    }
}

struct RichMessageContentView: View {
    let source: String
    let outgoing: Bool
    var onOpenLink: ((URL) -> Void)? = nil

    var body: some View {
        if !RichMessageParser.containsRichSyntax(source) {
            let rendered = WeChatEmojiDisplay.bundled.render(source)
            if rendered == source {
                Text(verbatim: source).textSelection(.enabled)
            } else {
                Text(verbatim: rendered).textSelection(.enabled)
            }
        } else {
            let blocks = RichMessageParser.parseBlocks(source)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func blockView(_ block: RichBlock) -> AnyView {
        switch block {
        case .heading(let level, let text):
            let font: Font = switch level {
            case 1: .title3.bold()
            case 2: .headline.bold()
            case 3: .subheadline.bold()
            default: .footnote.bold()
            }
            return AnyView(inlineContent(text).font(font))

        case .paragraph(let text):
            return AnyView(inlineContent(text))

        case .codeBlock(let language, let code):
            return AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: language ?? "code")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            ChatClipboard.copy(code)
                        } label: {
                            Label("复制", systemImage: "doc.on.document")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: code)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            )

        case .mathBlock(let latex):
            return AnyView(
                MathFormulaView(latex: latex, displayMode: true)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            )

        case .blockquote(let inner):
            return AnyView(
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.teal.opacity(0.6))
                        .frame(width: 3)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(inner.enumerated()), id: \.offset) { _, child in
                            blockView(child)
                        }
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            )

        case .list(let ordered, let items):
            return AnyView(
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 6) {
                            if let checked = item.checked {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .font(.caption)
                                    .foregroundStyle(checked ? .teal : .secondary)
                                    .padding(.top, 3)
                            } else {
                                Text(verbatim: ordered ? "\(item.index)." : "•")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            inlineContent(item.text)
                        }
                    }
                }
            )

        case .table(let headers, let rows):
            return AnyView(
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                inlineContent(h)
                                    .font(.caption.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(minWidth: 72, alignment: .leading)
                                    .background(.primary.opacity(0.08))
                            }
                        }
                        ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                            Divider()
                            HStack(spacing: 0) {
                                ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                    inlineContent(cell)
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .frame(minWidth: 72, alignment: .leading)
                                        .background(rIdx.isMultiple(of: 2) ? Color.clear : .primary.opacity(0.03))
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.primary.opacity(0.14), lineWidth: 1))
                }
            )

        case .thematicBreak:
            return AnyView(Divider())
        }
    }

    @ViewBuilder
    private func inlineContent(_ raw: String) -> some View {
        let segments = RichMessageParser.splitInlineMath(raw)
        if segments.count == 1, case .text(let onlyText) = segments[0] {
            markdownText(onlyText)
        } else {
            FlowInlineLayout(spacing: 2) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    switch seg {
                    case .text(let txt):
                        markdownText(txt)
                    case .math(let latex):
                        MathFormulaView(latex: latex, displayMode: false, fontSize: 15)
                            .padding(.horizontal, 2)
                    }
                }
            }
        }
    }

    private func markdownText(_ raw: String) -> some View {
        let emojiRendered = WeChatEmojiDisplay.bundled.render(raw)
        let key = emojiRendered as NSString
        let attributed: AttributedString
        if let cached = RichMessageParser.markdownCache.object(forKey: key) {
            attributed = cached.value
        } else {
            let parsed = (try? AttributedString(
                markdown: emojiRendered,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(emojiRendered)
            RichMessageParser.markdownCache.setObject(.init(parsed), forKey: key)
            attributed = parsed
        }
        return Text(attributed)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                if let onOpenLink {
                    onOpenLink(url)
                    return .handled
                }
                return .systemAction
            })
    }
}

private struct FlowInlineLayout: Layout {
    var spacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.init(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                totalWidth = max(totalWidth, x)
                x = 0
                y += rowHeight + 4
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        totalWidth = max(totalWidth, x)
        return CGSize(width: min(totalWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        var rowItems: [(Subviews.Element, CGSize, CGFloat)] = []

        func flushRow() {
            for (subview, size, itemX) in rowItems {
                let itemY = y + (rowHeight - size.height) / 2
                subview.place(at: CGPoint(x: itemX, y: itemY), proposal: .init(size))
            }
            rowItems.removeAll(keepingCapacity: true)
        }

        for subview in subviews {
            let size = subview.sizeThatFits(.init(width: bounds.width, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX {
                flushRow()
                x = bounds.minX
                y += rowHeight + 4
                rowHeight = 0
            }
            rowItems.append((subview, size, x))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        flushRow()
    }
}
