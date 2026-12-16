import SwiftUI

// MARK: - Block markdown
// SwiftUI's AttributedString markdown only does inline syntax, so blocks (headings, lists, fences,
// quotes, tables, rules) are split here and each block's text goes through the inline parser.

enum MDBlock: Hashable {
    case heading(Int, String)
    case paragraph(String)
    case bullet([(indent: Int, marker: String, text: String)])
    case code(lang: String?, text: String)
    case quote(String)
    case table([[String]])
    case rule

    static func == (a: MDBlock, b: MDBlock) -> Bool { a.hashKey == b.hashKey }
    func hash(into h: inout Hasher) { h.combine(hashKey) }
    private var hashKey: String {
        switch self {
        case .heading(let l, let t): "h\(l)\(t)"
        case .paragraph(let t): "p\(t)"
        case .bullet(let items): "b" + items.map { "\($0.indent)\($0.marker)\($0.text)" }.joined(separator: "\u{1}")
        case .code(let l, let t): "c\(l ?? "")\(t)"
        case .quote(let t): "q\(t)"
        case .table(let r): "t" + r.map { $0.joined(separator: "\u{2}") }.joined(separator: "\u{1}")
        case .rule: "r"
        }
    }

    static func parse(_ src: String) -> [MDBlock] {
        var out: [MDBlock] = []
        let lines = src.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var para: [String] = []
        func flush() {
            let t = para.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(.paragraph(t)) }
            para = []
        }
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { body.append(lines[i]); i += 1 }
                out.append(.code(lang: lang.isEmpty ? nil : lang, text: body.joined(separator: "\n")))
                i += 1; continue
            }
            if trimmed.isEmpty { flush(); i += 1; continue }
            if let h = heading(trimmed) { flush(); out.append(h); i += 1; continue }
            if trimmed == "---" || trimmed == "***" || trimmed == "___" { flush(); out.append(.rule); i += 1; continue }
            if trimmed.hasPrefix(">") {
                flush()
                var q: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    q.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces)); i += 1
                }
                out.append(.quote(q.joined(separator: "\n"))); continue
            }
            if trimmed.hasPrefix("|"), i + 1 < lines.count, lines[i + 1].contains("---") {
                flush()
                var rows: [[String]] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    let cells = row.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { rows.append(cells) }
                    i += 1
                }
                out.append(.table(rows)); continue
            }
            if listItem(line) != nil {
                flush()
                var items: [(Int, String, String)] = []
                while i < lines.count {
                    if let it = listItem(lines[i]) { items.append(it); i += 1 }
                    else if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty, lines[i].hasPrefix("  "), !items.isEmpty {
                        items[items.count - 1].2 += " " + lines[i].trimmingCharacters(in: .whitespaces); i += 1
                    } else { break }
                }
                out.append(.bullet(items.map { (indent: $0.0, marker: $0.1, text: $0.2) })); continue
            }
            para.append(line)
            i += 1
        }
        flush()
        return out
    }

    private static func heading(_ t: String) -> MDBlock? {
        var level = 0
        for c in t { if c == "#" { level += 1 } else { break } }
        guard (1...6).contains(level), t.dropFirst(level).first == " " else { return nil }
        return .heading(level, String(t.dropFirst(level + 1)))
    }

    private static func listItem(_ line: String) -> (Int, String, String)? {
        let indent = line.prefix { $0 == " " }.count / 2
        let t = line.trimmingCharacters(in: .whitespaces)
        for m in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where t.hasPrefix(m) {
            let marker = m == "- [ ] " ? "☐" : m == "- [x] " ? "☑" : "•"
            return (indent, marker, String(t.dropFirst(m.count)))
        }
        if let dot = t.firstIndex(of: "."), t[..<dot].allSatisfy(\.isNumber), !t[..<dot].isEmpty, t[t.index(after: dot)...].hasPrefix(" ") {
            return (indent, String(t[...dot]), String(t[t.index(dot, offsetBy: 2)...]))
        }
        return nil
    }
}

func inlineMarkdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}

struct MarkdownView: View {
    let text: String
    @Environment(\.palette) private var p

    var body: some View {
        let blocks = MDBlock.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in block(b) }
        }
        .textSelection(.enabled)
        .tint(p.accentText)
    }

    private func previewKind(_ lang: String?) -> PreviewBlock.Kind? {
        switch lang {
        case "image-preview": .image
        case "pdf-preview": .pdf
        case "markdown-preview": .markdown
        case "html-preview": .html
        default: nil
        }
    }

    @ViewBuilder private func block(_ b: MDBlock) -> some View {
        switch b {
        case .heading(let level, let t):
            Text(inlineMarkdown(t))
                .font(.system(size: ts(level == 1 ? 20 : level == 2 ? 17.5 : 15.5), weight: .semibold))
                .foregroundStyle(p.text)
                .padding(.top, 4)
        case .paragraph(let t):
            Text(inlineMarkdown(t)).font(Fonts.body).foregroundStyle(p.text).lineSpacing(3)
        case .bullet(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(it.marker).foregroundStyle(p.textTertiary).frame(minWidth: 12, alignment: .trailing)
                        Text(inlineMarkdown(it.text)).foregroundStyle(p.text).lineSpacing(3)
                    }
                    .font(Fonts.body)
                    .padding(.leading, CGFloat(it.indent) * 18)
                }
            }
        case .code(let lang, let t) where previewKind(lang) != nil && PreviewSpec(t) != nil:
            PreviewBlock(kind: previewKind(lang)!, spec: PreviewSpec(t)!)
        case .code(_, let t):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(t).font(Fonts.mono).foregroundStyle(p.text).padding(12)
            }
            .background(p.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(p.borderSubtle, lineWidth: 1))
        case .quote(let t):
            HStack(spacing: 10) {
                Rectangle().fill(p.borderStrong).frame(width: 3)
                Text(inlineMarkdown(t)).font(Fonts.body).foregroundStyle(p.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(inlineMarkdown(cell))
                                    .font(.system(size: ts(13.5), weight: r == 0 ? .semibold : .regular))
                                    .foregroundStyle(p.text)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .frame(maxWidth: 280, alignment: .leading)
                            }
                        }
                        .background(r == 0 ? p.sunken : .clear)
                        if r < rows.count - 1 { Divider().overlay(p.borderSubtle) }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(p.border, lineWidth: 1))
        case .rule:
            Divider().overlay(p.border)
        }
    }
}
