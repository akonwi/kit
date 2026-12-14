package cli

// Kit for Mac runs `kit server status --json`, `start`, `restart` and
// `update` from any newer kit on its session protocol (ADR 0079). Within a
// protocol these commands change only by adding flags, outcomes and fields;
// these tests pin what the app relies on, so a change that breaks it fails
// here and comes with a protocol change.

import (
	"encoding/json"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/serverstatus"
)

// jsonKeys returns the keys of a JSON object.
func jsonKeys(t *testing.T, data []byte) []string {
	t.Helper()
	var object map[string]any
	if err := json.Unmarshal(data, &object); err != nil {
		t.Fatalf("%s: %v", data, err)
	}
	var keys []string
	for key := range object {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

func TestServerStatusJSONKeepsTheFieldsKitForMacReads(t *testing.T) {
	encoded, err := json.Marshal(serverstatus.Report{
		Home: "/h", PID: 1, URL: "http://127.0.0.1:1", KitVersion: "0.71.0", ProtocolVersion: 53, InstanceID: "i",
		DatabaseReady: true, Token: "t", WaitingVersion: "0.71.1", EnvironmentWarning: "w",
		Activity: &serverstatus.Activity{Working: 1, Waiting: 2},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"activity", "databaseReady", "environmentWarning", "home", "instanceId", "kitVersion", "pid", "protocolVersion", "token", "url", "waitingVersion"}
	if got := jsonKeys(t, encoded); !isSuperset(got, want) {
		t.Fatalf("status fields = %q; Kit for Mac reads %q", got, want)
	}
	if !strings.Contains(string(encoded), `"activity":{"working":1,"waiting":2}`) {
		t.Fatalf("activity = %s", encoded)
	}
}

func isSuperset(got, want []string) bool {
	for _, key := range want {
		if !slices.Contains(got, key) {
			return false
		}
	}
	return true
}
