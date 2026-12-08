// Package delimited reads CSV and TSV files as tables for Kit's file
// previews. Records keep the source lines they came from, so a comment on a
// row still anchors to the file. Parsing is bounded: a file past a limit
// shows the whole records before it and says why it stopped.
//
// The Apple clients' DelimitedTable in KitClient reads files the same way;
// the fixtures in testdata/delimited-tables hold both to it.
package delimited

import (
	"fmt"
	"math"
	"path"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Format is a delimited file's kind, which sets its separator.
type Format int

const (
	// CSV separates fields with commas.
	CSV Format = iota
	// TSV separates fields with tabs.
	TSV
)

// Name is the format as a person reads it: "CSV" or "TSV".
func (f Format) Name() string {
	if f == TSV {
		return "TSV"
	}
	return "CSV"
}

func (f Format) separator() byte {
	if f == TSV {
		return '\t'
	}
	return ','
}

// IsTable reports whether a file at filePath previews as a table: its
// name ends in .csv or .tsv, in any case, after at least one character.
func IsTable(filePath string) bool {
	extension := path.Ext(filePath)
	switch strings.ToLower(extension) {
	case ".csv", ".tsv":
		return len(path.Base(filePath)) > len(extension)
	}
	return false
}

// FormatOf is the format of a file at filePath: TSV for a .tsv extension,
// CSV otherwise.
func FormatOf(filePath string) Format {
	if strings.ToLower(path.Ext(filePath)) == ".tsv" {
		return TSV
	}
	return CSV
}

// Limits bound what a parse keeps.
type Limits struct {
	// Bytes of source read; the rest is cut.
	Bytes int
	// Data records, not counting the header.
	Rows int
	// Fields in one record.
	Columns int
	// Fields stored, the header's included.
	Cells int
	// Bytes in one field.
	FieldBytes int
}

// DefaultLimits are the Apple clients' limits. With the byte and row caps,
// a full table measures about 50 MB at most.
var DefaultLimits = Limits{
	Bytes:      8 << 20,
	Rows:       100_000,
	Columns:    512,
	Cells:      1_000_000,
	FieldBytes: 64 << 10,
}

// Why a table stops before its file's end, or "" when it doesn't.
const (
	PartialNone       = ""
	PartialBytes      = "bytes"
	PartialRows       = "rows"
	PartialColumns    = "columns"
	PartialCells      = "cells"
	PartialFieldBytes = "field_bytes"
)

// Kinds of ParseError.
const (
	UnclosedQuote      = "unclosed_quote"
	UnexpectedQuote    = "unexpected_quote"
	AfterQuote         = "after_quote"
	BareCarriageReturn = "bare_carriage_return"
)

// ParseError is why a file doesn't read as a table, and the line, counted
// from 1, where it stops.
type ParseError struct {
	Kind string
	Line int
}

// Error describes the problem, as "unclosed quote at line 3".
func (e *ParseError) Error() string {
	var reason string
	switch e.Kind {
	case UnclosedQuote:
		reason = "unclosed quote"
	case UnexpectedQuote:
		reason = "unexpected quote"
	case AfterQuote:
		reason = "text after a closing quote"
	default:
		reason = "carriage return without a line feed"
	}
	return fmt.Sprintf("%s at line %d", reason, e.Line)
}

// Message is what a preview shows in place of a file that doesn't parse, as
// "Can’t preview CSV: unclosed quote at line 3."
func Message(err error, format Format) string {
	return fmt.Sprintf("Can’t preview %s: %s.", format.Name(), err.Error())
}

// Lines are the source lines a record spans, counted from 1.
type Lines struct {
	Start int
	End   int
}

type record struct {
	first, count int
	lines        Lines
}

// Table is a file's records in file order: the first is the header. Sorting
// makes an order of rows; it changes neither the records nor their lines.
type Table struct {
	// text is every field's value, one after another; fieldEnds is where
	// each ends in it. Holding no pointer per field keeps a large table
	// cheap for the garbage collector to scan.
	text      string
	fieldEnds []int
	records   []record
	// Columns is the most fields any record has.
	Columns int
	// Partial says why the table stops before the file's end, or is "".
	Partial string
}

// Rows is the number of data records, not counting the header.
func (t Table) Rows() int {
	return max(0, len(t.records)-1)
}

// Cell is the value at column of row, counted from 0 in file order; row -1
// is the header. A record with fewer fields is blank past its last.
func (t Table) Cell(row, column int) string {
	index := row + 1
	if index < 0 || index >= len(t.records) {
		return ""
	}
	r := t.records[index]
	if column < 0 || column >= r.count {
		return ""
	}
	return t.field(r.first + column)
}

// field is the value of field index, counted across records.
func (t Table) field(index int) string {
	start := 0
	if index > 0 {
		start = t.fieldEnds[index-1]
	}
	return t.text[start:t.fieldEnds[index]]
}

// Lines are the source lines of row, counted from 0 in file order; row -1
// is the header.
func (t Table) Lines(row int) Lines {
	index := row + 1
	if index < 0 || index >= len(t.records) {
		return Lines{}
	}
	return t.records[index].lines
}

// Span is a run of rows, from First through Last, in file order; row -1 is
// the header. It is empty when Last < First.
type Span struct {
	First int
	Last  int
}

// RowsIn is the rows whose records overlap source lines start through end.
func (t Table) RowsIn(start, end int) Span {
	low := sort.Search(len(t.records), func(i int) bool { return t.records[i].lines.End >= start })
	high := sort.Search(len(t.records), func(i int) bool { return t.records[i].lines.Start > end })
	return Span{First: low - 1, Last: high - 2}
}

// Parse reads source in format within DefaultLimits. A truncated source is
// a download cut short, which may end inside a record: only whole records
// are kept.
func Parse(source string, format Format, truncated bool) (Table, error) {
	return ParseWithin(source, format, truncated, DefaultLimits)
}

// ParseWithin reads source in format within limits.
func ParseWithin(source string, format Format, truncated bool, limits Limits) (Table, error) {
	end := min(len(source), limits.Bytes)
	p := parser{
		source:    source,
		end:       end,
		separator: format.separator(),
		cut:       truncated || len(source) > limits.Bytes,
		limits:    limits,
		line:      1,
		recordLn:  1,
		quoteLine: 1,
	}
	// Values are at most the source's bytes, but for replaced invalid UTF-8.
	p.text.Grow(end)
	return p.parse()
}

type state int

const (
	atStart state = iota
	inPlain
	inQuotes
	closed
)

type parser struct {
	source    string
	end       int
	separator byte
	cut       bool
	limits    Limits

	index, fieldStart         int
	line, recordLn, quoteLine int
	state                     state
	escaped                   bool
	text                      strings.Builder
	fieldEnds                 []int
	records                   []record
	recordStart, columns      int
	partial                   string
}

func (p *parser) parse() (Table, error) {
	s := p.source
	if p.end >= 3 && strings.HasPrefix(s, "\uFEFF") {
		p.index = 3
	}
	p.fieldStart = p.index
	recordByte := p.index
	for p.index < p.end {
		if len(p.records) > p.limits.Rows {
			p.partial = PartialRows
			break
		}
		// A field that runs past the budget stops the table at the last whole record.
		if p.index-p.fieldStart > p.limits.FieldBytes {
			p.partial = PartialFieldBytes
			break
		}
		b := s[p.index]
		crlf := b == '\r' && p.index+1 < p.end && s[p.index+1] == '\n'
		newline := b == '\n' || crlf
		switch {
		case p.state == inQuotes:
			if b == '"' {
				if p.index+1 < p.end && s[p.index+1] == '"' {
					p.index += 2
					p.escaped = true
					continue
				}
				p.state = closed
			} else if newline {
				p.line++
				if crlf {
					p.index++
				}
			}
		case b == p.separator || newline:
			if !p.finishField() {
				return p.table(), nil
			}
			if newline {
				p.finishRecord()
				p.line++
				p.recordLn = p.line
				if crlf {
					p.index++
				}
				recordByte = p.index + 1
			} else if len(p.fieldEnds)-p.recordStart >= p.limits.Columns {
				p.partial = PartialColumns
				return p.table(), nil
			}
			p.fieldStart = p.index + 1
			p.state = atStart
		case b == '\r':
			// A CR at a clipped boundary may be the start of CRLF.
			if p.cut && p.index+1 == p.end {
				return p.finish(recordByte)
			}
			return Table{}, &ParseError{Kind: BareCarriageReturn, Line: p.line}
		case p.state == closed:
			return Table{}, &ParseError{Kind: AfterQuote, Line: p.line}
		case b == '"':
			if p.state != atStart {
				return Table{}, &ParseError{Kind: UnexpectedQuote, Line: p.line}
			}
			p.quoteLine = p.line
			p.state = inQuotes
		default:
			p.state = inPlain
		}
		p.index++
	}
	return p.finish(recordByte)
}

func (p *parser) finish(recordByte int) (Table, error) {
	if p.partial == PartialNone {
		if p.cut {
			p.partial = PartialBytes
		} else if recordByte < p.end {
			if p.state == inQuotes {
				return Table{}, &ParseError{Kind: UnclosedQuote, Line: p.quoteLine}
			}
			if p.finishField() {
				p.finishRecord()
			}
		}
	}
	return p.table(), nil
}

func (p *parser) table() Table {
	ends := p.fieldEnds[:p.recordStart]
	text := p.text.String()
	if len(ends) > 0 {
		text = text[:ends[len(ends)-1]]
	} else {
		text = ""
	}
	return Table{text: text, fieldEnds: ends, records: p.records, Columns: p.columns, Partial: p.partial}
}

func (p *parser) finishField() bool {
	if p.index-p.fieldStart > p.limits.FieldBytes {
		p.partial = PartialFieldBytes
		return false
	}
	if len(p.fieldEnds) >= p.limits.Cells {
		p.partial = PartialCells
		return false
	}
	if len(p.fieldEnds)-p.recordStart >= p.limits.Columns {
		p.partial = PartialColumns
		return false
	}
	text := p.source[p.fieldStart:p.index]
	if p.state == closed {
		text = p.source[p.fieldStart+1 : p.index-1]
	}
	if p.escaped {
		text = strings.ReplaceAll(text, `""`, `"`)
	}
	p.text.WriteString(strings.ToValidUTF8(text, "\uFFFD"))
	p.fieldEnds = append(p.fieldEnds, p.text.Len())
	p.escaped = false
	return true
}

func (p *parser) finishRecord() {
	count := len(p.fieldEnds) - p.recordStart
	p.records = append(p.records, record{first: p.recordStart, count: count, lines: Lines{Start: p.recordLn, End: p.line}})
	p.columns = max(p.columns, count)
	p.recordStart = len(p.fieldEnds)
}

// Sorted is the rows in order of column's values, ascending or descending.
// The values sort as numbers when every nonblank one is a number, else as
// text. Blank values sort last either way, and equal ones keep file order.
// A column the table doesn't have leaves file order.
func (t Table) Sorted(column int, descending bool) []int {
	rows := t.Rows()
	order := make([]int, rows)
	for i := range order {
		order[i] = i
	}
	if column < 0 || column >= t.Columns {
		return order
	}
	type key struct {
		text    string
		integer int64
		number  float64
		isInt   bool
		isNum   bool
	}
	keys := make([]key, rows)
	integral, numeric := true, true
	for row := range rows {
		text := t.Cell(row, column)
		k := key{text: text}
		if n, err := strconv.ParseInt(text, 10, 64); err == nil {
			k.integer, k.isInt = n, true
		}
		if n, err := strconv.ParseFloat(text, 64); err == nil && !math.IsInf(n, 0) && !math.IsNaN(n) {
			k.number, k.isNum = n, true
		}
		if text != "" {
			integral = integral && k.isInt
			numeric = numeric && k.isNum
		}
		keys[row] = k
	}
	numeric = numeric && !integral
	sort.SliceStable(order, func(i, j int) bool {
		a, b := keys[order[i]], keys[order[j]]
		if (a.text == "") != (b.text == "") {
			return a.text != ""
		}
		switch {
		case integral && a.isInt && b.isInt && a.integer != b.integer:
			return (a.integer < b.integer) != descending
		case numeric && a.isNum && b.isNum && a.number != b.number:
			return (a.number < b.number) != descending
		case !integral && !numeric && a.text != b.text:
			return (a.text < b.text) != descending
		}
		return false
	})
	return order
}

// Positions are each row's place in order, by row: the inverse of an
// order of all the table's rows.
func Positions(order []int) []int {
	positions := make([]int, len(order))
	for position, row := range order {
		if row >= 0 && row < len(positions) {
			positions[row] = position
		}
	}
	return positions
}

// SampleRows is how many rows column hints read past the header.
const SampleRows = 200

// widestHint caps a column's hinted width, in characters.
const widestHint = 48

// Hint is what a column's first values say about showing it: the widest in
// characters, at most 48, and whether all of them read as numbers.
type Hint struct {
	Characters int
	Numeric    bool
}

// Hints are each column's display hints, from the header and the first
// SampleRows rows. A column with no values isn't numeric.
func (t Table) Hints() []Hint {
	hints := make([]Hint, t.Columns)
	seen := make([]bool, t.Columns)
	for column := range hints {
		hints[column] = Hint{Characters: min(utf8.RuneCountInString(t.Cell(-1, column)), widestHint), Numeric: true}
	}
	for row := range min(t.Rows(), SampleRows) {
		for column := range t.Columns {
			text := t.Cell(row, column)
			if text == "" {
				continue
			}
			hints[column].Characters = max(hints[column].Characters, min(utf8.RuneCountInString(text), widestHint))
			seen[column] = true
			if hints[column].Numeric {
				if _, err := strconv.ParseFloat(text, 64); err != nil {
					hints[column].Numeric = false
				}
			}
		}
	}
	for column := range hints {
		if !seen[column] {
			hints[column].Numeric = false
		}
	}
	return hints
}

// TSV is rows, in the order given, by columns first through last, as
// tab-separated text: a line per row, and a value with a tab, line break or
// quote in quotes. Rows the table doesn't have are skipped.
func (t Table) TSV(rows []int, first, last int) string {
	if t.Columns == 0 {
		return ""
	}
	first, last = max(0, first), min(t.Columns-1, last)
	var out strings.Builder
	wrote := false
	for _, row := range rows {
		if row < 0 || row >= t.Rows() {
			continue
		}
		if wrote {
			out.WriteByte('\n')
		}
		wrote = true
		for column := first; column <= last; column++ {
			if column > first {
				out.WriteByte('\t')
			}
			value := t.Cell(row, column)
			if strings.ContainsAny(value, "\t\n\r\"") {
				value = `"` + strings.ReplaceAll(value, `"`, `""`) + `"`
			}
			out.WriteString(value)
		}
	}
	return out.String()
}

// Pieces are the texts Find searches, as cells show them (see OneLine):
// the header's cells, then each row's, in order. Every record takes Columns
// pieces, blank past its last field, so piece (p+1)*Columns+c is column c
// of order[p], and the header's are the first Columns.
func (t Table) Pieces(order []int) []string {
	pieces := make([]string, 0, (len(order)+1)*t.Columns)
	add := func(row int) {
		for column := range t.Columns {
			pieces = append(pieces, OneLine(t.Cell(row, column)))
		}
	}
	add(-1)
	for _, row := range order {
		add(row)
	}
	return pieces
}

// OneLine is value as a cell shows it, on one line: a line break becomes ↵
// and a tab a space, one character each, so find ranges still line up. A
// CRLF becomes a space and then ↵.
func OneLine(value string) string {
	if !strings.ContainsAny(value, "\t\n\r") {
		return value
	}
	var out strings.Builder
	for i := 0; i < len(value); i++ {
		switch value[i] {
		case '\r':
			if i+1 < len(value) && value[i+1] == '\n' {
				out.WriteByte(' ')
			} else {
				out.WriteString("↵")
			}
		case '\n':
			out.WriteString("↵")
		case '\t':
			out.WriteByte(' ')
		default:
			out.WriteByte(value[i])
		}
	}
	return out.String()
}
