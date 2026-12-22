package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

type testInput struct {
	Name string `json:"name"`
}
type testOutput struct {
	Value string `json:"value"`
}

type testTransport func(context.Context, string, string, io.Reader, bool) (*http.Response, error)

func (fn testTransport) DoSessionRequest(ctx context.Context, method, path string, body io.Reader, jsonBody bool) (*http.Response, error) {
	return fn(ctx, method, path, body, jsonBody)
}

func TestCatalogHasUniqueOperationsAndRoutes(t *testing.T) {
	ids, routes := map[string]bool{}, map[string]bool{}
	for _, operation := range Catalog() {
		route := operation.Method + " " + operation.Path
		if operation.ID == "" || ids[operation.ID] {
			t.Fatalf("duplicate or empty operation id %q", operation.ID)
		}
		if routes[route] {
			t.Fatalf("duplicate catalog route %q", route)
		}
		ids[operation.ID], routes[route] = true, true
	}
}

func TestHandleBindsPathAndStrictlyDecodes(t *testing.T) {
	op := Operation[SessionPath, testInput, testOutput]{ID: "test", Method: http.MethodPut, Path: "/items/{sessionID}", Success: http.StatusCreated}
	mux := http.NewServeMux()
	sentinel := errors.New("passthrough")
	var gotErr error
	Handle(mux, ServeOptions{MaxRequestBytes: 1024, WriteError: func(w http.ResponseWriter, err error) { gotErr = err; http.Error(w, "error", http.StatusTeapot) }}, op,
		func(_ context.Context, params SessionPath, input testInput) (testOutput, error) {
			if params.SessionID != "a/b" || input.Name != "kit" {
				t.Fatalf("params/input = %+v %+v", params, input)
			}
			return testOutput{}, sentinel
		})
	request := httptest.NewRequest(http.MethodPut, "/items/a%2Fb", strings.NewReader(`{"name":"kit"}`))
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	if !errors.Is(gotErr, sentinel) || response.Code != http.StatusTeapot {
		t.Fatalf("error/status = %v/%d", gotErr, response.Code)
	}

	request = httptest.NewRequest(http.MethodPut, "/items/id", strings.NewReader(`{"name":"kit","extra":true}`))
	response = httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	var apiErr *APIError
	if !errors.As(gotErr, &apiErr) || apiErr.Code != string(ErrorInvalidRequest) || response.Code != http.StatusTeapot {
		t.Fatalf("strict decode = %v/%d", gotErr, response.Code)
	}
}

func TestDecodeOperationErrorUsesDeclaredStatusCodesAndTypedDetails(t *testing.T) {
	body := []byte(`{"error":{"code":"scratchpad_revision_conflict","message":"scratchpad revision conflict","details":{"scratchpad":{"ownerSessionId":"session_0123456789abcdef0123456789abcdef","content":"shared","revision":"2","updatedAt":"2026-03-23T12:34:56Z"}}}}`)
	err := DecodeOperationError(UpdateScratchpad, http.StatusConflict, body)
	var apiErr *APIError
	var scratchErr *protocol.ScratchpadError
	if !errors.As(err, &apiErr) || !errors.As(err, &scratchErr) || apiErr.CurrentScratchpad == nil || apiErr.CurrentScratchpad.Content != "shared" {
		t.Fatalf("typed conflict = %#v", err)
	}
	if details, ok := apiErr.TypedDetails.(protocol.ScratchpadErrorDetails); !ok || details.Scratchpad == nil {
		t.Fatalf("typed details = %#v", apiErr.TypedDetails)
	}
	if err := DecodeOperationError(UpdateScratchpad, http.StatusConflict, []byte(`{"error":{"code":"conflict","message":"wrong code"}}`)); errors.As(err, &apiErr) {
		t.Fatalf("accepted drifted operation error: %#v", err)
	}
	if err := DecodeOperationError(UpdateScratchpad, http.StatusUpgradeRequired, []byte(`{"error":{"code":"protocol_mismatch","message":"session protocol mismatch"}}`)); !errors.As(err, &apiErr) || !apiErr.IncompatibleDaemon() {
		t.Fatalf("protocol mismatch = %#v", err)
	}
}

