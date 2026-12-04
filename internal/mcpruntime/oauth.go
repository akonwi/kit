package mcpruntime

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	droidsmcp "github.com/akonwi/kit/droids/mcp"
	kitauth "github.com/akonwi/kit/internal/auth"
	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/oauthex"
	"golang.org/x/oauth2"
)

// oauthRedirectURL is where an authorization server sends the browser. The
// client that answers the authorization listens there and relays the
// redirect; the server never listens on it.
const oauthRedirectURL = "http://127.0.0.1:53173/mcp/callback"

// oauthAuthorizationTimeout bounds how long a tool call waits for a user to
// authorize an MCP server, including waiting for a client to attach.
const oauthAuthorizationTimeout = 5 * time.Minute

func oauthServerKey(name, endpoint string) string {
	digest := sha256.Sum256([]byte(endpoint))
	return name + "@" + hex.EncodeToString(digest[:])
}

func (l *Launcher) oauthHandler(ctx context.Context, serverName, endpoint string, client *http.Client) (sdkauth.OAuthHandler, error) {
	if l.oauthStore == nil {
		return nil, fmt.Errorf("MCP server %q requires OAuth but no credential store is configured", serverName)
	}
	key := oauthServerKey(serverName, endpoint)
	record, err := l.oauthStore.LoadMCPOAuth(ctx, key)
	if err != nil {
		return nil, fmt.Errorf("load MCP OAuth credentials for %q: %w", serverName, err)
	}
	state := &oauthSessionState{ctx: l.lifetime, store: l.oauthStore, key: key, revision: record.Revision, issuer: record.Session.Issuer}

	config := &sdkauth.AuthorizationCodeHandlerConfig{
		RedirectURL: oauthRedirectURL,
		DynamicClientRegistrationConfig: &sdkauth.DynamicClientRegistrationConfig{Metadata: &oauthex.ClientRegistrationMetadata{
			RedirectURIs: []string{oauthRedirectURL}, ClientName: "Kit MCP Client (" + serverName + ")",
			GrantTypes: []string{"authorization_code", "refresh_token"}, ResponseTypes: []string{"code"},
			TokenEndpointAuthMethod: "none",
		}},
		RequestRefreshToken: true,
		// Some authorization servers name themselves in the authorization
		// response (RFC 9207) without advertising that they do. The name must
		// still match the issuer Kit discovered, so accepting it keeps the
		// protection against mixed-up servers.
		AcceptUnadvertisedIss: true,
		Client:                client,
		AuthorizationCodeFetcher: func(fetchCtx context.Context, args *sdkauth.AuthorizationArgs) (*sdkauth.AuthorizationResult, error) {
			result, err := l.fetchAuthorizationCode(fetchCtx, serverName, args.URL)
			if err == nil {
				state.setIssuer(result.Iss)
			}
			return result, err
		},
	}
	if record.Found {
		savedConfig, savedToken := record.Session.Config, record.Session.Token
		// Only reuse a registered client when the authorization server supplied an
		// issuer to bind it to. Without that binding, retain the token but perform
		// fresh dynamic registration if reauthorization becomes necessary.
		if record.Session.Issuer != "" {
			config.PreregisteredClient = savedClientCredentials(record.Session)
			config.DynamicClientRegistrationConfig = nil
		}
		refreshContext := context.WithValue(l.lifetime, oauth2.HTTPClient, client)
		config.InitialTokenSource = newSavingTokenSource(
			oauthTokenSource(refreshContext, &savedConfig, &savedToken), &savedConfig, &savedToken, state.save,
		)
	}
	config.NewTokenSource = func(tokenCtx context.Context, oauthConfig *oauth2.Config, token *oauth2.Token) (oauth2.TokenSource, error) {
		if err := state.save(oauthConfig, token); err != nil {
			return nil, err
		}
		return newSavingTokenSource(oauthTokenSource(tokenCtx, oauthConfig, token), oauthConfig, token, state.save), nil
	}
	delegate, err := sdkauth.NewAuthorizationCodeHandler(config)
	if err != nil {
		return nil, fmt.Errorf("configure MCP OAuth for %q: %w", serverName, err)
	}
	return &recoveringOAuthHandler{
		delegate: delegate, state: state, hadSaved: record.Found, server: serverName, canAuthorize: l.canAuthorize,
	}, nil
}

// oauthTokenSource returns a source of token that refreshes it when it can.
// A token without a refresh token is returned as it is, even once it has
// expired, so that the server refuses it and its 401 starts a new
// authorization; refreshing it could only fail, before any request is sent.
func oauthTokenSource(ctx context.Context, config *oauth2.Config, token *oauth2.Token) oauth2.TokenSource {
	if token.RefreshToken == "" {
		return oauth2.StaticTokenSource(token)
	}
	return config.TokenSource(ctx, token)
}

type savingTokenSource struct {
	mu      sync.Mutex
	wrapped oauth2.TokenSource
	config  *oauth2.Config
	current oauth2.Token
	save    func(*oauth2.Config, *oauth2.Token) error
}

