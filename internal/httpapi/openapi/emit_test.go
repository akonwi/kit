package openapi

import (
	"encoding/json"
	"net/http"
	"os"
	"reflect"
	"sort"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

type trickyEnum string

func (trickyEnum) EnumValues() []string { return []string{"one", "two"} }

type trickySchema struct {
	Items []string        `json:"items"`
	Count uint64          `json:"count"`
	Raw   json.RawMessage `json:"raw"`
	Kind  trickyEnum      `json:"kind"`
}

func TestNestedSubagentLiveEventIsDiscriminatedUnion(t *testing.T) {
	encoded, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	var document map[string]any
	if err := json.Unmarshal(encoded, &document); err != nil {
		t.Fatal(err)
	}
	components := document["components"].(map[string]any)["schemas"].(map[string]any)
	schema := components["SubagentLiveEvent"].(map[string]any)
	discriminator, _ := schema["discriminator"].(map[string]any)
	variants, _ := schema["oneOf"].([]any)
	if discriminator["propertyName"] != "kind" || len(variants) != 10 {
		t.Fatalf("SubagentLiveEvent schema = %#v, want closed ten-variant kind union", schema)
	}
}

func TestSessionEventIsDiscriminatedUnionOfCompleteVariants(t *testing.T) {
	encoded, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	var document map[string]any
	if err := json.Unmarshal(encoded, &document); err != nil {
		t.Fatal(err)
	}
	components := document["components"].(map[string]any)["schemas"].(map[string]any)
	union := components["SessionEvent"].(map[string]any)
	discriminator, _ := union["discriminator"].(map[string]any)
	mapping, _ := discriminator["mapping"].(map[string]any)
	variants := (protocol.SessionEvent{}).UnionVariants()
	if discriminator["propertyName"] != "kind" || len(union["oneOf"].([]any)) != len(variants) || len(mapping) != len(variants) {
		t.Fatalf("SessionEvent schema = %#v, want a %d-variant kind union", union, len(variants))
	}
	for _, variant := range variants {
		name := reflect.TypeOf(variant.Payload).Name()
		if mapping[variant.Kind] != "#/components/schemas/"+name {
			t.Fatalf("kind %q maps to %v, want %s", variant.Kind, mapping[variant.Kind], name)
		}
		schema := components[name].(map[string]any)
		properties := schema["properties"].(map[string]any)
		required, _ := schema["required"].([]any)
		if _, closed := schema["additionalProperties"]; closed || !reflect.DeepEqual(required[:3], []any{"streamId", "sequence", "sessionId"}) || required[len(required)-1] != "kind" {
			t.Fatalf("%s = %#v, want an open variant requiring the common identity and kind", name, schema)
		}
		if !reflect.DeepEqual(properties["kind"], map[string]any{"type": "string", "enum": []any{variant.Kind}}) {
			t.Fatalf("%s kind = %#v", name, properties["kind"])
		}
		if !reflect.DeepEqual(properties["sequence"], map[string]any{"type": "integer", "format": "int64"}) || !reflect.DeepEqual(properties["turnId"], map[string]any{"type": "string"}) {
			t.Fatalf("%s common members = %#v", name, properties)
		}
	}
	contextChanged := components["ContextChangedEvent"].(map[string]any)
	if !reflect.DeepEqual(contextChanged["required"], []any{"streamId", "sequence", "sessionId", "contextWindow", "kind"}) {
		t.Fatalf("ContextChangedEvent required = %#v, want contextTokens optional because the wire omits zero", contextChanged["required"])
	}
}

func TestDocumentIsCurrent(t *testing.T) {
	document, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	committed, err := os.ReadFile("../../../api/kit-session.openapi.json")
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(document, committed) {
		t.Fatal("api/kit-session.openapi.json is stale; run go run ./internal/httpapi/openapi/cmd/emit")
	}
}

func TestSchemaPostProcessing(t *testing.T) {
	schema, err := SchemaForTesting(reflect.TypeOf(trickySchema{}))
	if err != nil {
		t.Fatal(err)
	}
	properties := schema["properties"].(map[string]any)
	items := properties["items"].(map[string]any)
	if items["type"] != "array" || items["nullable"] != nil {
		t.Fatalf("slice schema = %#v", items)
	}
	if required, _ := schema["required"].([]string); !contains(required, "items") {
		t.Fatalf("required = %#v", required)
	}
	count := properties["count"].(map[string]any)
	if count["format"] != "uint64" || count["minimum"] != 0 {
		t.Fatalf("uint64 schema = %#v", count)
	}
	raw := properties["raw"].(map[string]any)
	if len(raw) != 0 {
		t.Fatalf("RawMessage schema = %#v", raw)
	}
	kind := properties["kind"].(map[string]any)
	if !reflect.DeepEqual(kind["enum"], []string{"one", "two"}) {
		t.Fatalf("enum = %#v", kind["enum"])
	}
}

func TestErrorVariantNames(t *testing.T) {
	for _, test := range []struct {
		tag        string
		code       httpapi.ErrorCode
		hasDetails bool
		want       string
	}{
		{"scratchpad", httpapi.ErrorInstanceMismatch, false, "InstanceMismatchError"},
		{"workspace", httpapi.ErrorNotFound, false, "NotFoundError"},
		{"workspace", httpapi.ErrorNotFound, true, "WorkspaceNotFoundError"},
		{"scratchpad", "scratchpad_revision_conflict", true, "ScratchpadRevisionConflictError"},
		{"scratchpad", "scratchpad_unavailable", false, "ScratchpadUnavailableError"},
		{"diff", "stale_workspace", true, "DiffStaleWorkspaceError"},
		{"annotation", "stale_workspace", false, "AnnotationStaleWorkspaceError"},
	} {
		if got := errorVariantName(test.tag, test.code, test.hasDetails); got != test.want {
			t.Errorf("errorVariantName(%q, %q, %v) = %q, want %q", test.tag, test.code, test.hasDetails, got, test.want)
		}
	}
}

func TestErrorStatusesAreUnionsOfSharedVariants(t *testing.T) {
	encoded, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	type errorUnion struct {
		OneOf         []map[string]string `json:"oneOf"`
		Discriminator struct {
			PropertyName string            `json:"propertyName"`
			Mapping      map[string]string `json:"mapping"`
		} `json:"discriminator"`
	}
	var document struct {
		Paths map[string]map[string]struct {
			Responses map[string]struct {
				Ref string `json:"$ref"`
			} `json:"responses"`
		} `json:"paths"`
		Components struct {
			Responses map[string]struct {
				Description string `json:"description"`
				Content     map[string]struct {
					Schema struct {
						Properties struct {
							Error errorUnion `json:"error"`
						} `json:"properties"`
					} `json:"schema"`
				} `json:"content"`
			} `json:"responses"`
		} `json:"components"`
	}
	if err := json.Unmarshal(encoded, &document); err != nil {
		t.Fatal(err)
	}
	scratchpad := document.Paths["/v1/sessions/{sessionID}/scratchpad"]
	unionOf := func(method, status string) (map[string]string, []map[string]string, string) {
		name, ok := strings.CutPrefix(scratchpad[method].Responses[status].Ref, "#/components/responses/")
		if !ok {
			t.Fatalf("%s %s = %q, want a shared error response", method, status, scratchpad[method].Responses[status].Ref)
		}
		union := document.Components.Responses[name].Content["application/json"].Schema.Properties.Error
		return union.Discriminator.Mapping, union.OneOf, union.Discriminator.PropertyName
	}
	ref := func(name string) string { return "#/components/schemas/" + name }
	for _, method := range []string{"get", "put"} {
		mapping, oneOf, property := unionOf(method, "404")
		if property != "code" || !reflect.DeepEqual(mapping, map[string]string{"not_found": ref("NotFoundError")}) ||
			!reflect.DeepEqual(oneOf, []map[string]string{{"$ref": ref("NotFoundError")}}) {
			t.Fatalf("%s 404 union = %v %v %q", method, mapping, oneOf, property)
		}
	}
	mapping, _, _ := unionOf("put", "400")
	if want := map[string]string{"invalid_request": ref("InvalidRequestError"), "scratchpad_invalid_content": ref("ScratchpadInvalidContentError")}; !reflect.DeepEqual(mapping, want) {
		t.Fatalf("put 400 mapping = %v, want %v", mapping, want)
	}
	mapping, _, _ = unionOf("get", "409")
	if want := map[string]string{"instance_mismatch": ref("InstanceMismatchError"), "scratchpad_migration_required": ref("ScratchpadMigrationRequiredError"), "scratchpad_unsupported": ref("ScratchpadUnsupportedError")}; !reflect.DeepEqual(mapping, want) {
		t.Fatalf("get 409 mapping = %v, want %v", mapping, want)
	}
	// Every operation answers 421 the same way, so all of them share one
	// declaration of it.
	for path, item := range document.Paths {
		for method, operation := range item {
			if got := operation.Responses["421"].Ref; got != "#/components/responses/InvalidHost" {
				t.Fatalf("%s %s 421 = %q, want the shared InvalidHost response", method, path, got)
			}
		}
	}
	if description := document.Components.Responses["InvalidHost"].Description; description != "Misdirected Request" {
		t.Fatalf("InvalidHost description = %q, want the status text", description)
	}
}

func TestErrorResponsesAreSharedByVariants(t *testing.T) {
	components, errorResponses := map[string]any{}, map[string]any{}
	conflict := httpapi.ErrorResponse{Status: http.StatusConflict, Codes: []httpapi.ErrorCode{httpapi.ErrorConflict, "stale_workspace", httpapi.ErrorInstanceMismatch}}
	first, err := errorResponseRef("diff", conflict, components, errorResponses)
	if err != nil {
		t.Fatal(err)
	}
	second, err := errorResponseRef("diff", conflict, components, errorResponses)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"$ref": "#/components/responses/ConflictOrDiffStaleWorkspaceOrInstanceMismatch"}
	if !reflect.DeepEqual(first, want) || !reflect.DeepEqual(second, want) || len(errorResponses) != 1 {
		t.Fatalf("refs = %v %v, responses = %v; want both %v and one declaration", first, second, errorResponses, want)
	}
	// Another tag's code with the same name is another variant, and so another
	// response.
	if ref, err := errorResponseRef("workspace", conflict, components, errorResponses); err != nil ||
		!reflect.DeepEqual(ref, map[string]any{"$ref": "#/components/responses/ConflictOrWorkspaceStaleWorkspaceOrInstanceMismatch"}) {
		t.Fatalf("workspace ref = %v, %v", ref, err)
	}
	if len(errorResponses) != 2 {
		t.Fatalf("responses = %v, want two declarations", errorResponses)
	}
}

