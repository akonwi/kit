//go:build darwin || linux

package mcpruntime

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	droidsmcp "github.com/akonwi/kit/droids/mcp"
	kitauth "github.com/akonwi/kit/internal/auth"
)

// issuerServer is an MCP server and its authorization server, which names
// itself in the authorization response (RFC 9207) without advertising that
// it does, as some servers do.
func issuerServer(t *testing.T) *httptest.Server {
	t.Helper()
	var server *httptest.Server
	mux := http.NewServeMux()
	writeJSON := func(w http.ResponseWriter, value any) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(value)
	}
	mux.HandleFunc("/.well-known/oauth-protected-resource/mcp", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, map[string]any{"resource": server.URL + "/mcp", "authorization_servers": []string{server.URL}})
	})
	mux.HandleFunc("/.well-known/oauth-authorization-server", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, map[string]any{
			"issuer": server.URL, "authorization_endpoint": server.URL + "/authorize", "token_endpoint": server.URL + "/token",
			"registration_endpoint": server.URL + "/register", "response_types_supported": []string{"code"},
			"grant_types_supported": []string{"authorization_code", "refresh_token"}, "code_challenge_methods_supported": []string{"S256"},
			"token_endpoint_auth_methods_supported": []string{"none"},
		})
	})
	mux.HandleFunc("/register", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusCreated)
		writeJSON(w, map[string]any{"client_id": "kit-client", "redirect_uris": []string{oauthRedirectURL}, "token_endpoint_auth_method": "none"})
	})
	mux.HandleFunc("/token", func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err != nil || r.Form.Get("code") != "granted" {
			http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
			return
		}
		writeJSON(w, map[string]any{"access_token": "access", "token_type": "Bearer", "refresh_token": "refresh", "expires_in": 3600})
	})
	server = httptest.NewTLSServer(mux)
	t.Cleanup(server.Close)
	return server
}

// authorizeWith asks the server's user to authorize, answering with a
// redirect that names issuer, and returns the result and what was saved.
func authorizeWith(t *testing.T, server *httptest.Server, issuer string) (error, kitauth.MCPOAuthRecord) {
	t.Helper()
	store := &memoryMCPAuthStore{}
	launcher, err := NewLauncher(t.Context(), WithMCPAuthStore(store))
	if err != nil {
		t.Fatal(err)
	}
	launcher.canAuthorize = func(context.Context) bool { return true }
	launcher.authorize = func(_ context.Context, request droidsmcp.AuthorizationRequest) (string, error) {
		page, err := url.Parse(request.URL)
		if err != nil {
			return "", err
		}
		return oauthRedirectURL + "?code=granted&state=" + url.QueryEscape(page.Query().Get("state")) + "&iss=" + url.QueryEscape(issuer), nil
	}
	endpoint := server.URL + "/mcp"
	handler, err := launcher.oauthHandler(t.Context(), "rex", endpoint, server.Client())
	if err != nil {
		t.Fatal(err)
	}
	request, _ := http.NewRequest(http.MethodPost, endpoint, nil)
	response := &http.Response{
		StatusCode: http.StatusUnauthorized, Request: request, Body: io.NopCloser(strings.NewReader("")),
		Header: http.Header{"Www-Authenticate": {`Bearer resource_metadata="` + server.URL + `/.well-known/oauth-protected-resource/mcp"`}},
	}
	err = handler.Authorize(t.Context(), request, response)
	return err, store.records[oauthServerKey("rex", endpoint)]
}

func TestAnAuthorizationServerMayNameItselfWithoutAdvertisingIt(t *testing.T) {
	server := issuerServer(t)
	err, saved := authorizeWith(t, server, server.URL)
	if err != nil {
		t.Fatal(err)
	}
	if !saved.Found || saved.Session.Token.AccessToken != "access" || saved.Session.Issuer != server.URL {
		t.Fatalf("saved = %#v", saved)
	}
}

func TestAnAuthorizationResponseNamingAnotherIssuerIsRefused(t *testing.T) {
	server := issuerServer(t)
	err, saved := authorizeWith(t, server, "https://elsewhere.example")
	if err == nil || !strings.Contains(err.Error(), "does not match expected issuer") {
		t.Fatalf("authorization = %v, want the issuer refused", err)
	}
	if saved.Found {
		t.Fatalf("saved = %#v, want nothing", saved)
	}
}
