package serverfeed

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/selfupdate"
)

func digest(c byte) string { return strings.Repeat(string(c), 64) }

func version(t *testing.T, value string) selfupdate.Version {
	t.Helper()
	parsed, ok := selfupdate.ParseVersion(value)
	if !ok {
		t.Fatalf("bad version %q", value)
	}
	return parsed
}

func item(value string, protocol int) string {
	channel := ChannelStable
	if strings.Contains(value, "-rc.") {
		channel = ChannelBeta
	}
	return `{"version":"` + value + `","tag":"v` + value + `","protocol":` + strconv.Itoa(protocol) +
		`,"channel":"` + channel + `","sha256":"` + digest('a') + `"}`
}

func versions(feed Feed) []string {
	var names []string
	for _, item := range feed.Items {
		names = append(names, item.Version.String())
	}
	return names
}

func TestParseKeepsOnlyItemsThatValidate(t *testing.T) {
	feed, err := Parse([]byte(`{"servers":[
		` + item("0.71.0", 53) + `,
		` + item("0.71.1-rc.1", 53) + `,
		{"version":"0.72.0","tag":"v0.72.0","protocol":54,"channel":"stable","sha256":"` + digest('b') + `","notes":"later fields are ignored"},
		{"version":"0.73.0","tag":"v0.73.1","protocol":54,"channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"0.74.0","tag":"v0.74.0","protocol":54,"channel":"beta","sha256":"` + digest('c') + `"},
		{"version":"0.75.0-rc.1","tag":"v0.75.0-rc.1","protocol":54,"channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"0.76.0","tag":"v0.76.0","protocol":0,"channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"0.77.0","tag":"v0.77.0","protocol":54,"channel":"stable","sha256":"` + strings.Repeat("A", 64) + `"},
		{"version":"0.78.0","tag":"v0.78.0","protocol":54,"channel":"stable","sha256":"abc"},
		{"version":"0.79.0","tag":"v0.79.0","protocol":"54","channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"0.80.0","tag":"v0.80.0","protocol":54.5,"channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"0.81.0","tag":"v0.81.0","channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"v0.82.0","tag":"v0.82.0","protocol":54,"channel":"stable","sha256":"` + digest('c') + `"},
		{"version":"dev","tag":"vdev","protocol":54,"channel":"stable","sha256":"` + digest('c') + `"},
		"0.83.0",
		null,
		` + item("0.84.0", 54) + `,
		{"version":"0.84.0","tag":"v0.84.0","protocol":54,"channel":"stable","sha256":"` + digest('d') + `"}
	]}`))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(versions(feed), " "); got != "0.71.0 0.71.1-rc.1 0.72.0" {
		t.Fatalf("items = %s", got)
	}
	want := Item{Version: version(t, "0.71.1-rc.1"), Tag: "v0.71.1-rc.1", Protocol: 53, Channel: ChannelBeta, SHA256: digest('a')}
	if feed.Items[1] != want {
		t.Fatalf("item = %+v, want %+v", feed.Items[1], want)
	}
}

func TestParseRefusesWhatIsntAServerFeed(t *testing.T) {
	for _, document := range []string{
		``, `[]`, `null`, `{}`, `{"servers":null}`, `{"servers":{}}`, `{"servers":[]} {"servers":[]}`,
		`{"servers":[` + item("0.71.0", 53),
		`{"servers":[]}` + strings.Repeat(" ", MaxBytes),
	} {
		if _, err := Parse([]byte(document)); !errors.Is(err, ErrMalformed) {
			t.Errorf("Parse(%.40q) = %v, want ErrMalformed", document, err)
		}
	}
	if feed, err := Parse([]byte(`{"servers":[]}`)); err != nil || len(feed.Items) != 0 {
		t.Errorf("an empty feed = %+v, %v", feed, err)
	}
}