func TestErrorResponseWithRepeatedCodeListsItOnce(t *testing.T) {
	components, errorResponses := map[string]any{}, map[string]any{}
	repeated := httpapi.ErrorResponse{Status: http.StatusServiceUnavailable, Codes: []httpapi.ErrorCode{httpapi.ErrorUnavailable, httpapi.ErrorUnavailable}}
	ref, err := errorResponseRef("annotations", repeated, components, errorResponses)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(ref, map[string]any{"$ref": "#/components/responses/Unavailable"}) {
		t.Fatalf("ref = %v, want the Unavailable response", ref)
	}
	schema := errorResponses["Unavailable"].(map[string]any)["content"].(map[string]any)["application/json"].(map[string]any)["schema"].(map[string]any)
	union := schema["properties"].(map[string]any)["error"].(map[string]any)
	if want := []any{map[string]any{"$ref": "#/components/schemas/UnavailableError"}}; !reflect.DeepEqual(union["oneOf"], want) {
		t.Fatalf("oneOf = %v, want %v", union["oneOf"], want)
	}
}

func TestConflictingErrorResponseIsRejected(t *testing.T) {
	components, errorResponses := map[string]any{}, map[string]any{}
	if _, err := errorResponseRef("sessions", httpapi.ErrorResponse{Status: http.StatusConflict, Codes: []httpapi.ErrorCode{httpapi.ErrorConflict}}, components, errorResponses); err != nil {
		t.Fatal(err)
	}
	_, err := errorResponseRef("sessions", httpapi.ErrorResponse{Status: http.StatusUnprocessableEntity, Codes: []httpapi.ErrorCode{httpapi.ErrorConflict}}, components, errorResponses)
	if err == nil || err.Error() != "error response Conflict is declared with conflicting schemas" {
		t.Fatalf("conflicting declaration error = %v", err)
	}
	if _, err := errorResponseRef("sessions", httpapi.ErrorResponse{Status: http.StatusConflict}, components, errorResponses); err == nil || err.Error() != "error response declares no codes" {
		t.Fatalf("codeless declaration error = %v", err)
	}
}

