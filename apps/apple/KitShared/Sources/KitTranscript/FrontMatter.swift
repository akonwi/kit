import Foundation

/// The YAML front matter a Markdown file opens with: a line of `---` (after
/// an optional byte order mark), up to the next line of `---` or `...`. An
/// unclosed block isn't front matter.
///
/// Its reader is bounded, not a YAML parser: top-level `key: value` pairs
/// whose values are plain or quoted scalars, flow (`[a, b]`) or block
/// (`- a`) lists of scalars, literal (`|`) or folded (`>`) block scalars, or
/// nested maps and lists of maps, which keep their lines. Comments and blank
/// lines are skipped. Anything else shows as the block's source. It follows
/// the terminal client's reader (`apps/cli/tui/markdown/front_matter.ard`),
/// and both are checked against `testdata/markdown-front-matter`.
public struct FrontMatter: Equatable, Sendable {
    /// What the front matter shows as.
    public enum Kind: Equatable, Sendable {
        /// Its properties, in order.
        case properties([Property])
        /// Nothing: it has no keys.
        case empty
        /// Its source, in a yaml code block: it isn't a map this reader
        /// understands, or is past its bounds.
        case source
    }

    /// One top-level key and its value.
    public struct Property: Equatable, Sendable {
        public let key: String
        public let value: Value

        public init(key: String, value: Value) {
            self.key = key
            self.value = value
        }
    }

    public enum Value: Equatable, Sendable {
        /// A scalar, which may hold line breaks from a literal block scalar.
        case text(String)
        /// A list of scalars.
        case list([String])
        /// A nested map or list of maps, as its YAML lines, dedented.
        case raw(String)

        /// The text the value shows: a list's items joined with commas.
        public var shown: String {
            switch self {
            case .text(let text), .raw(let text): text
            case .list(let items): items.joined(separator: ", ")
            }
        }
    }

    public let kind: Kind
    /// The 1-based line of the closing fence; the block spans lines 1
    /// through it.
    public let endLine: Int
    /// The whole block, fences included, without a byte order mark.
    public let source: String

    /// The most lines and bytes front matter may hold and still be read as
    /// properties.
    static let maxLines = 200
    static let maxBytes = 64 << 10

    /// The front matter `source` opens with, or nil.
    public static func read(_ source: String) -> FrontMatter? {
        var text = source
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        // Split on line feeds alone: Swift reads `\r\n` as one character.
        let lines = text.components(separatedBy: "\n").map { line in
            line.hasSuffix("\r") ? Bytes(line.utf8.dropLast()) : Bytes(line.utf8)
        }
        guard lines.count >= 2, fence(lines[0], closing: false),
              let end = lines.indices.dropFirst().first(where: { fence(lines[$0], closing: true) }) else { return nil }
        let block = lines[...end].map(string).joined(separator: "\n")
        let body = Array(lines[1..<end])
        guard body.count <= maxLines, block.utf8.count <= maxBytes else {
            return FrontMatter(kind: .source, endLine: end + 1, source: block)
        }
        guard let properties = readProperties(body) else {
            return FrontMatter(kind: .source, endLine: end + 1, source: block)
        }
        return FrontMatter(kind: properties.isEmpty ? .empty : .properties(properties), endLine: end + 1, source: block)
    }

    /// `source` with the lines of its front matter, which ends on 1-based
    /// line `end`, left empty, so the document after it keeps its line numbers.
    public static func blanking(_ source: String, through end: Int) -> String {
        var rest = Substring(source)
        for _ in 0..<end {
            guard let feed = rest.utf8.firstIndex(of: UInt8(ascii: "\n")) else {
                return String(repeating: "\n", count: end - 1)
            }
            rest = rest[rest.utf8.index(after: feed)...]
        }
        return String(repeating: "\n", count: end) + rest
    }
}

private typealias Bytes = [UInt8]

private let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), colon = UInt8(ascii: ":"),
            hash = UInt8(ascii: "#"), dash = UInt8(ascii: "-"), doubleQuote = UInt8(ascii: "\""),
            singleQuote = UInt8(ascii: "'"), backslash = UInt8(ascii: "\\"), openBracket = UInt8(ascii: "["),
            closeBracket = UInt8(ascii: "]"), openBrace = UInt8(ascii: "{"), closeBrace = UInt8(ascii: "}"),
            comma = UInt8(ascii: ","), pipe = UInt8(ascii: "|"), greater = UInt8(ascii: ">"),
            question = UInt8(ascii: "?"), newline = UInt8(ascii: "\n")

