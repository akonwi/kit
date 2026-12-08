package delimited

import (
	"encoding/json"
	"flag"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

var update = flag.Bool("update", false, "rewrite the fixtures' expected tables")

const fixtures = "../../testdata/delimited-tables"

// expected is a fixture's .json: the parse's input options, then the table
// it reads as, or the error.
type expected struct {
	Truncated bool             `json:"truncated"`
	Error     *expectedError   `json:"error,omitempty"`
	Columns   int              `json:"columns"`
	Partial   string           `json:"partial"`
	Records   []expectedRecord `json:"records"`
}

type expectedError struct {
	Kind string `json:"kind"`
	Line int    `json:"line"`
}

type expectedRecord struct {
	Lines  [2]int   `json:"lines"`
	Fields []string `json:"fields"`
}

func read(t *testing.T, table Table, err error, truncated bool) expected {
	t.Helper()
	got := expected{Truncated: truncated, Records: []expectedRecord{}}
	if err != nil {
		parseError, ok := err.(*ParseError)
		if !ok {
			t.Fatalf("error %v isn't a ParseError", err)
		}
		got.Error = &expectedError{Kind: parseError.Kind, Line: parseError.Line}
		return got
	}
	got.Columns = table.Columns
	got.Partial = table.Partial
	for row := -1; row+1 < len(table.records); row++ {
		lines := table.Lines(row)
		fields := []string{}
		for index := range table.records[row+1].count {
			fields = append(fields, table.Cell(row, index))
		}
		got.Records = append(got.Records, expectedRecord{Lines: [2]int{lines.Start, lines.End}, Fields: fields})
	}
	return got
}

func TestFixtures(t *testing.T) {
	sources, err := filepath.Glob(filepath.Join(fixtures, "*.[ct]sv"))
	if err != nil || len(sources) == 0 {
		t.Fatalf("no fixtures: %v", err)
	}
	for _, source := range sources {
		name := strings.TrimSuffix(filepath.Base(source), filepath.Ext(source))
		t.Run(name, func(t *testing.T) {
			content, err := os.ReadFile(source)
			if err != nil {
				t.Fatal(err)
			}
			jsonPath := strings.TrimSuffix(source, filepath.Ext(source)) + ".json"
			var want expected
			if data, err := os.ReadFile(jsonPath); err == nil {
				if err := json.Unmarshal(data, &want); err != nil {
					t.Fatal(err)
				}
			} else if !*update {
				t.Fatal(err)
			}
			table, err := Parse(string(content), FormatOf(source), want.Truncated)
			got := read(t, table, err, want.Truncated)
			if *update {
				data, _ := json.MarshalIndent(got, "", "  ")
				if err := os.WriteFile(jsonPath, append(data, '\n'), 0o644); err != nil {
					t.Fatal(err)
				}
				return
			}
			if want.Records == nil {
				want.Records = []expectedRecord{}
			}
			if !reflect.DeepEqual(got, want) {
				gotJSON, _ := json.MarshalIndent(got, "", "  ")
				t.Errorf("got\n%s", gotJSON)
			}
		})
	}
}

func TestLimitsStopAtTheLastWholeRecord(t *testing.T) {
	source := "a,b\n1,2\n3,4\n5,6\n"
	cases := []struct {
		name    string
		limits  Limits
		rows    int
		partial string
	}{
		{"rows", Limits{Bytes: 100, Rows: 2, Columns: 10, Cells: 100, FieldBytes: 100}, 2, PartialRows},
		{"columns", Limits{Bytes: 100, Rows: 10, Columns: 1, Cells: 100, FieldBytes: 100}, 0, PartialColumns},
		{"cells", Limits{Bytes: 100, Rows: 10, Columns: 10, Cells: 5, FieldBytes: 100}, 1, PartialCells},
		{"field bytes", Limits{Bytes: 100, Rows: 10, Columns: 10, Cells: 100, FieldBytes: 0}, 0, PartialFieldBytes},
		{"bytes", Limits{Bytes: 13, Rows: 10, Columns: 10, Cells: 100, FieldBytes: 100}, 2, PartialBytes},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			table, err := ParseWithin(source, CSV, false, c.limits)
			if err != nil {
				t.Fatal(err)
			}
			if table.Rows() != c.rows || table.Partial != c.partial {
				t.Errorf("got %d rows, partial %q; want %d, %q", table.Rows(), table.Partial, c.rows, c.partial)
			}
		})
	}
}