func TestConflictingErrorVariantIsRejected(t *testing.T) {
	components := map[string]any{}
	withoutDetails := httpapi.ErrorResponse{Status: 409, Codes: []httpapi.ErrorCode{"stale_workspace"}}
	if _, err := errorEnvelopeSchema("diff", withoutDetails, components); err != nil {
		t.Fatal(err)
	}
	withDetails := httpapi.ErrorResponse{Status: 409, Codes: []httpapi.ErrorCode{"stale_workspace"},
		Details: map[httpapi.ErrorCode]reflect.Type{"stale_workspace": reflect.TypeOf(map[string]string{})}}
	_, err := errorEnvelopeSchema("diff", withDetails, components)
	if err == nil || err.Error() != "error variant DiffStaleWorkspaceError is declared with conflicting schemas" {
		t.Fatalf("conflicting declaration error = %v", err)
	}
}

func TestStreamOperationPublishesPayloadAndStreamExtension(t *testing.T) {
	encoded, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	var document struct {
		Paths map[string]map[string]struct {
			OperationID string          `json:"operationId"`
			Tags        []string        `json:"tags"`
			Stream      json.RawMessage `json:"x-kit-stream"`
			Responses   map[string]struct {
				Ref     string `json:"$ref"`
				Content map[string]struct {
					Schema map[string]any `json:"schema"`
				} `json:"content"`
			} `json:"responses"`
		} `json:"paths"`
		Components struct {
			Schemas   map[string]json.RawMessage `json:"schemas"`
			Responses map[string]struct {
				Content map[string]struct {
					Schema map[string]any `json:"schema"`
				} `json:"content"`
			} `json:"responses"`
		} `json:"components"`
	}
	if err := json.Unmarshal(encoded, &document); err != nil {
		t.Fatal(err)
	}
	stream := document.Paths["/v1/sessions/{sessionID}/vcs/events"]["get"]
	if stream.OperationID != "streamSessionVCS" || !reflect.DeepEqual(stream.Tags, []string{"vcs"}) {
		t.Fatalf("operation = %q %v", stream.OperationID, stream.Tags)
	}
	var extension map[string]any
	if err := json.Unmarshal(stream.Stream, &extension); err != nil || !reflect.DeepEqual(extension, map[string]any{
		"records": []any{"vcs.status"}, "resumable": false, "maxRecordBytes": float64(65536),
	}) {
		t.Fatalf("x-kit-stream = %s", stream.Stream)
	}
	success := stream.Responses["200"].Content
	if len(success) != 1 || !reflect.DeepEqual(success["text/event-stream"].Schema, map[string]any{"$ref": "#/components/schemas/SessionVCSStatus"}) {
		t.Fatalf("200 content = %#v", success)
	}
	statuses := make([]string, 0, len(stream.Responses))
	for status, response := range stream.Responses {
		statuses = append(statuses, status)
		if status == "200" {
			continue
		}
		name, shared := strings.CutPrefix(response.Ref, "#/components/responses/")
		if !shared || document.Components.Responses[name].Content["application/json"].Schema == nil {
			t.Fatalf("%s = %q, want a shared JSON error response", status, response.Ref)
		}
	}
	sort.Strings(statuses)
	if want := []string{"200", "400", "401", "403", "404", "409", "421", "426", "429", "500", "503"}; !reflect.DeepEqual(statuses, want) {
		t.Fatalf("statuses = %v, want %v", statuses, want)
	}
	read := document.Paths["/v1/sessions/{sessionID}/vcs"]["get"]
	if read.OperationID != "getSessionVCS" || read.Stream != nil ||
		!reflect.DeepEqual(read.Responses["200"].Content["application/json"].Schema, map[string]any{"$ref": "#/components/schemas/SessionVCSStatus"}) {
		t.Fatalf("read operation = %+v", read)
	}
	for _, name := range []string{"SessionVCSStatus", "VCSStatus", "VCSHead", "GitHubPullRequest", "CapacityExceededError", "UnavailableError", "ConflictError"} {
		if document.Components.Schemas[name] == nil {
			t.Fatalf("component %s is missing", name)
		}
	}
}

