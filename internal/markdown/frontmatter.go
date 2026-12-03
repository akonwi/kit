package markdown

import (
	"strings"
	"unicode/utf8"
)

// The most lines and bytes front matter may hold and still be read as
// properties. A longer block shows as its source.
const (
	maxFrontMatterLines = 200
	maxFrontMatterBytes = 64 << 10
)

// PropertyKind says how a front matter property's value shows.
type PropertyKind uint8

const (
	// PropertyText is a scalar, shown as its text, which may hold line
	// breaks from a literal block scalar.
	PropertyText PropertyKind = iota
	// PropertyList is a list of scalars, shown joined with commas.
	PropertyList
	// PropertyRaw is a nested map or a list of maps, shown as its YAML
	// lines, dedented, in a monospaced font.
	PropertyRaw
)

// Property is one top-level key of a Markdown file's front matter and its
// value.
type Property struct {
	Key  string
	Kind PropertyKind
	// Values holds the text of a PropertyText or PropertyRaw value, or
	// each item of a PropertyList.
	Values []string
}

// FrontMatterKind says what a file's front matter shows as.
type FrontMatterKind uint8

const (
	// FrontMatterNone is a file without front matter.
	FrontMatterNone FrontMatterKind = iota
	// FrontMatterProperties is front matter read as properties.
	FrontMatterProperties
	// FrontMatterEmpty is front matter with no keys, which shows nothing.
	FrontMatterEmpty
	// FrontMatterSource is front matter that isn't a map of keys this
	// reader understands; it shows as its source in a yaml code block.
	FrontMatterSource
)

// FrontMatter is the YAML front matter a Markdown file opens with: a line
// of `---` (after an optional byte order mark), up to the next line of
// `---` or `...`. An unclosed block isn't front matter.
type FrontMatter struct {
	Kind FrontMatterKind
	// EndLine is the 1-based line of the closing fence; the block spans
	// lines 1 through EndLine.
	EndLine    int
	Properties []Property
	// Source is the whole block, fences included, without a byte order mark.
	Source string
}

// ReadFrontMatter reads the front matter source opens with. It is a
// bounded reader of the YAML front matter takes in practice, not a YAML
// parser: top-level `key: value` pairs whose values are plain or quoted
// scalars, flow (`[a, b]`) or block (`- a`) lists of scalars, literal (`|`)
// or folded (`>`) block scalars, or nested maps and lists of maps, which
// keep their lines. Comments and blank lines are skipped. Anything else
// makes the block show as its source. The Apple clients' reader in
// KitTranscript follows it, checked by testdata/markdown-front-matter.
func ReadFrontMatter(source string) FrontMatter {
	lines := strings.Split(strings.TrimPrefix(source, "\uFEFF"), "\n")
	for index, line := range lines {
		lines[index] = strings.TrimSuffix(line, "\r")
	}
	if len(lines) < 2 || !frontMatterFence(lines[0], false) {
		return FrontMatter{}
	}
	end := -1
	for index := 1; index < len(lines); index++ {
		if frontMatterFence(lines[index], true) {
			end = index
			break
		}
	}
	if end < 0 {
		return FrontMatter{}
	}
	matter := FrontMatter{EndLine: end + 1, Source: strings.Join(lines[:end+1], "\n")}
	body := lines[1:end]
	if len(body) > maxFrontMatterLines || len(matter.Source) > maxFrontMatterBytes || !utf8.ValidString(matter.Source) {
		matter.Kind = FrontMatterSource
		return matter
	}
	properties, ok := readProperties(body)
	switch {
	case !ok:
		matter.Kind = FrontMatterSource
	case len(properties) == 0:
		matter.Kind = FrontMatterEmpty
	default:
		matter.Kind = FrontMatterProperties
		matter.Properties = properties
	}
	return matter
}

// BlankFrontMatter returns source with the lines of its front matter, which
// ends on 1-based line end, left empty, so the document after it keeps its
// line numbers.
func BlankFrontMatter(source string, end int) string {
	offset := 0
	for line := 0; line < end; line++ {
		next := strings.IndexByte(source[offset:], '\n')
		if next < 0 {
			return strings.Repeat("\n", end-1)
		}
		offset += next + 1
	}
	return strings.Repeat("\n", end) + source[offset:]
}

// frontMatterFence reports whether line opens front matter (`---`) or,
// with closing, ends it (`---` or `...`), with trailing spaces allowed.
func frontMatterFence(line string, closing bool) bool {
	text := strings.TrimRight(line, " \t")
	return text == "---" || closing && text == "..."
}