func TestSortedOrdersNumbersAsNumbersAndBlanksLast(t *testing.T) {
	table, err := Parse("Name,Units,Price,Note\na,10,1.5,pear\nb,,2,\nc,2,-0.5,apple\nd,10,1e1,Apple\n", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		column     int
		descending bool
		want       []int
	}{
		{1, false, []int{2, 0, 3, 1}},
		{1, true, []int{0, 3, 2, 1}},
		{2, false, []int{2, 0, 1, 3}},
		{3, false, []int{3, 2, 0, 1}},
		{3, true, []int{0, 2, 3, 1}},
		{9, false, []int{0, 1, 2, 3}},
	}
	for _, c := range cases {
		if got := table.Sorted(c.column, c.descending); !reflect.DeepEqual(got, c.want) {
			t.Errorf("column %d descending %v: got %v, want %v", c.column, c.descending, got, c.want)
		}
	}
}

func TestRowsInMapsLinesToTheirRecords(t *testing.T) {
	table, err := Parse("a,b\n1,\"x\ny\"\n2,z\n", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		start, end int
		want       Span
	}{
		{1, 1, Span{-1, -1}},
		{3, 3, Span{0, 0}},
		{2, 4, Span{0, 1}},
		{5, 9, Span{2, 1}},
	}
	for _, c := range cases {
		if got := table.RowsIn(c.start, c.end); got != c.want {
			t.Errorf("lines %d–%d: got %+v, want %+v", c.start, c.end, got, c.want)
		}
	}
}