type pointerLeaf struct {
	Note *string `json:"note"`
}

type optionalPointers struct {
	Note    *string      `json:"note,omitempty"`
	Leaf    *pointerLeaf `json:"-"`
	Zero    *int         `json:"zero,omitzero"`
	Items   []string     `json:"items"`
	skipped *string
}

type embeddedOptional struct {
	*optionalPointers
	Name string `json:"name"`
}

type nullPointer struct {
	Count *int `json:"count"`
}

type nestedNullPointer struct {
	Leaves []pointerLeaf `json:"leaves,omitempty"`
}

type embeddedNullPointer struct {
	pointerLeaf
}

func TestOptionalPointerFieldsAreOmitted(t *testing.T) {
	for _, value := range []any{optionalPointers{}, embeddedOptional{}} {
		schema, err := SchemaForTesting(reflect.TypeOf(value))
		if err != nil {
			t.Fatalf("%T: %v", value, err)
		}
		properties := schema["properties"].(map[string]any)
		if _, ok := properties["note"]; !ok {
			t.Fatalf("%T properties = %#v", value, properties)
		}
	}
	schema, _ := SchemaForTesting(reflect.TypeOf(optionalPointers{}))
	if !reflect.DeepEqual(schema["required"], []string{"items"}) {
		t.Fatalf("required = %#v, want only items", schema["required"])
	}
}