private func string(_ bytes: Bytes) -> String { String(decoding: bytes, as: UTF8.self) }
private func isBlank(_ byte: UInt8) -> Bool { byte == space || byte == tab }
private func trimLeft(_ bytes: Bytes) -> Bytes { Bytes(bytes.drop(while: isBlank)) }
private func trimRight(_ bytes: Bytes) -> Bytes {
    var bytes = bytes
    while let last = bytes.last, isBlank(last) { bytes.removeLast() }
    return bytes
}
private func trim(_ bytes: Bytes) -> Bytes { trimRight(trimLeft(bytes)) }
private func trimSpace(_ bytes: Bytes) -> Bytes {
    // The whitespace YAML knows: line breaks too.
    var bytes = Bytes(bytes.drop { isBlank($0) || $0 == newline || $0 == UInt8(ascii: "\r") })
    while let last = bytes.last, isBlank(last) || last == newline || last == UInt8(ascii: "\r") { bytes.removeLast() }
    return bytes
}

/// Whether line opens front matter (`---`) or, with closing, ends it
/// (`---` or `...`), with trailing spaces allowed.
private func fence(_ line: Bytes, closing: Bool) -> Bool {
    let text = string(trimRight(line))
    return text == "---" || closing && text == "..."
}

private extension FrontMatter {
    static func indentation(_ line: Bytes) -> Int { line.count - trimLeft(line).count }

    /// Whether line is blank or a comment.
    static func skipped(_ line: Bytes) -> Bool {
        let text = trimLeft(line)
        return text.isEmpty || text[0] == hash
    }

    /// Whether line is a block list item, `-` alone or before a space.
    static func listItem(_ line: Bytes) -> Bool {
        let text = trimLeft(line)
        return text == [dash] || text.count >= 2 && text[0] == dash && isBlank(text[1])
    }

    /// Whether line, once indented, is a `key:` entry.
    static func mappingLine(_ line: Bytes) -> Bool {
        let text = trimLeft(line)
        return !text.isEmpty && splitKey(text) != nil
    }

