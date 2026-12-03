// Package serverfeed reads the Kit Server feed, which lists the Kit Servers
// on offer to Kit homes, and chooses a home's update from it (ADR 0079).
//
// The feed is served from website/server.json:
//
//	{"servers": [
//	  {"version": "0.71.0", "tag": "v0.71.0", "protocol": 53,
//	   "channel": "stable", "sha256": "<64 lowercase hex digits>"}
//	]}
//
// The feed isn't signed. It only chooses among Kit Servers: an updater takes
// the asset's location, digest and channel from GitHub and from the bundle's
// signature, never from the feed alone.
package serverfeed

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"time"

	"github.com/akonwi/kit/internal/selfupdate"
)

// URL is where Kit's server feed is published.
const URL = "https://akonwi.io/kit/server.json"

// MaxBytes bounds the feed a client reads.
const MaxBytes = 1 << 20

// Channels a feed item is offered on.
const (
	// ChannelStable offers a release.
	ChannelStable = "stable"
	// ChannelBeta offers a release candidate, to homes that take betas.
	ChannelBeta = "beta"
)

// ErrMalformed reports a feed that isn't a server feed.
var ErrMalformed = errors.New("the Kit Server feed is malformed")

// Item is a Kit Server on offer.
type Item struct {
	// Version is the Kit Server's version, such as "0.71.0" or
	// "0.71.0-rc.1".
	Version selfupdate.Version
	// Tag is its release's tag, "v" and its version.
	Tag string
	// Protocol is the session protocol it speaks.
	Protocol int
	// Channel is ChannelStable for a release and ChannelBeta for a release
	// candidate.
	Channel string
	// SHA256 is the lowercase hex digest of its release asset.
	SHA256 string
}

// Feed is a server feed's valid items, in the feed's order.
type Feed struct {
	Items []Item
}

type wireFeed struct {
	Servers []json.RawMessage `json:"servers"`
}

type wireItem struct {
	Version  *string `json:"version"`
	Tag      *string `json:"tag"`
	Protocol *int    `json:"protocol"`
	Channel  *string `json:"channel"`
	SHA256   *string `json:"sha256"`
}

var digestPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// Parse reads a server feed. The document must be an object with a
// "servers" array, or the feed is malformed. Items that don't validate,
// and every item of a version listed more than once, are skipped. Fields
// the feed adds later are ignored.
func Parse(data []byte) (Feed, error) {
	if len(data) > MaxBytes {
		return Feed{}, fmt.Errorf("%w: it is larger than %d bytes", ErrMalformed, MaxBytes)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	var wire wireFeed
	if err := decoder.Decode(&wire); err != nil {
		return Feed{}, fmt.Errorf("%w: %v", ErrMalformed, err)
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return Feed{}, fmt.Errorf("%w: it holds more than one document", ErrMalformed)
	}
	if wire.Servers == nil {
		return Feed{}, fmt.Errorf("%w: it lists no servers", ErrMalformed)
	}
	var items []Item
	listed := map[selfupdate.Version]int{}
	for _, raw := range wire.Servers {
		item, ok := parseItem(raw)
		if !ok {
			continue
		}
		listed[item.Version]++
		items = append(items, item)
	}
	var feed Feed
	for _, item := range items {
		if listed[item.Version] == 1 {
			feed.Items = append(feed.Items, item)
		}
	}
	return feed, nil
}

func parseItem(raw json.RawMessage) (Item, bool) {
	var wire wireItem
	if err := json.Unmarshal(raw, &wire); err != nil {
		return Item{}, false
	}
	if wire.Version == nil || wire.Tag == nil || wire.Protocol == nil || wire.Channel == nil || wire.SHA256 == nil {
		return Item{}, false
	}
	version, ok := selfupdate.ParseVersion(*wire.Version)
	if !ok || *wire.Version != version.String() || *wire.Tag != "v"+version.String() {
		return Item{}, false
	}
	channel := ChannelStable
	if version.IsCandidate() {
		channel = ChannelBeta
	}
	if *wire.Channel != channel || *wire.Protocol < 1 || !digestPattern.MatchString(*wire.SHA256) {
		return Item{}, false
	}
	return Item{Version: version, Tag: *wire.Tag, Protocol: *wire.Protocol, Channel: channel, SHA256: *wire.SHA256}, true
}

// Choice is what a feed offers a home.
type Choice struct {
	// Offer is the newest Kit Server newer than the home's next version on
	// its protocol, or nil.
	Offer *Item
	// NeedsApp is the newest Kit Server newer than Offer, or than the
	// home's next version without one, on a newer protocol: one that only a
	// newer Kit for Mac brings. Nil when there is none.
	NeedsApp *Item
}

// Choose picks the update for a home whose next version is next, speaking
// protocol. Release candidates count only when beta is set.
func (f Feed) Choose(next selfupdate.Version, protocol int, beta bool) Choice {
	var choice Choice
	for index := range f.Items {
		item := &f.Items[index]
		if item.Version.Compare(next) <= 0 || (item.Version.IsCandidate() && !beta) {
			continue
		}
		switch {
		case item.Protocol == protocol:
			if choice.Offer == nil || item.Version.Compare(choice.Offer.Version) > 0 {
				choice.Offer = item
			}
		case item.Protocol > protocol:
			if choice.NeedsApp == nil || item.Version.Compare(choice.NeedsApp.Version) > 0 {
				choice.NeedsApp = item
			}
		}
	}
	if choice.Offer != nil && choice.NeedsApp != nil && choice.NeedsApp.Version.Compare(choice.Offer.Version) <= 0 {
		choice.NeedsApp = nil
	}
	return choice
}

// Fetcher reads the server feed.
type Fetcher struct {
	// HTTP performs requests; nil uses a client with a 30 second timeout.
	HTTP *http.Client
	// URL is the feed's address; empty uses URL.
	URL string
}

// Fetch reads and parses the feed.
func (f Fetcher) Fetch(ctx context.Context) (Feed, error) {
	address := f.URL
	if address == "" {
		address = URL
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return Feed{}, err
	}
	request.Header.Set("Accept", "application/json")
	client := f.HTTP
	if client == nil {
		client = &http.Client{Timeout: 30 * time.Second}
	}
	response, err := client.Do(request)
	if err != nil {
		return Feed{}, fmt.Errorf("read the Kit Server feed: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return Feed{}, fmt.Errorf("read the Kit Server feed: %s responded %s", address, response.Status)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, MaxBytes+1))
	if err != nil {
		return Feed{}, fmt.Errorf("read the Kit Server feed: %w", err)
	}
	return Parse(data)
}