// readProperties reads front matter's lines as top-level properties, or
// reports that they aren't a map this reader understands.
func readProperties(lines []string) ([]Property, bool) {
	var properties []Property
	for index := 0; index < len(lines); {
		line := lines[index]
		if skippedLine(line) {
			index++
			continue
		}
		if indentation(line) > 0 {
			return nil, false
		}
		key, rest, ok := splitKey(line)
		if !ok {
			return nil, false
		}
		// The lines under the key: blank, comments, indented, or block
		// list items, which may sit at the key's own indentation.
		next := index + 1
		for next < len(lines) {
			following := lines[next]
			if trimSpace(following) != "" && indentation(following) == 0 && !listItem(following) {
				break
			}
			next++
		}
		property, ok := readValue(key, rest, lines[index+1:next])
		if !ok {
			return nil, false
		}
		properties = append(properties, property)
		index = next
	}
	return properties, true
}

// readValue reads key's value from the text after its colon and the lines
// under it.
func readValue(key, rest string, under []string) (Property, bool) {
	value := withoutComment(rest)
	under = trimBlankEnds(under)
	// A comment line under a scalar isn't part of it; under a block
	// scalar, it is.
	folded := withoutCommentLines(under)
	switch {
	case value == "":
		return readNested(key, under)
	case value[0] == '|' || value[0] == '>':
		if !blockScalarHeader(value) {
			return Property{}, false
		}
		return Property{Key: key, Kind: PropertyText, Values: []string{blockScalar(value[0] == '|', under)}}, true
	case value[0] == '[':
		text := joinFolded(value, folded)
		items, ok := flowList(text)
		if !ok {
			// A flow list holding maps or lists keeps its YAML.
			if !strings.HasSuffix(text, "]") {
				return Property{}, false
			}
			return Property{Key: key, Kind: PropertyRaw, Values: []string{text}}, true
		}
		return Property{Key: key, Kind: PropertyList, Values: items}, true
	case value[0] == '{':
		return Property{Key: key, Kind: PropertyRaw, Values: []string{joinFolded(value, folded)}}, true
	case value[0] == '"' || value[0] == '\'':
		text, ok := unquote(joinFolded(value, folded))
		if !ok {
			return Property{}, false
		}
		return Property{Key: key, Kind: PropertyText, Values: []string{text}}, true
	default:
		for _, line := range folded {
			if mappingLine(line) || listItem(line) {
				return Property{}, false
			}
		}
		return Property{Key: key, Kind: PropertyText, Values: []string{joinFolded(value, folded)}}, true
	}
}

// readNested reads the value of a key with nothing after its colon: empty,
// a list of scalars, or a nested map or list of maps, kept as its lines.
func readNested(key string, under []string) (Property, bool) {
	var content []string
	for _, line := range under {
		if !skippedLine(line) {
			content = append(content, line)
		}
	}
	if len(content) == 0 {
		return Property{Key: key, Kind: PropertyText, Values: []string{""}}, true
	}
	first := content[0]
	if listItem(first) {
		items, ok := scalarItems(content, indentation(first))
		if ok {
			return Property{Key: key, Kind: PropertyList, Values: items}, true
		}
		return Property{Key: key, Kind: PropertyRaw, Values: []string{dedented(under)}}, true
	}
	if indentation(first) == 0 {
		return Property{}, false
	}
	// A nested map, or a flow map or list, keeps its YAML.
	if text := strings.TrimLeft(first, " \t"); mappingLine(first) || text[0] == '{' || text[0] == '[' {
		return Property{Key: key, Kind: PropertyRaw, Values: []string{dedented(under)}}, true
	}
	// A plain scalar on the lines under its key.
	for _, line := range content {
		if mappingLine(line) || listItem(line) {
			return Property{}, false
		}
	}
	text := trimSpace(joinFolded("", content))
	if text != "" && (text[0] == '"' || text[0] == '\'') {
		unquoted, ok := unquote(text)
		if !ok {
			return Property{}, false
		}
		text = unquoted
	}
	return Property{Key: key, Kind: PropertyText, Values: []string{text}}, true
}