func TestDecodeOperationErrorRejectsMalformedScratchpadErrors(t *testing.T) {
	record := `{"ownerSessionId":"session_0123456789abcdef0123456789abcdef","content":"shared","revision":"2","updatedAt":"2026-03-23T12:34:56Z"`
	for _, test := range []struct {
		name   string
		status int
		body   string
	}{
		{"missing conflict record", http.StatusConflict, `{"error":{"code":"scratchpad_revision_conflict","message":"scratchpad revision conflict","details":{}}}`},
		{"omitted conflict details", http.StatusConflict, `{"error":{"code":"scratchpad_revision_conflict","message":"scratchpad revision conflict"}}`},
		{"undeclared status for code", http.StatusBadRequest, `{"error":{"code":"scratchpad_revision_conflict","message":"scratchpad revision conflict","details":{"scratchpad":` + record + `}}}}`},
		{"legacy string body", http.StatusServiceUnavailable, `{"error":"scratchpad unavailable"}`},
	} {
		t.Run(test.name, func(t *testing.T) {
			err := DecodeOperationError(UpdateScratchpad, test.status, []byte(test.body))
			var apiError *APIError
			if err == nil || errors.As(err, &apiError) {
				t.Fatalf("malformed error decoded as %#v", err)
			}
		})
	}
}

func TestLegacyDecoderAcceptsCommonPreRoutingErrors(t *testing.T) {
	for _, test := range []struct {
		status int
		code   ErrorCode
	}{
		{http.StatusMisdirectedRequest, ErrorInvalidHost},
		{http.StatusForbidden, ErrorForbidden},
		{http.StatusUnauthorized, ErrorUnauthorized},
		{http.StatusConflict, ErrorInstanceMismatch},
		{http.StatusUpgradeRequired, ErrorProtocolMismatch},
	} {
		err := DecodeError(test.status, []byte(fmt.Sprintf(`{"error":{"code":%q,"message":"rejected"}}`, test.code)))
		var apiErr *APIError
		if !errors.As(err, &apiErr) || apiErr.Code != string(test.code) || apiErr.StatusCode != test.status {
			t.Fatalf("DecodeError(%s) = %#v", test.code, err)
		}
	}
}

// TestDecodeOperationErrorIgnoresUnknownMembers keeps errors readable when a
// later server adds members to them (ADR 0095).
func TestDecodeOperationErrorIgnoresUnknownMembers(t *testing.T) {
	record := `{"ownerSessionId":"session_0123456789abcdef0123456789abcdef","content":"shared","revision":"2","updatedAt":"2026-03-23T12:34:56Z"`
	for _, test := range []struct {
		name   string
		status int
		body   string
		want   APIError
	}{
		{"unknown envelope member", http.StatusServiceUnavailable, `{"error":{"code":"scratchpad_unavailable","message":"scratchpad unavailable","hint":"retry"},"trace":"t"}`,
			APIError{StatusCode: http.StatusServiceUnavailable, Code: "scratchpad_unavailable", Message: "scratchpad unavailable"}},
		{"details on code without details", http.StatusServiceUnavailable, `{"error":{"code":"scratchpad_unavailable","message":"scratchpad unavailable","details":{"unexpected":"value"}}}`,
			APIError{StatusCode: http.StatusServiceUnavailable, Code: "scratchpad_unavailable", Message: "scratchpad unavailable"}},
		{"unknown record member", http.StatusConflict, `{"error":{"code":"scratchpad_revision_conflict","message":"scratchpad revision conflict","details":{"scratchpad":` + record + `,"unexpected":true},"extra":1}}}`,
			APIError{StatusCode: http.StatusConflict, Code: "scratchpad_revision_conflict", Message: "scratchpad revision conflict"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			var apiErr *APIError
			if err := DecodeOperationError(UpdateScratchpad, test.status, []byte(test.body)); !errors.As(err, &apiErr) ||
				apiErr.StatusCode != test.want.StatusCode || apiErr.Code != test.want.Code || apiErr.Message != test.want.Message {
				t.Fatalf("decoded error = %#v; want %#v", err, test.want)
			}
			if test.status == http.StatusConflict && (apiErr.CurrentScratchpad == nil || apiErr.CurrentScratchpad.Content != "shared") {
				t.Fatalf("conflict scratchpad = %#v", apiErr.CurrentScratchpad)
			}
		})
	}
}

func TestCallEscapesPathDecodesAndPassesErrors(t *testing.T) {
	op := Operation[SessionPath, testInput, testOutput]{ID: "test", Method: http.MethodPut, Path: "/items/{sessionID}", Success: http.StatusOK,
		Errors: []ErrorResponse{{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}}}}
	transport := testTransport(func(_ context.Context, method, path string, body io.Reader, jsonBody bool) (*http.Response, error) {
		encoded, _ := io.ReadAll(body)
		if method != http.MethodPut || path != "/items/a%2Fb" || !jsonBody || string(encoded) != `{"name":"kit"}` {
			t.Fatalf("request = %s %s %t %s", method, path, jsonBody, encoded)
		}
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(`{"value":"ok"}`))}, nil
	})
	output, err := Call(t.Context(), transport, op, SessionPath{SessionID: "a/b"}, testInput{Name: "kit"})
	if err != nil || output.Value != "ok" {
		t.Fatalf("Call = %+v, %v", output, err)
	}

	transport = func(context.Context, string, string, io.Reader, bool) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusNotFound, Body: io.NopCloser(strings.NewReader(`{"error":{"code":"not_found","message":"missing"}}`))}, nil
	}
	_, err = Call(t.Context(), transport, op, SessionPath{}, testInput{})
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.StatusCode != http.StatusNotFound || apiErr.Code != string(ErrorNotFound) || apiErr.Message != "missing" {
		t.Fatalf("error = %#v", err)
	}

	transport = func(context.Context, string, string, io.Reader, bool) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(`{"value":"ok","extra":1}`))}, nil
	}
	// A response member this client doesn't know is ignored (ADR 0095).
	if output, err := Call(t.Context(), transport, op, SessionPath{}, testInput{}); err != nil || output != (testOutput{Value: "ok"}) {
		t.Fatalf("Call with an unknown response member = %+v, %v", output, err)
	}
}