func TestNullablePointerFieldsAreRejected(t *testing.T) {
	const rule = "pointer field must be omitempty or omitzero; optional contract fields are omitted, never null"
	for _, test := range []struct {
		typ  reflect.Type
		want string
	}{
		{reflect.TypeOf(nullPointer{}), "nullPointer.Count: " + rule},
		{reflect.TypeOf(nestedNullPointer{}), "pointerLeaf.Note: " + rule},
		{reflect.TypeOf(embeddedNullPointer{}), "pointerLeaf.Note: " + rule},
	} {
		if _, err := SchemaForTesting(test.typ); err == nil || err.Error() != test.want {
			t.Fatalf("%s: err = %v, want %q", test.typ, err, test.want)
		}
	}
}

func TestDocumentEmitsTranscriptContentUnion(t *testing.T) {
	t.Parallel()
	document, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		Components struct {
			Schemas map[string]map[string]any `json:"schemas"`
		} `json:"components"`
	}
	if err := json.Unmarshal(document, &decoded); err != nil {
		t.Fatal(err)
	}
	schema := decoded.Components.Schemas["TranscriptContent"]
	variants, ok := schema["oneOf"].([]any)
	if !ok || len(variants) != 7 {
		t.Fatalf("oneOf = %#v; want seven variants", schema["oneOf"])
	}
	discriminator, _ := schema["discriminator"].(map[string]any)
	if discriminator["propertyName"] != "kind" {
		t.Fatalf("discriminator = %#v", discriminator)
	}
}

func TestSchemaForTestingEmitsTranscriptContentUnion(t *testing.T) {
	t.Parallel()
	schema, err := SchemaForTesting(reflect.TypeFor[protocol.TranscriptContent]())
	if err != nil {
		t.Fatalf("SchemaForTesting() error = %v", err)
	}
	variants, ok := schema["oneOf"].([]any)
	if !ok || len(variants) != 7 {
		t.Fatalf("oneOf = %#v; want seven variants", schema["oneOf"])
	}
	discriminator, _ := schema["discriminator"].(map[string]any)
	if discriminator["propertyName"] != "kind" {
		t.Fatalf("discriminator = %#v", discriminator)
	}
	mapping, _ := discriminator["mapping"].(map[string]any)
	if len(mapping) != 7 || mapping["toolCall"] == nil || mapping["promptCommand"] == nil {
		t.Fatalf("mapping = %#v", mapping)
	}
}

func TestDownloadPublishesHeadersAndEmptyResponses(t *testing.T) {
	document, err := Emit()
	if err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		Paths map[string]map[string]struct {
			Responses map[string]struct {
				Content map[string]any            `json:"content"`
				Headers map[string]map[string]any `json:"headers"`
			} `json:"responses"`
		} `json:"paths"`
	}
	if err := json.Unmarshal(document, &decoded); err != nil {
		t.Fatal(err)
	}
	item := decoded.Paths["/v1/sessions/{sessionID}/files/content"]
	get, head := item["get"], item["head"]
	for _, status := range []string{"200", "206"} {
		response := get.Responses[status]
		if _, ok := response.Content["application/octet-stream"]; !ok || len(response.Content) != 1 {
			t.Fatalf("GET %s content = %#v, want application/octet-stream only", status, response.Content)
		}
		if response.Headers["X-Kit-File-Path"]["required"] != true || response.Headers["ETag"]["required"] != false {
			t.Fatalf("GET %s headers = %#v", status, response.Headers)
		}
	}
	if response := head.Responses["200"]; response.Content != nil || response.Headers["X-Kit-Session-ID"]["required"] != true {
		t.Fatalf("HEAD 200 = %#v, want headers and no content", response)
	}
	for _, operation := range []string{"get", "head"} {
		for _, status := range []string{"304", "412", "416"} {
			response := item[operation].Responses[status]
			if response.Content != nil || response.Headers["ETag"] == nil || response.Headers["X-Kit-File-Path"]["required"] != false {
				t.Fatalf("%s %s = %#v, want optional headers and no content", operation, status, response)
			}
		}
	}
}