// scalarItems reads lines as a block list of scalars at indent, or reports
// that some item holds more than a scalar.
func scalarItems(lines []string, indent int) ([]string, bool) {
	items := make([]string, 0, len(lines))
	for _, line := range lines {
		if indentation(line) != indent || !listItem(line) {
			return nil, false
		}
		text := withoutComment(trimSpace(line)[1:])
		if text == "" || text[0] == '[' || text[0] == '{' || text[0] == '|' || text[0] == '>' || text[0] == '-' ||
			mappingLine(text) {
			return nil, false
		}
		if text[0] == '"' || text[0] == '\'' {
			unquoted, ok := unquote(text)
			if !ok {
				return nil, false
			}
			text = unquoted
		}
		items = append(items, text)
	}
	return items, true
}

// splitKey splits a top-level line into its key, unquoted, and the text
// after the colon that ends it.
func splitKey(line string) (key, rest string, ok bool) {
	if line[0] == '"' || line[0] == '\'' {
		end := closingQuote(line, line[0])
		if end < 0 || end+1 >= len(line) || line[end+1] != ':' {
			return "", "", false
		}
		key, ok = unquote(line[:end+1])
		rest = line[end+2:]
		if !ok || rest != "" && rest[0] != ' ' && rest[0] != '\t' {
			return "", "", false
		}
		return key, rest, true
	}
	if line[0] == '-' || line[0] == '#' || line[0] == '?' || line[0] == '[' || line[0] == '{' {
		return "", "", false
	}
	for index := 0; index < len(line); index++ {
		if line[index] != ':' {
			continue
		}
		if index+1 == len(line) || line[index+1] == ' ' || line[index+1] == '\t' {
			key = strings.TrimRight(line[:index], " \t")
			if key == "" {
				return "", "", false
			}
			return key, line[index+1:], true
		}
	}
	return "", "", false
}

// mappingLine reports whether line, once indented, is a `key:` entry.
func mappingLine(line string) bool {
	text := strings.TrimLeft(line, " \t")
	if text == "" {
		return false
	}
	_, _, ok := splitKey(text)
	return ok
}

// listItem reports whether line is a block list item, `-` alone or before
// a space.
func listItem(line string) bool {
	text := strings.TrimLeft(line, " \t")
	return text == "-" || strings.HasPrefix(text, "- ") || strings.HasPrefix(text, "-\t")
}

// skippedLine reports whether line is blank or a comment.
func skippedLine(line string) bool {
	text := strings.TrimLeft(line, " \t")
	return text == "" || text[0] == '#'
}

// trimSpace trims the whitespace YAML knows: spaces, tabs, and line breaks.
func trimSpace(text string) string {
	return strings.Trim(text, " \t\r\n")
}

// withoutCommentLines returns lines without those that are only a comment.
func withoutCommentLines(lines []string) []string {
	var kept []string
	for _, line := range lines {
		if text := strings.TrimLeft(line, " \t"); text == "" || text[0] != '#' {
			kept = append(kept, line)
		}
	}
	return kept
}

// indentation counts the spaces and tabs line opens with.
func indentation(line string) int {
	return len(line) - len(strings.TrimLeft(line, " \t"))
}

// withoutComment trims text and removes a comment after it: a `#` that
// opens it or follows a space, outside quotes.
func withoutComment(text string) string {
	text = trimSpace(text)
	var quote byte
	for index := 0; index < len(text); index++ {
		character := text[index]
		switch {
		case quote != 0:
			if character == '\\' && quote == '"' || character == '\'' && quote == '\'' && index+1 < len(text) && text[index+1] == '\'' {
				index++
			} else if character == quote {
				quote = 0
			}
		case (character == '"' || character == '\'') && (index == 0 || strings.ContainsRune(" \t[{,", rune(text[index-1]))):
			quote = character
		case character == '#' && (index == 0 || text[index-1] == ' ' || text[index-1] == '\t'):
			return trimSpace(text[:index])
		}
	}
	return text
}

// joinFolded joins value and the lines under it as YAML folds a multi-line
// scalar: each line trimmed, joined by spaces, with a blank line kept as a
// line break.
func joinFolded(value string, under []string) string {
	var text strings.Builder
	text.WriteString(value)
	breaks := 0
	for _, line := range under {
		line = trimSpace(line)
		if line == "" {
			breaks++
			continue
		}
		if breaks > 0 {
			text.WriteString(strings.Repeat("\n", breaks))
		} else {
			text.WriteByte(' ')
		}
		breaks = 0
		text.WriteString(line)
	}
	return text.String()
}