func newSavingTokenSource(wrapped oauth2.TokenSource, config *oauth2.Config, initial *oauth2.Token, save func(*oauth2.Config, *oauth2.Token) error) oauth2.TokenSource {
	if wrapped == nil {
		return nil
	}
	source := &savingTokenSource{wrapped: wrapped, config: config, save: save}
	if initial != nil {
		source.current = *initial
	}
	return source
}

func (s *savingTokenSource) Token() (*oauth2.Token, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	token, err := s.wrapped.Token()
	if err != nil {
		return nil, err
	}
	if token != nil && (token.AccessToken != s.current.AccessToken || token.RefreshToken != s.current.RefreshToken || !token.Expiry.Equal(s.current.Expiry)) {
		if err := s.save(s.config, token); err != nil {
			return nil, err
		}
		s.current = *token
	}
	return token, nil
}

func savedClientCredentials(session kitauth.MCPOAuthSession) *oauthex.ClientCredentials {
	credentials := &oauthex.ClientCredentials{ClientID: session.Config.ClientID, Issuer: session.Issuer}
	if session.Config.ClientSecret != "" {
		credentials.ClientSecretAuth = &oauthex.ClientSecretAuth{ClientSecret: session.Config.ClientSecret}
	}
	return credentials
}

type oauthSessionState struct {
	mu       sync.Mutex
	ctx      context.Context
	store    MCPAuthStore
	key      string
	revision string
	issuer   string
}

func (s *oauthSessionState) save(config *oauth2.Config, token *oauth2.Token) error {
	if config == nil || token == nil {
		return errors.New("save MCP OAuth credentials: missing OAuth session")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx := s.ctx
	if ctx == nil {
		ctx = context.Background()
	}
	next, err := s.store.SaveMCPOAuth(ctx, s.key, s.revision, kitauth.MCPOAuthSession{Config: *config, Token: *token, Issuer: s.issuer})
	if err != nil {
		if errors.Is(err, kitauth.ErrCredentialsChanged) {
			return fmt.Errorf("%w: OAuth credentials were replaced while saving", droidsmcp.ErrAuthenticationChanged)
		}
		return fmt.Errorf("save MCP OAuth credentials: %w", err)
	}
	s.revision = next
	return nil
}

func (s *oauthSessionState) setIssuer(issuer string) {
	s.mu.Lock()
	s.issuer = issuer
	s.mu.Unlock()
}

func (s *oauthSessionState) clearRejected(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next, err := s.store.DeleteMCPOAuthRevision(ctx, s.key, s.revision)
	if err != nil {
		if errors.Is(err, kitauth.ErrCredentialsChanged) {
			return fmt.Errorf("%w: rejected credential was already replaced", droidsmcp.ErrAuthenticationChanged)
		}
		return err
	}
	s.revision = next
	return nil
}

type recoveringOAuthHandler struct {
	delegate sdkauth.OAuthHandler
	state    *oauthSessionState
	server   string
	// canAuthorize reports whether a user can be asked in a context; nil
	// means one always can.
	canAuthorize func(context.Context) bool

	mu       sync.Mutex
	hadSaved bool
	// discoverFailed is the error that ended authorization of a
	// server/discover request. It answers the initialize request that
	// follows it, and only that one.
	discoverFailed error
}

func (h *recoveringOAuthHandler) TokenSource(ctx context.Context) (oauth2.TokenSource, error) {
	return h.delegate.TokenSource(ctx)
}

// Authorize authorizes the server after request was refused with response.
//
// A client connects by sending server/discover and, when that fails for any
// reason, initialize, and both are refused before authorization. A user who
// declines authorizing the first is not asked again for the second: it fails
// with the same error.
func (h *recoveringOAuthHandler) Authorize(ctx context.Context, request *http.Request, response *http.Response) error {
	h.mu.Lock()
	defer h.mu.Unlock()

	method := mcpRequestMethod(request)
	failed := h.discoverFailed
	h.discoverFailed = nil
	if failed != nil && method == "initialize" {
		response.Body.Close()
		return failed
	}
	err := h.authorize(ctx, request, response)
	if err != nil && method == "server/discover" {
		h.discoverFailed = err
	}
	return err
}

// maxMCPRequestProbeBytes bounds the request body read to find its method.
const maxMCPRequestProbeBytes = 64 << 10

// mcpRequestMethod returns the JSON-RPC method of an MCP request: from its
// Mcp-Method header, which requests at protocol 2026-07-28 and later carry,
// or else from its body. It returns "" when neither names one.
func mcpRequestMethod(request *http.Request) string {
	if method := request.Header.Get("Mcp-Method"); method != "" {
		return method
	}
	if request.GetBody == nil {
		return ""
	}
	body, err := request.GetBody()
	if err != nil {
		return ""
	}
	defer body.Close()
	var message struct {
		Method string `json:"method"`
	}
	if err := json.NewDecoder(io.LimitReader(body, maxMCPRequestProbeBytes)).Decode(&message); err != nil {
		return ""
	}
	return message.Method
}

func (h *recoveringOAuthHandler) authorize(ctx context.Context, request *http.Request, response *http.Response) error {
	// A concurrent request may have completed authorization while this response
	// waited for the single-flight lock. Retry it with the newer token instead of
	// opening a second browser flow.
	if source, err := h.delegate.TokenSource(ctx); err == nil && source != nil {
		if token, tokenErr := source.Token(); tokenErr == nil && token != nil {
			requestToken := strings.TrimPrefix(request.Header.Get("Authorization"), "Bearer ")
			if token.AccessToken != "" && requestToken != token.AccessToken {
				response.Body.Close()
				return nil
			}
		}
	}
	// Keep a rejected credential, and register no client, when no one could
	// authorize a replacement.
	if h.canAuthorize != nil && !h.canAuthorize(ctx) {
		response.Body.Close()
		return needsAuthorization(h.server)
	}
	if h.hadSaved {
		if err := h.state.clearRejected(ctx); err != nil {
			response.Body.Close()
			return fmt.Errorf("discard rejected MCP OAuth credentials: %w", err)
		}
		h.hadSaved = false
	}
	return h.delegate.Authorize(ctx, request, response)
}

func (l *Launcher) fetchAuthorizationCode(ctx context.Context, serverName, authorizationURL string) (*sdkauth.AuthorizationResult, error) {
	if l.oauthTimeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, l.oauthTimeout)
		defer cancel()
	}
	parsedAuthorizationURL, err := url.Parse(authorizationURL)
	if err != nil {
		return nil, fmt.Errorf("parse MCP OAuth authorization URL: %w", err)
	}
	if parsedAuthorizationURL.Scheme != "https" {
		return nil, fmt.Errorf("MCP server %q has an authorization page that is not https", serverName)
	}
	expectedState := parsedAuthorizationURL.Query().Get("state")
	if expectedState == "" {
		return nil, errors.New("MCP OAuth authorization URL is missing state")
	}
	answer, err := l.authorize(ctx, droidsmcp.AuthorizationRequest{Server: serverName, URL: authorizationURL, RedirectURI: oauthRedirectURL})
	if errors.Is(err, droidsmcp.ErrNoAsker) {
		return nil, needsAuthorization(serverName)
	}
	if errors.Is(err, context.DeadlineExceeded) && ctx.Err() != nil {
		return nil, fmt.Errorf("MCP server %q was not authorized within %s", serverName, l.oauthTimeout)
	}
	if err != nil {
		return nil, fmt.Errorf("authorize MCP server %q: %w", serverName, err)
	}
	return parseAuthorizationAnswer(answer, expectedState)
}

