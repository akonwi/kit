package server

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strconv"
	"testing"

	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/serveraccess"
	"github.com/akonwi/kit/internal/version"
)

func routeTestHandler() http.Handler {
	return newHandler(localHandlerOptions{
		access: serveraccess.NewPolicy([]string{"studio.tail3f2a.ts.net"}, nil), token: "test",
		registry: localdiscovery.Registry{InstanceID: "instance_test"}, sessions: scratchpadWireTestService{},
	})
}

// Every catalogued operation that needs a credential, instance, or protocol
// refuses a request without it.
func TestEverySessionAPIPathNeedsCredentialInstanceAndProtocol(t *testing.T) {
	handler := routeTestHandler()
	parameter := regexp.MustCompile(`\{[^}]+\}`)
	// Each request comes from its own address so the failed-authentication
	// limiter does not answer in place of the check under test.
	requests := 0
	for _, descriptor := range httpapi.Catalog() {
		target := "http://127.0.0.1:7001" + parameter.ReplaceAllString(descriptor.Path, "x")
		t.Run(descriptor.Method+" "+descriptor.Path, func(t *testing.T) {
			check := func(status int, mutate func(*http.Request)) {
				t.Helper()
				request := httptest.NewRequest(descriptor.Method, target, nil)
				requests++
				request.RemoteAddr = fmt.Sprintf("10.0.%d.%d:40000", requests/250, requests%250+1)
				addContractRequestHeaders(request)
				mutate(request)
				response := httptest.NewRecorder()
				handler.ServeHTTP(response, request)
				if response.Code != status {
					t.Fatalf("status = %d, want %d; body = %s", response.Code, status, response.Body.String())
				}
			}
			if descriptor.Unauthenticated {
				return
			}
			check(http.StatusUnauthorized, func(r *http.Request) { r.Header.Del("Authorization") })
			if !descriptor.OptionalInstance {
				check(http.StatusConflict, func(r *http.Request) { r.Header.Del(instanceHeader) })
			}
			if !descriptor.NoProtocol {
				check(http.StatusUpgradeRequired, func(r *http.Request) {
					r.Header.Set(protocolHeader, strconv.Itoa(version.SessionProtocolVersion+1))
				})
			}
		})
	}
}

// Paths outside the session API, including the pairing link's path, need a
// credential and the running instance like any other request, then are not
// found.
func TestPathsOutsideTheAPINeedACredentialAndAreNotFound(t *testing.T) {
	handler := routeTestHandler()
	requests := 0
	for _, target := range []string{"/", "/pair", "/sessions/session_1", "/assets/app.js", "/manifest.webmanifest", "/favicon.ico", "/robots.txt"} {
		t.Run(target, func(t *testing.T) {
			check := func(status int, mutate func(*http.Request)) {
				t.Helper()
				request := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:7001"+target, nil)
				requests++
				request.RemoteAddr = fmt.Sprintf("10.1.0.%d:40000", requests)
				addContractRequestHeaders(request)
				mutate(request)
				response := httptest.NewRecorder()
				handler.ServeHTTP(response, request)
				if response.Code != status {
					t.Fatalf("status = %d, want %d; body = %s", response.Code, status, response.Body.String())
				}
			}
			check(http.StatusUnauthorized, func(r *http.Request) { r.Header.Del("Authorization") })
			check(http.StatusConflict, func(r *http.Request) { r.Header.Del(instanceHeader) })
			check(http.StatusNotFound, func(*http.Request) {})
		})
	}
}