func TestChooseOffersOnlyNewerServersOnTheHomesProtocol(t *testing.T) {
	feed, err := Parse([]byte(`{"servers":[
		` + item("0.70.0", 53) + `, ` + item("0.71.0", 53) + `, ` + item("0.71.1", 53) + `,
		` + item("0.71.2-rc.1", 53) + `, ` + item("0.72.0", 54) + `, ` + item("0.73.0-rc.1", 54) + `,
		` + item("0.69.0", 52) + `
	]}`))
	if err != nil {
		t.Fatal(err)
	}
	describe := func(choice Choice) string {
		name := func(item *Item) string {
			if item == nil {
				return "-"
			}
			return item.Version.String()
		}
		return name(choice.Offer) + " " + name(choice.NeedsApp)
	}
	for _, c := range []struct {
		next     string
		protocol int
		beta     bool
		want     string
	}{
		{"0.70.0", 53, false, "0.71.1 0.72.0"},
		{"0.70.0", 53, true, "0.71.2-rc.1 0.73.0-rc.1"},
		{"0.71.1", 53, false, "- 0.72.0"},
		{"0.71.1", 53, true, "0.71.2-rc.1 0.73.0-rc.1"},
		{"0.71.2-rc.1", 53, false, "- 0.72.0"},
		// A home is never moved backwards, as when betas are turned off.
		{"0.71.2-rc.1", 53, true, "- 0.73.0-rc.1"},
		{"0.72.0", 54, false, "- -"},
		{"0.72.0", 54, true, "0.73.0-rc.1 -"},
		{"0.68.0", 52, false, "0.69.0 0.72.0"},
		// An older protocol is never offered.
		{"0.71.0", 55, true, "- -"},
	} {
		if got := describe(feed.Choose(version(t, c.next), c.protocol, c.beta)); got != c.want {
			t.Errorf("Choose(%s, %d, beta %v) = %s, want %s", c.next, c.protocol, c.beta, got, c.want)
		}
	}
}

func TestFetchReadsABoundedFeed(t *testing.T) {
	body := `{"servers":[` + item("0.71.0", 53) + `]}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/kit/server.json":
			_, _ = w.Write([]byte(body))
		case "/large.json":
			_, _ = w.Write([]byte(`{"servers":[]}` + strings.Repeat(" ", MaxBytes)))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	feed, err := Fetcher{URL: server.URL + "/kit/server.json"}.Fetch(context.Background())
	if err != nil || strings.Join(versions(feed), " ") != "0.71.0" {
		t.Fatalf("Fetch = %+v, %v", feed, err)
	}
	if _, err := (Fetcher{URL: server.URL + "/large.json"}).Fetch(context.Background()); !errors.Is(err, ErrMalformed) {
		t.Fatalf("a large feed = %v", err)
	}
	if _, err := (Fetcher{URL: server.URL + "/missing.json"}).Fetch(context.Background()); err == nil || errors.Is(err, ErrMalformed) {
		t.Fatalf("a missing feed = %v", err)
	}
}

func TestThePublishedFeedParsesInFull(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "website", "server.json"))
	if err != nil {
		t.Fatal(err)
	}
	feed, err := Parse(data)
	if err != nil {
		t.Fatal(err)
	}
	var raw struct {
		Servers []json.RawMessage `json:"servers"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		t.Fatal(err)
	}
	if len(feed.Items) != len(raw.Servers) {
		t.Fatalf("website/server.json lists %d servers, and clients read %d", len(raw.Servers), len(feed.Items))
	}
}

// testdata/largest.json holds the largest numbers server_feed.py writes,
// which apps/macos/script/test_server_feed.sh checks it accepts: clients
// read them all.
func TestClientsReadTheLargestNumbersTheFeedToolWrites(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "largest.json"))
	if err != nil {
		t.Fatal(err)
	}
	feed, err := Parse(data)
	if err != nil || len(feed.Items) != 1 {
		t.Fatalf("Parse = %+v, %v", feed, err)
	}
	const largest = 1<<31 - 1
	want := selfupdate.Version{Major: largest, Minor: largest, Patch: largest, Candidate: largest}
	if item := feed.Items[0]; item.Version != want || item.Protocol != largest || item.Channel != ChannelBeta {
		t.Fatalf("item = %+v", item)
	}
	// Beyond a Go int, an item is dropped, which is why the tool refuses it.
	over, err := Parse([]byte(`{"servers":[` + item("0.9223372036854775808.0", 53) + `,` + item("0.72.0", 54) + `]}`))
	if err != nil || len(over.Items) != 1 {
		t.Fatalf("Parse(overflow) = %+v, %v", over, err)
	}
}