func TestCallBoundsRequestsAndBuffersCompleteResponses(t *testing.T) {
	op := Operation[SessionPath, testInput, testOutput]{ID: "test", Method: http.MethodPut, Path: "/items/{sessionID}", Success: http.StatusOK,
		Errors: []ErrorResponse{{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}}}}
	respond := func(status int, body string) testTransport {
		return func(context.Context, string, string, io.Reader, bool) (*http.Response, error) {
			return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body))}, nil
		}
	}
	large := strings.Repeat("x", 16<<20)
	if output, err := Call(t.Context(), respond(http.StatusOK, `{"value":"`+large+`"}`), op, SessionPath{SessionID: "a"}, testInput{Name: "kit"}); err != nil || output.Value != large {
		t.Fatalf("large response = %d value bytes, %v", len(output.Value), err)
	}
	_, err := Call(t.Context(), respond(http.StatusNotFound, `{"error":{"code":"not_found","message":"missing"}}`+strings.Repeat(" ", 16<<20)), op, SessionPath{SessionID: "a"}, testInput{Name: "kit"})
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Code != string(ErrorNotFound) || apiErr.Message != "missing" {
		t.Fatalf("large error body = %v", err)
	}

	called := false
	transport := testTransport(func(context.Context, string, string, io.Reader, bool) (*http.Response, error) {
		called = true
		return nil, errors.New("unexpected request")
	})
	_, err = Call(t.Context(), transport, op, SessionPath{SessionID: "a"}, testInput{Name: strings.Repeat("x", MaxRequestBytes)})
	if err == nil || !strings.Contains(err.Error(), "exceeds") || called {
		t.Fatalf("oversized request error = %v, transport called = %t", err, called)
	}
}