    /// Front matter's lines as top-level properties, or nil when they aren't
    /// a map this reader understands.
    static func readProperties(_ lines: [Bytes]) -> [Property]? {
        var properties: [Property] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if skipped(line) { index += 1; continue }
            guard indentation(line) == 0, let (key, rest) = splitKey(line) else { return nil }
            // The lines under the key: blank, comments, indented, or block
            // list items, which may sit at the key's own indentation.
            var next = index + 1
            while next < lines.count {
                let following = lines[next]
                if !trim(following).isEmpty && indentation(following) == 0 && !listItem(following) { break }
                next += 1
            }
            guard let property = readValue(key, rest, Array(lines[(index + 1)..<next])) else { return nil }
            properties.append(property)
            index = next
        }
        return properties
    }

    /// Key's value, from the text after its colon and the lines under it.
    static func readValue(_ key: String, _ rest: Bytes, _ under: [Bytes]) -> Property? {
        let value = withoutComment(rest)
        let under = trimBlankEnds(under)
        // A comment line under a scalar isn't part of it; under a block
        // scalar, it is.
        let folded = under.filter { trimLeft($0).first != hash }
        guard let first = value.first else { return readNested(key, under) }
        switch first {
        case pipe, greater:
            guard blockScalarHeader(value) else { return nil }
            return Property(key: key, value: .text(blockScalar(literal: first == pipe, under)))
        case openBracket:
            let text = joinFolded(value, folded)
            guard let items = flowList(text) else {
                // A flow list holding maps or lists keeps its YAML.
                guard text.last == closeBracket else { return nil }
                return Property(key: key, value: .raw(string(text)))
            }
            return Property(key: key, value: .list(items))
        case openBrace:
            return Property(key: key, value: .raw(string(joinFolded(value, folded))))
        case doubleQuote, singleQuote:
            guard let text = unquote(joinFolded(value, folded)) else { return nil }
            return Property(key: key, value: .text(text))
        default:
            if folded.contains(where: { mappingLine($0) || listItem($0) }) { return nil }
            return Property(key: key, value: .text(string(joinFolded(value, folded))))
        }
    }

    /// The value of a key with nothing after its colon: empty, a list of
    /// scalars, a nested map or list of maps, kept as its lines, or a plain
    /// scalar on the lines under it.
    static func readNested(_ key: String, _ under: [Bytes]) -> Property? {
        let content = under.filter { !skipped($0) }
        guard let first = content.first else { return Property(key: key, value: .text("")) }
        if listItem(first) {
            if let items = scalarItems(content, indent: indentation(first)) {
                return Property(key: key, value: .list(items))
            }
            return Property(key: key, value: .raw(dedented(under)))
        }
        guard indentation(first) > 0 else { return nil }
        // A nested map, or a flow map or list, keeps its YAML.
        if mappingLine(first) || [openBrace, openBracket].contains(trimLeft(first).first) {
            return Property(key: key, value: .raw(dedented(under)))
        }
        if content.contains(where: { mappingLine($0) || listItem($0) }) { return nil }
        var text = trimSpace(joinFolded([], content))
        if let opening = text.first, opening == doubleQuote || opening == singleQuote {
            guard let unquoted = unquote(text) else { return nil }
            text = Bytes(unquoted.utf8)
        }
        return Property(key: key, value: .text(string(text)))
    }

    /// Lines as a block list of scalars at indent, or nil when an item holds
    /// more than a scalar.
    static func scalarItems(_ lines: [Bytes], indent: Int) -> [String]? {
        var items: [String] = []
        for line in lines {
            guard indentation(line) == indent, listItem(line) else { return nil }
            let text = withoutComment(Bytes(trimLeft(line).dropFirst()))
            guard let first = text.first, ![openBracket, openBrace, pipe, greater, dash].contains(first),
                  !mappingLine(text) else { return nil }
            if first == doubleQuote || first == singleQuote {
                guard let unquoted = unquote(text) else { return nil }
                items.append(unquoted)
            } else {
                items.append(string(text))
            }
        }
        return items
    }

    /// A top-level line's key, unquoted, and the text after the colon that
    /// ends it.
    static func splitKey(_ line: Bytes) -> (key: String, rest: Bytes)? {
        guard let first = line.first else { return nil }
        if first == doubleQuote || first == singleQuote {
            guard let end = closingQuote(line, first), end + 1 < line.count, line[end + 1] == colon,
                  let key = unquote(Bytes(line[...end])) else { return nil }
            let rest = Bytes(line[(end + 2)...])
            guard rest.isEmpty || isBlank(rest[0]) else { return nil }
            return (key, rest)
        }
        if [dash, hash, question, openBracket, openBrace].contains(first) { return nil }
        for index in line.indices where line[index] == colon {
            if index + 1 == line.count || isBlank(line[index + 1]) {
                let key = trimRight(Bytes(line[..<index]))
                guard !key.isEmpty else { return nil }
                return (string(key), Bytes(line[(index + 1)...]))
            }
        }
        return nil
    }

    /// Text trimmed, without a comment after it: a `#` that opens it or
    /// follows a space, outside quotes.
    static func withoutComment(_ text: Bytes) -> Bytes {
        let text = trimSpace(text)
        var quote: UInt8? = nil
        var index = 0
        while index < text.count {
            let character = text[index]
            if let open = quote {
                if character == backslash && open == doubleQuote
                    || character == singleQuote && open == singleQuote && index + 1 < text.count && text[index + 1] == singleQuote {
                    index += 1
                } else if character == open {
                    quote = nil
                }
            } else if (character == doubleQuote || character == singleQuote)
                        && (index == 0 || [space, tab, openBracket, openBrace, comma].contains(text[index - 1])) {
                quote = character
            } else if character == hash && (index == 0 || isBlank(text[index - 1])) {
                return trimSpace(Bytes(text[..<index]))
            }
            index += 1
        }
        return text
    }

    /// Value and the lines under it joined as YAML folds a multi-line scalar:
    /// each line trimmed, joined by spaces, with a blank line kept as a
    /// line break.
    static func joinFolded(_ value: Bytes, _ under: [Bytes]) -> Bytes {
        var text = value
        var breaks = 0
        for line in under {
            let line = trimSpace(line)
            if line.isEmpty { breaks += 1; continue }
            text += breaks > 0 ? Bytes(repeating: newline, count: breaks) : [space]
            breaks = 0
            text += line
        }
        return text
    }

    /// Whether value is a block scalar's header: `|` or `>`, with an
    /// optional chomping indicator and indentation digit.
    static func blockScalarHeader(_ value: Bytes) -> Bool {
        value.dropFirst().allSatisfy { Bytes("+-123456789".utf8).contains($0) }
    }

    /// The lines under a literal (`|`) or folded (`>`) block scalar's
    /// header, dedented: kept as they are, or folded, with blank lines as
    /// line breaks.
    static func blockScalar(literal: Bool, _ under: [Bytes]) -> String {
        let lines = dedented(under).components(separatedBy: "\n").map { Bytes($0.utf8) }
        if literal { return lines.map(string).joined(separator: "\n") }
        return string(joinFolded(lines[0], Array(lines.dropFirst())))
    }

    /// Lines, without blank lines at either end, less the indentation they share.
    static func dedented(_ lines: [Bytes]) -> String {
        let lines = trimBlankEnds(lines)
        let shared = lines.filter { !trim($0).isEmpty }.map(indentation).min() ?? 0
        return lines.map { line in
            string(trimRight(line.count >= shared && shared > 0 ? Bytes(line.dropFirst(shared)) : line))
        }.joined(separator: "\n")
    }

    /// Lines without the blank lines and comments at their end, and the
    /// blank lines at their start.
    static func trimBlankEnds(_ lines: [Bytes]) -> [Bytes] {
        var lines = lines[...]
        while let last = lines.last, skipped(last) { lines.removeLast() }
        while let first = lines.first, trim(first).isEmpty { lines.removeFirst() }
        return Array(lines)
    }

    /// A flow list of scalars, `[a, "b", 'c']`.
    static func flowList(_ text: Bytes) -> [String]? {
        let text = trimSpace(text)
        guard text.count >= 2, text.first == openBracket, text.last == closeBracket else { return nil }
        let inner = trimSpace(Bytes(text.dropFirst().dropLast()))
        if inner.isEmpty { return [] }
        let brackets = [openBracket, closeBracket, openBrace, closeBrace]
        var items: [String] = []
        var start = 0
        while start <= inner.count {
            var end = start
            if inner[start] == doubleQuote || inner[start] == singleQuote {
                guard let close = closingQuote(Bytes(inner[start...]), inner[start]) else { return nil }
                end = start + close + 1
            }
            let comma = inner[end...].firstIndex(of: comma) ?? inner.count
            var item = trimSpace(Bytes(inner[start..<comma]))
            guard let first = item.first, !brackets.contains(first),
                  !item.contains(where: brackets.contains) || first == doubleQuote || first == singleQuote else { return nil }
            if first == doubleQuote || first == singleQuote {
                guard let unquoted = unquote(item) else { return nil }
                item = Bytes(unquoted.utf8)
            }
            items.append(string(item))
            start = comma + 1
            while start < inner.count && isBlank(inner[start]) { start += 1 }
            // A trailing comma ends the list.
            if start == inner.count { break }
        }
        return items
    }

    /// The index in text of the quote closing the one that opens it.
    static func closingQuote(_ text: Bytes, _ quote: UInt8) -> Int? {
        var index = 1
        while index < text.count {
            if quote == doubleQuote && text[index] == backslash {
                index += 1
            } else if text[index] == quote {
                if quote == singleQuote && index + 1 < text.count && text[index + 1] == singleQuote {
                    index += 2
                    continue
                }
                return index
            }
            index += 1
        }
        return nil
    }

    /// A double- or single-quoted scalar that is the whole of text. Double
    /// quotes take YAML's common escapes; a single-quoted one, a doubled quote.
    static func unquote(_ text: Bytes) -> String? {
        guard text.count >= 2, closingQuote(text, text[0]) == text.count - 1 else { return nil }
        let inner = Bytes(text.dropFirst().dropLast())
        if text[0] == singleQuote {
            return string(inner).replacingOccurrences(of: "''", with: "'")
        }
        var value = Bytes()
        var index = 0
        while index < inner.count {
            let character = inner[index]
            guard character == backslash, index + 1 < inner.count else {
                value.append(character)
                index += 1
                continue
            }
            index += 1
            switch inner[index] {
            case UInt8(ascii: "n"): value.append(newline)
            case UInt8(ascii: "t"): value.append(tab)
            case doubleQuote, backslash, UInt8(ascii: "/"): value.append(inner[index])
            default: value += [backslash, inner[index]]
            }
            index += 1
        }
        return string(value)
    }
}