func TestHintsReadTheHeaderAndFirstRows(t *testing.T) {
	table, err := Parse("Name,Units,Blank\nalpha,10,\nbeta-gamma,2.5,\n", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	want := []Hint{{Characters: 10, Numeric: false}, {Characters: 5, Numeric: true}, {Characters: 5, Numeric: false}}
	if got := table.Hints(); !reflect.DeepEqual(got, want) {
		t.Errorf("got %+v, want %+v", got, want)
	}
}

func TestTSVQuotesValuesThatNeedIt(t *testing.T) {
	table, err := Parse("a,b,c\n1,\"x\ty\",\"say \"\"hi\"\"\"\n2,\"two\nlines\",3\n", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	want := "2\t\"two\nlines\"\t3\n1\t\"x\ty\"\t\"say \"\"hi\"\"\""
	if got := table.TSV([]int{1, 0, 7}, 0, 9); got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	if got := table.TSV([]int{0}, 1, 1); got != "\"x\ty\"" {
		t.Errorf("one cell: got %q", got)
	}
}

func TestOneLineKeepsEachCharacterInPlace(t *testing.T) {
	if got := OneLine("a\r\nb\nc\td\re"); got != "a ↵b↵c d↵e" {
		t.Errorf("got %q", got)
	}
}

func TestMessageNamesTheFormatAndLine(t *testing.T) {
	_, err := Parse("a\n\"b\n", TSV, false)
	if got := Message(err, TSV); got != "Can’t preview TSV: unclosed quote at line 2." {
		t.Errorf("got %q", got)
	}
}

func TestIsTableReadsTheExtension(t *testing.T) {
	for path, want := range map[string]bool{"a.csv": true, "dir/B.TSV": true, "a.txt": false, ".csv": false, "csv": false} {
		if got := IsTable(path); got != want {
			t.Errorf("%s: got %v", path, got)
		}
	}
	if FormatOf("x.TSV") != TSV || FormatOf("x.csv") != CSV {
		t.Error("format from extension")
	}
}

// The Apple clients' DelimitedTableTests, read the same way.
func TestIntegralSortKeepsPrecisionBeyondFloat(t *testing.T) {
	table, err := Parse("ID\n9007199254740993\n9007199254740992\n-4", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	if got := table.Sorted(0, false); !reflect.DeepEqual(got, []int{2, 1, 0}) {
		t.Errorf("got %v", got)
	}
}

func TestMalformedInputIsNotADownloadCut(t *testing.T) {
	broken := "Key,Value\n1,OK\n2,\"not done\n"
	if _, err := Parse(broken, CSV, false); !reflect.DeepEqual(err, &ParseError{Kind: UnclosedQuote, Line: 3}) {
		t.Errorf("uncut: %v", err)
	}
	if _, err := Parse("a,b\n1,\"x\"!", CSV, true); !reflect.DeepEqual(err, &ParseError{Kind: AfterQuote, Line: 2}) {
		t.Errorf("text after a quote, cut: %v", err)
	}
	cut, err := Parse(broken, CSV, true)
	if err != nil || cut.Rows() != 1 || cut.Partial != PartialBytes {
		t.Fatalf("cut: %v", err)
	}
	if span := cut.RowsIn(3, 4); span.Last >= span.First {
		t.Errorf("the cut record has no row: %+v", span)
	}
	limits := DefaultLimits
	limits.Bytes = 8
	byteCut, err := ParseWithin("Key\n1\n😀\n", CSV, false, limits)
	if err != nil || byteCut.Partial != PartialBytes || byteCut.TSV([]int{0}, 0, 0) != "1" || byteCut.Rows() != 1 {
		t.Errorf("byte cut: %v", err)
	}
}

func TestCarriageReturns(t *testing.T) {
	if _, err := Parse("Name\rfirst", CSV, false); !reflect.DeepEqual(err, &ParseError{Kind: BareCarriageReturn, Line: 1}) {
		t.Errorf("bare CR: %v", err)
	}
	limits := DefaultLimits
	limits.Bytes = 11
	cut, err := ParseWithin("Name\nfirst\r\n", CSV, false, limits)
	if err != nil || cut.Partial != PartialBytes || cut.Rows() != 0 {
		t.Errorf("a CR at the cut may start a CRLF: %v", err)
	}
}

func TestShapeBudgetsNeverKeepAHalfRecord(t *testing.T) {
	input := "h1,h2\na,b\nx,y,z\np,q\n"
	for _, c := range []struct {
		limits  func(*Limits)
		partial string
	}{
		{func(l *Limits) { l.Rows = 1 }, PartialRows},
		{func(l *Limits) { l.Columns = 2 }, PartialColumns},
		{func(l *Limits) { l.Cells = 5 }, PartialCells},
	} {
		limits := DefaultLimits
		c.limits(&limits)
		table, err := ParseWithin(input, CSV, false, limits)
		if err != nil || table.Partial != c.partial || table.Rows() != 1 || table.TSV([]int{0}, 0, 9) != "a\tb" {
			t.Errorf("%s: %v", c.partial, err)
		}
	}
	limits := DefaultLimits
	limits.FieldBytes = 4
	table, err := ParseWithin("h\nok\n\"far too long\"\nlast\n", CSV, false, limits)
	if err != nil || table.Partial != PartialFieldBytes || table.Rows() != 1 || table.TSV([]int{0}, 0, 0) != "ok" {
		t.Errorf("field bytes: %v", err)
	}
}

func TestAHundredThousandRowExportShowsWhole(t *testing.T) {
	source := "Order,Customer,Units,Price,Region,Notes\n" + strings.Repeat("A-000001,Customer 1,12,3.50,NE,Ready\n", 100_000)
	table, err := Parse(source, CSV, false)
	if err != nil || table.Rows() != 100_000 || table.Partial != PartialNone {
		t.Errorf("%v", err)
	}
}

func TestPiecesPadEachRecordToTheColumns(t *testing.T) {
	table, err := Parse("a,b\n1\n\"x\ny\",2\n", CSV, false)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"a", "b", "x↵y", "2", "1", ""}
	if got := table.Pieces([]int{1, 0}); !reflect.DeepEqual(got, want) {
		t.Errorf("got %q", got)
	}
}

func TestPositionsInvertAnOrder(t *testing.T) {
	if got := Positions([]int{2, 0, 1}); !reflect.DeepEqual(got, []int{1, 2, 0}) {
		t.Errorf("got %v", got)
	}
}
