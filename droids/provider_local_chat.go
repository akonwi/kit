package droids

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// LocalChat configures a text-only Chat Completions endpoint on this host.
// Model identities and limits describe the runtime's configured models, not
// the maximum context advertised by the model publisher.
type LocalChat struct {
	ID           string
	BaseURL      string
	APIKeySource APIKeySource
	Models       []LocalChatModel
}

// LocalChatModel identifies one model and its effective serving limits.
type LocalChatModel struct {
	ID              string
	Name            string
	ContextWindow   int
	MaxOutputTokens int
	// ReplayReasoning projects plaintext thinking as reasoning_content on
	// subsequent requests to this model. Enable only for compatible templates.
	ReplayReasoning bool
}

func (c LocalChat) build() (providerEntry, error) {
	endpoint, err := url.Parse(c.BaseURL)
	if err != nil {
		return providerEntry{}, fmt.Errorf("droids: invalid local endpoint URL")
	}
	address, err := netip.ParseAddr(endpoint.Hostname())
	port, portErr := strconv.ParseUint(endpoint.Port(), 10, 16)
	if err != nil || !address.IsLoopback() || address.Zone() != "" || portErr != nil || port == 0 ||
		(endpoint.Scheme != "http" && endpoint.Scheme != "https") || endpoint.User != nil ||
		endpoint.ForceQuery || endpoint.RawQuery != "" || endpoint.Fragment != "" {
		return providerEntry{}, fmt.Errorf("droids: local endpoint requires an HTTP(S) loopback IP and port, without credentials, query, or fragment")
	}
	if c.ID == "" || strings.Contains(c.ID, "/") || len(c.Models) == 0 {
		return providerEntry{}, fmt.Errorf("droids: local endpoint requires a provider ID and models")
	}
	baseURL := strings.TrimRight(endpoint.String(), "/")
	transport := &openAIChatProvider{
		localTextOnly: true,
		name:          c.ID, baseURL: baseURL, keySource: c.APIKeySource,
		client: &http.Client{
			Transport: &http.Transport{
				DialContext:           (&net.Dialer{Timeout: 5 * time.Second}).DialContext,
				IdleConnTimeout:       30 * time.Second,
				ResponseHeaderTimeout: 2 * time.Minute,
				TLSHandshakeTimeout:   5 * time.Second,
			},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
		replayReasoning: make(map[string]bool, len(c.Models)),
	}
	models := make(map[string]Model, len(c.Models))
	for _, spec := range c.Models {
		if strings.TrimSpace(spec.ID) == "" || spec.ContextWindow <= 1 || spec.MaxOutputTokens <= 0 || spec.MaxOutputTokens >= spec.ContextWindow {
			return providerEntry{}, fmt.Errorf("droids: local model requires a model ID and positive output limit below its context window")
		}
		if _, exists := models[spec.ID]; exists {
			return providerEntry{}, fmt.Errorf("droids: duplicate model ID %q", spec.ID)
		}
		name := spec.Name
		if name == "" {
			name = spec.ID
		}
		models[spec.ID] = Model{ID: spec.ID, Name: name, Provider: c.ID, API: ModelAPIOpenAIChat,
			BaseURL: baseURL, Input: []string{"text"}, ContextWindow: spec.ContextWindow, MaxOutputTokens: spec.MaxOutputTokens}
		transport.replayReasoning[spec.ID] = spec.ReplayReasoning
	}
	return providerEntry{id: c.ID, baseURL: baseURL, models: models, stream: transport.stream,
		imagePolicy: func(Model) ImagePolicy { return ImagePolicy{} },
		validateReplay: func(_ context.Context, model Model, messages []Message) error {
			_, err := transport.messages(model, "", messages)
			return err
		},
	}, nil
}
