package markdown

import (
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// The shared front matter fixtures in testdata/markdown-front-matter: each
// `.md` file and, in the matching `.txt`, what ParseFile reads as its front
// matter and where the document after it starts. The Apple clients' reader
// in KitTranscript is checked against the same records. Set
// KIT_UPDATE_FRONT_MATTER_FIXTURES=1 to write what this reader makes.
const frontMatterFixtures = "../../testdata/markdown-front-matter"

func TestFrontMatterFixtures(t *testing.T) {
	update := os.Getenv("KIT_UPDATE_FRONT_MATTER_FIXTURES") == "1"
	sources, err := filepath.Glob(filepath.Join(frontMatterFixtures, "*.md"))
	if err != nil || len(sources) == 0 {
		t.Fatalf("no fixtures in %s: %v", frontMatterFixtures, err)
	}
	sort.Strings(sources)
	for _, path := range sources {
		t.Run(filepath.Base(path), func(t *testing.T) {
			source, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			got := frontMatterRecord(string(source))
			want := strings.TrimSuffix(path, ".md") + ".txt"
			if update {
				if err := os.WriteFile(want, []byte(got), 0o644); err != nil {
					t.Fatal(err)
				}
				return
			}
			expected, err := os.ReadFile(want)
			if err != nil {
				t.Fatal(err)
			}
			if got != string(expected) {
				t.Errorf("got:\n%swant:\n%s", got, expected)
			}
		})
	}
}

// frontMatterRecord writes what ParseFile shows of source's front matter:
// `none`, `empty lines 1-N`, `source lines 1-N`, or `properties lines 1-N`
// and each property as `key <name> <text|list|raw>` with its value's lines,
// or a list's items, after `| `; then the kind and lines of each block
// after it, so a fixture shows the document keeps its line numbers.
func frontMatterRecord(source string) string {
	var record strings.Builder
	matter := ReadFrontMatter(source)
	blocks := ParseFile(source).Blocks
	lines := "lines 1-" + strconv.Itoa(matter.EndLine)
	first := Block{}
	if len(blocks) > 0 {
		first = blocks[0]
	}
	switch matter.Kind {
	case FrontMatterNone:
		record.WriteString("none\n")
	case FrontMatterEmpty:
		record.WriteString("empty " + lines + "\n")
	case FrontMatterSource:
		if first.Kind != BlockCode || first.Language != "yaml" || first.Code != matter.Source ||
			first.StartLine != 1 || first.EndLine != matter.EndLine {
			return "front matter source isn't the first block\n"
		}
		record.WriteString("source " + lines + "\n")
		blocks = blocks[1:]
	case FrontMatterProperties:
		if first.Kind != BlockFrontMatter || first.StartLine != 1 || first.EndLine != matter.EndLine {
			return "front matter isn't the first block\n"
		}
		record.WriteString("properties " + lines + "\n")
		for _, property := range first.Properties {
			kind := [...]string{"text", "list", "raw"}[property.Kind]
			record.WriteString("key " + property.Key + " " + kind + "\n")
			values := property.Values
			if property.Kind != PropertyList {
				values = strings.Split(values[0], "\n")
			}
			for _, value := range values {
				record.WriteString(strings.TrimRight("| "+value, " ") + "\n")
			}
		}
		blocks = blocks[1:]
	}
	for _, block := range blocks {
		kind := [...]string{"paragraph", "heading", "code", "quote", "rule", "table", "front matter"}[block.Kind]
		record.WriteString("block " + kind + " lines " + strconv.Itoa(block.StartLine) + "-" + strconv.Itoa(block.EndLine) + "\n")
	}
	return record.String()
}

// A message is parsed as Markdown alone: a leading `---` block stays a rule
// and a heading, as it always has.
func TestParseLeavesFrontMatterToFiles(t *testing.T) {
	document := Parse("---\ntitle: Plan\n---\n\nBody.")
	if len(document.Blocks) != 3 || document.Blocks[0].Kind != BlockRule || document.Blocks[1].Kind != BlockHeading ||
		joinedText(document.Blocks[1].Runs) != "title: Plan" || document.Blocks[2].Kind != BlockParagraph {
		t.Fatalf("blocks = %#v", document.Blocks)
	}
}

// Front matter past the reader's bounds shows as its source.
func TestLongFrontMatterShowsItsSource(t *testing.T) {
	lines := []string{"---"}
	for index := 0; index <= maxFrontMatterLines; index++ {
		lines = append(lines, "key"+strconv.Itoa(index)+": value")
	}
	lines = append(lines, "---", "Body.")
	matter := ReadFrontMatter(strings.Join(lines, "\n"))
	if matter.Kind != FrontMatterSource || matter.EndLine != maxFrontMatterLines+3 {
		t.Fatalf("matter = %v through line %d", matter.Kind, matter.EndLine)
	}
}

func TestBlankFrontMatterKeepsLineCount(t *testing.T) {
	for _, test := range []struct {
		source string
		end    int
		want   string
	}{
		{source: "---\na: b\n---\nBody.\n", end: 3, want: "\n\n\nBody.\n"},
		{source: "---\na: b\n---", end: 3, want: "\n\n"},
		{source: "\uFEFF---\r\na: b\r\n---\r\n", end: 3, want: "\n\n\n"},
	} {
		if got := BlankFrontMatter(test.source, test.end); got != test.want {
			t.Errorf("BlankFrontMatter(%q, %d) = %q, want %q", test.source, test.end, got, test.want)
		}
	}
}