// needsAuthorization explains an authorization no user can be asked for.
func needsAuthorization(serverName string) error {
	return fmt.Errorf("MCP server %q needs authorization, which only the session's own conversation can ask the user for", serverName)
}

// parseAuthorizationAnswer reads the URL the browser was redirected to after
// authorization, or its query. A bare code is refused: without the redirect's
// state and issuer, Kit cannot tell which authorization it belongs to.
func parseAuthorizationAnswer(answer, expectedState string) (*sdkauth.AuthorizationResult, error) {
	answer = strings.TrimSpace(answer)
	if answer == "" || len(answer) > maximumCallbackValueBytes {
		return nil, errors.New("OAuth authorization failed: invalid answer")
	}
	if !strings.Contains(answer, "?") && !strings.Contains(answer, "code=") && !strings.Contains(answer, "error=") {
		return nil, errors.New("OAuth authorization failed: paste the whole address the browser ended up at, not only the code")
	}
	rawQuery := answer
	if index := strings.Index(answer, "?"); index >= 0 {
		rawQuery = answer[index+1:]
	}
	rawQuery, _, _ = strings.Cut(rawQuery, "#")
	query, err := url.ParseQuery(rawQuery)
	if err != nil {
		return nil, errors.New("OAuth authorization failed: invalid redirect")
	}
	if state := query.Get("state"); state != expectedState {
		return nil, errors.New("OAuth authorization failed: the redirect is for a different authorization")
	}
	if oauthError := query.Get("error"); oauthError != "" {
		return nil, errors.New("OAuth authorization failed: " + oauthError)
	}
	code := query.Get("code")
	if code == "" {
		return nil, errors.New("OAuth authorization failed: the redirect has no code")
	}
	return &sdkauth.AuthorizationResult{Code: code, State: expectedState, Iss: query.Get("iss")}, nil
}

const maximumCallbackValueBytes = 64 << 10

// LogoutOAuth removes saved credentials for one configured server.
func (l *Launcher) LogoutOAuth(ctx context.Context, serverName, endpoint string) error {
	if l == nil || l.oauthStore == nil {
		return errors.New("MCP OAuth credential store is unavailable")
	}
	if _, err := url.ParseRequestURI(endpoint); err != nil {
		return fmt.Errorf("MCP OAuth endpoint is invalid: %w", err)
	}
	return l.oauthStore.DeleteMCPOAuth(ctx, oauthServerKey(serverName, endpoint))
}