func TestWriteErrorWritesRendererSafeBoundedMessage(t *testing.T) {
	response := httptest.NewRecorder()
	WriteError(response, NewAPIError(http.StatusConflict, ErrorConflict, "busy\x1b[2J "+strings.Repeat("x", protocol.MaxErrorMessageBytes), nil))
	var body struct {
		Error struct{ Code, Message string } `json:"error"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	want := protocol.SanitizeErrorMessage("busy\x1b[2J "+strings.Repeat("x", protocol.MaxErrorMessageBytes), "")
	if response.Code != http.StatusConflict || body.Error.Code != string(ErrorConflict) || body.Error.Message != want ||
		!strings.HasPrefix(want, "busy [2J xxx") || !strings.HasSuffix(want, "x…") || len(want) != protocol.MaxErrorMessageBytes {
		t.Fatalf("written error = %d %q %q (%d bytes)", response.Code, body.Error.Code, body.Error.Message, len(body.Error.Message))
	}

	response = httptest.NewRecorder()
	WriteError(response, NewAPIError(http.StatusNotFound, ErrorNotFound, "\n", nil))
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil || body.Error.Message != "Not Found" {
		t.Fatalf("blank message fallback = %q, %v", body.Error.Message, err)
	}
}

func TestDecodeOperationErrorAcceptsLongMessages(t *testing.T) {
	long := strings.Repeat("x", 64<<10)
	err := DecodeOperationError(UpdateScratchpad, http.StatusUpgradeRequired, []byte(`{"error":{"code":"protocol_mismatch","message":"`+long+`"}}`))
	var apiErr *APIError
	if !errors.As(err, &apiErr) || !apiErr.IncompatibleDaemon() || apiErr.Message != long {
		t.Fatalf("long operation error = %T", err)
	}
	for _, message := range []string{"", "a\x1b[31mb"} {
		if err := DecodeOperationError(UpdateScratchpad, http.StatusUpgradeRequired, []byte(`{"error":{"code":"protocol_mismatch","message":"`+strings.ReplaceAll(message, "\x1b", `\u001b`)+`"}}`)); errors.As(err, &apiErr) {
			t.Fatalf("accepted unsafe message %q", message)
		}
	}
}

func TestAnUnroutedNotFoundIsAnOperationTheServerDoesNotServe(t *testing.T) {
	if err := DecodeOperationError(DownloadFile, http.StatusNotFound, []byte("404 page not found\n")); !errors.Is(err, ErrOperationNotServed) {
		t.Fatalf("unrouted 404 = %v", err)
	}
	declared := DecodeOperationError(DownloadFile, http.StatusNotFound, []byte(`{"error":{"code":"not_found","message":"file does not exist"}}`))
	var apiError *APIError
	if !errors.As(declared, &apiError) || apiError.Code != "not_found" || errors.Is(declared, ErrOperationNotServed) {
		t.Fatalf("declared 404 = %v", declared)
	}
	if err := DecodeOperationError(DownloadFile, http.StatusNotFound, []byte(`{"error":{}}`)); errors.Is(err, ErrOperationNotServed) {
		t.Fatalf("a malformed JSON error is not an unrouted request: %v", err)
	}
}

func TestDecodeOperationErrorCarriesTheCompactionFailureReason(t *testing.T) {
	for _, op := range []func(int, []byte) error{
		func(status int, body []byte) error { return DecodeOperationError(CompactSession, status, body) },
		func(status int, body []byte) error { return DecodeOperationError(ConfigureSession, status, body) },
	} {
		var apiErr *APIError
		err := op(http.StatusUnprocessableEntity, []byte(`{"error":{"code":"compaction_failed","message":"context compaction failed","details":{"reason":"not_adaptable"}}}`))
		if !errors.As(err, &apiErr) || apiErr.Code != string(ErrorCompactionFailed) ||
			apiErr.TypedDetails != (protocol.CompactionFailedErrorDetails{Reason: protocol.CompactionFailureNotAdaptable}) {
			t.Fatalf("decoded compaction failure = %#v", err)
		}
		for name, body := range map[string]string{
			"undeclared reason": `{"error":{"code":"compaction_failed","message":"context compaction failed","details":{"reason":"disk_full"}}}`,
			"missing reason":    `{"error":{"code":"compaction_failed","message":"context compaction failed","details":{}}}`,
			"omitted details":   `{"error":{"code":"compaction_failed","message":"context compaction failed"}}`,
			"generic code":      `{"error":{"code":"unprocessable","message":"context compaction failed"}}`,
		} {
			if err := op(http.StatusUnprocessableEntity, []byte(body)); errors.As(err, &apiErr) {
				t.Errorf("%s: accepted %#v", name, apiErr)
			}
		}
	}
}

// Protocol 53 decoders from v0.77.0 do not know the new optional submit
// argument. Refusal must happen at decoding, before any prompt side effect.
func TestOldSubmitSchemaRejectsScopedSendBeforeDispatch(t *testing.T) {
	type oldPromptInput struct {
		Text          string   `json:"text"`
		AttachmentIDs []string `json:"attachmentIds,omitempty"`
		AnnotationIDs []uint64 `json:"annotationIds,omitempty"`
	}
	old := Operation[SessionPath, oldPromptInput, protocol.PromptSubmission]{ID: "oldSubmit", Method: SubmitPrompt.Method, Path: SubmitPrompt.Path, Success: SubmitPrompt.Success}
	mux := http.NewServeMux()
	calls := 0
	Handle(mux, ServeOptions{WriteError: func(w http.ResponseWriter, err error) {
		var got *APIError
		if !errors.As(err, &got) || got.Code != string(ErrorInvalidRequest) {
			t.Fatalf("old error: %v", err)
		}
		http.Error(w, err.Error(), http.StatusBadRequest)
	}}, old, func(context.Context, SessionPath, oldPromptInput) (protocol.PromptSubmission, error) {
		calls++
		return protocol.PromptSubmission{}, nil
	})
	path := strings.ReplaceAll(old.Path, "{sessionID}", "session_test")
	for _, test := range []struct {
		input      protocol.PromptInput
		wantStatus int
		wantCalls  int
	}{
		{protocol.PromptInput{Text: "new direction", DeclineInteractionID: "interaction_0123456789abcdef0123456789abcdef"}, http.StatusBadRequest, 0},
		{protocol.PromptInput{Text: "plain message"}, http.StatusAccepted, 1},
	} {
		body, err := json.Marshal(test.input)
		if err != nil {
			t.Fatal(err)
		}
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, httptest.NewRequest(old.Method, path, strings.NewReader(string(body))))
		if response.Code != test.wantStatus || calls != test.wantCalls {
			t.Fatalf("status/calls = %d/%d, want %d/%d", response.Code, calls, test.wantStatus, test.wantCalls)
		}
	}
}