// blockScalarHeader reports whether value is a block scalar's header: `|`
// or `>`, with an optional chomping indicator and indentation digit, and
// an optional comment.
func blockScalarHeader(value string) bool {
	for _, character := range value[1:] {
		if !strings.ContainsRune("+-123456789", character) {
			return false
		}
	}
	return true
}

// blockScalar reads the lines under a literal (`|`) or folded (`>`) block
// scalar's header, dedented: kept as they are, or folded, with blank lines
// as line breaks.
func blockScalar(literal bool, under []string) string {
	lines := strings.Split(dedented(under), "\n")
	if literal {
		return strings.Join(lines, "\n")
	}
	return joinFolded(lines[0], lines[1:])
}

// dedented returns lines, without blank lines at either end, less the
// indentation they share.
func dedented(lines []string) string {
	lines = trimBlankEnds(lines)
	shared := -1
	for _, line := range lines {
		if trimSpace(line) == "" {
			continue
		}
		if indent := indentation(line); shared < 0 || indent < shared {
			shared = indent
		}
	}
	kept := make([]string, len(lines))
	for index, line := range lines {
		if len(line) >= shared && shared > 0 {
			line = line[shared:]
		}
		kept[index] = strings.TrimRight(line, " \t")
	}
	return strings.Join(kept, "\n")
}

// trimBlankEnds returns lines without the blank lines and comments at
// either end.
func trimBlankEnds(lines []string) []string {
	for len(lines) > 0 && skippedLine(lines[len(lines)-1]) {
		lines = lines[:len(lines)-1]
	}
	for len(lines) > 0 && trimSpace(lines[0]) == "" {
		lines = lines[1:]
	}
	return lines
}

// flowList reads a flow list of scalars, `[a, "b", 'c']`.
func flowList(text string) ([]string, bool) {
	text = trimSpace(text)
	if len(text) < 2 || text[0] != '[' || text[len(text)-1] != ']' {
		return nil, false
	}
	inner := trimSpace(text[1 : len(text)-1])
	if inner == "" {
		return []string{}, true
	}
	var items []string
	for start := 0; start <= len(inner); {
		end := start
		if inner[start] == '"' || inner[start] == '\'' {
			close := closingQuote(inner[start:], inner[start])
			if close < 0 {
				return nil, false
			}
			end = start + close + 1
		}
		comma := strings.IndexByte(inner[end:], ',')
		if comma < 0 {
			comma = len(inner) - end
		}
		item := trimSpace(inner[start : end+comma])
		if item == "" || strings.ContainsAny(item[:1], "[]{}") || strings.ContainsAny(item, "[]{}") && item[0] != '"' && item[0] != '\'' {
			return nil, false
		}
		if item[0] == '"' || item[0] == '\'' {
			unquoted, ok := unquote(item)
			if !ok {
				return nil, false
			}
			item = unquoted
		}
		items = append(items, item)
		start = end + comma + 1
		for start < len(inner) && (inner[start] == ' ' || inner[start] == '\t') {
			start++
		}
		if start == len(inner) {
			// A trailing comma ends the list.
			break
		}
	}
	return items, true
}

// closingQuote returns the index in text of the quote closing the one that
// opens it, or -1.
func closingQuote(text string, quote byte) int {
	for index := 1; index < len(text); index++ {
		switch {
		case quote == '"' && text[index] == '\\':
			index++
		case text[index] == quote:
			if quote == '\'' && index+1 < len(text) && text[index+1] == '\'' {
				index++
				continue
			}
			return index
		}
	}
	return -1
}

// unquote reads a double- or single-quoted scalar that is the whole of
// text. Double quotes take YAML's common escapes; a single-quoted one, a doubled quote.
func unquote(text string) (string, bool) {
	if len(text) < 2 {
		return "", false
	}
	quote := text[0]
	if closingQuote(text, quote) != len(text)-1 {
		return "", false
	}
	inner := text[1 : len(text)-1]
	if quote == '\'' {
		return strings.ReplaceAll(inner, "''", "'"), true
	}
	var value strings.Builder
	for index := 0; index < len(inner); index++ {
		character := inner[index]
		if character != '\\' || index+1 == len(inner) {
			value.WriteByte(character)
			continue
		}
		index++
		switch inner[index] {
		case 'n':
			value.WriteByte('\n')
		case 't':
			value.WriteByte('\t')
		case '"', '\\', '/':
			value.WriteByte(inner[index])
		default:
			value.WriteByte('\\')
			value.WriteByte(inner[index])
		}
	}
	return value.String(), true
}