func TestADeprecatedOperationSaysSo(t *testing.T) {
	type deprecationParams struct {
		SessionID string `path:"sessionID"`
	}
	old := httpapi.Operation[deprecationParams, httpapi.NoBody, httpapi.NoBody]{ID: "readOld", Tag: "workspace", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/old", Success: http.StatusNoContent, Deprecated: true}
	current := httpapi.Operation[deprecationParams, httpapi.NoBody, httpapi.NoBody]{ID: "readNew", Tag: "workspace", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/new", Success: http.StatusNoContent}
	document, err := emit([]httpapi.Descriptor{old.Describe(), current.Describe()})
	if err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		Paths map[string]map[string]map[string]any `json:"paths"`
	}
	if err := json.Unmarshal(document, &decoded); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]any{"/v1/sessions/{sessionID}/old": true, "/v1/sessions/{sessionID}/new": nil} {
		if got := decoded.Paths[path]["get"]["deprecated"]; got != want {
			t.Errorf("GET %s deprecated = %v, want %v", path, got, want)
		}
	}
}

type openingParams struct {
	SessionID string `path:"sessionID"`
}

type openingRequest struct {
	Filter openingFilter `json:"filter"`
	Shared openingShared `json:"shared"`
}

type openingFilter struct {
	Text string `json:"text"`
}

type openingShared struct {
	Name string `json:"name"`
}

type openingResponse struct {
	Item   openingItem       `json:"item"`
	Shared openingShared     `json:"shared"`
	Counts map[string]uint64 `json:"counts"`
}

type openingItem struct {
	Label string `json:"label"`
}

type openingErrorDetails struct {
	Item openingItem `json:"item"`
}

// TestResponseSchemasAllowUnknownMembers keeps the published contract to ADR
// 0095: everything the server sends tolerates members a client doesn't know,
// at every depth, while a schema only requests use stays closed.
func TestResponseSchemasAllowUnknownMembers(t *testing.T) {
	operation := httpapi.Operation[openingParams, openingRequest, openingResponse]{ID: "openItem", Tag: "workspace", Method: http.MethodPost, Path: "/v1/sessions/{sessionID}/items", Success: http.StatusOK,
		Errors: []httpapi.ErrorResponse{{Status: http.StatusConflict, Codes: []httpapi.ErrorCode{"workspace_conflict"}, Details: map[httpapi.ErrorCode]reflect.Type{"workspace_conflict": reflect.TypeFor[openingErrorDetails]()}}}}
	document, err := emit([]httpapi.Descriptor{operation.Describe()})
	if err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		Components struct {
			Schemas   map[string]map[string]any `json:"schemas"`
			Responses map[string]struct {
				Content map[string]struct {
					Schema map[string]any `json:"schema"`
				} `json:"content"`
			} `json:"responses"`
		} `json:"components"`
	}
	if err := json.Unmarshal(document, &decoded); err != nil {
		t.Fatal(err)
	}
	closed := map[string]bool{}
	for name, schema := range decoded.Components.Schemas {
		if forbidden, ok := schema["additionalProperties"].(bool); ok && !forbidden {
			closed[name] = true
		}
	}
	if want := map[string]bool{"openingRequest": true, "openingFilter": true}; !reflect.DeepEqual(closed, want) {
		t.Fatalf("closed schemas = %v; want %v", closed, want)
	}
	if counts := decoded.Components.Schemas["openingResponse"]["properties"].(map[string]any)["counts"].(map[string]any); !reflect.DeepEqual(counts["additionalProperties"], map[string]any{"type": "integer"}) {
		t.Fatalf("map member = %#v; want its value schema kept", counts)
	}
	for name, response := range decoded.Components.Responses {
		if _, closed := response.Content["application/json"].Schema["additionalProperties"]; closed {
			t.Fatalf("error response %s = %#v; want an open envelope", name, response)
		}
	}
	if _, closed := decoded.Components.Schemas["WorkspaceConflictError"]["additionalProperties"]; closed {
		t.Fatalf("error variant = %#v; want it open", decoded.Components.Schemas["WorkspaceConflictError"])
	}
}
