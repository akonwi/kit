// Package openapi emits the published session OpenAPI contract.
package openapi

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"reflect"
	"slices"
	"strings"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/version"
	"github.com/invopop/jsonschema"
)

type enumValues interface{ EnumValues() []string }
type unionVariants interface {
	UnionVariants() []protocol.UnionVariant
}

// openUnion is a union whose clients skip kinds they don't know (ADR 0072).
type openUnion interface{ OpenUnion() bool }

// Emit returns the deterministic OpenAPI 3.1 session contract.
func Emit() ([]byte, error) {
	return emit(httpapi.Catalog())
}

// emit returns the contract that describes descriptors.
func emit(descriptors []httpapi.Descriptor) ([]byte, error) {
	components := map[string]any{}
	for _, descriptor := range descriptors {
		for _, typ := range []reflect.Type{descriptor.Input, descriptor.Output} {
			if typ == reflect.TypeOf(httpapi.NoBody{}) {
				continue
			}
			if _, err := addTypeSchema(components, typ); err != nil {
				return nil, err
			}
		}
		for _, response := range descriptor.Errors {
			for _, typ := range response.Details {
				if _, err := addTypeSchema(components, typ); err != nil {
					return nil, err
				}
			}
		}
	}
	// jsonschema discovers these unions through parent structs and leaves a
	// placeholder for each: an empty interface for transcript content, and only
	// the common fields for session events. Emit their declared discriminated
	// unions instead.
	for _, union := range []reflect.Type{reflect.TypeFor[protocol.TranscriptContent](), reflect.TypeFor[protocol.SessionEvent]()} {
		if _, err := addTypeSchema(components, union); err != nil {
			return nil, err
		}
	}
	openResponseSchemas(components, descriptors)
	for name, schema := range components {
		components[name] = normalizeSchema(schema)
	}
	paths := map[string]any{}
	errorResponses := map[string]any{}
	for _, descriptor := range descriptors {
		responses, err := operationResponses(descriptor, components, errorResponses)
		if err != nil {
			return nil, err
		}
		operation := map[string]any{
			"operationId": descriptor.ID, "tags": []string{descriptor.Tag},
			"parameters": operationParameters(descriptor), "responses": responses,
			"security": []any{map[string]any{"daemonBearer": []any{}}},
		}
		if descriptor.Unauthenticated {
			operation["security"] = []any{}
		}
		if descriptor.Deprecated {
			operation["deprecated"] = true
		}
		if stream := descriptor.Stream; stream != nil {
			operation["x-kit-stream"] = map[string]any{
				"records": stream.Records, "resumable": stream.Resumable, "maxRecordBytes": stream.MaxRecordBytes,
			}
		}
		if descriptor.Input != reflect.TypeOf(httpapi.NoBody{}) {
			mediaType := descriptor.RequestMediaType
			if mediaType == "" {
				mediaType = "application/json"
			}
			operation["requestBody"] = map[string]any{"required": true, "content": mediaContent(mediaType, schemaRef(descriptor.Input))}
		}
		pathItem, _ := paths[descriptor.Path].(map[string]any)
		if pathItem == nil {
			pathItem = map[string]any{}
			paths[descriptor.Path] = pathItem
		}
		pathItem[strings.ToLower(descriptor.Method)] = operation
	}
	document := map[string]any{
		"openapi": "3.1.0",
		"info":    map[string]any{"title": "Kit Session API", "version": fmt.Sprint(version.SessionProtocolVersion)},
		"paths":   paths,
		"components": map[string]any{
			"securitySchemes": map[string]any{"daemonBearer": map[string]any{"type": "http", "scheme": "bearer"}},
			"schemas":         components,
			"responses":       errorResponses,
		},
	}
	encoded, err := json.MarshalIndent(document, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(encoded, '\n'), nil
}

func operationParameters(descriptor httpapi.Descriptor) []any {
	parameters := []any{}
	if !descriptor.Unauthenticated {
		parameters = append(parameters, map[string]any{"name": httpapi.InstanceHeader, "in": "header", "required": !descriptor.OptionalInstance, "schema": map[string]any{"type": "string"}})
	}
	if !descriptor.NoProtocol {
		parameters = append(parameters, map[string]any{"name": httpapi.ProtocolHeader, "in": "header", "required": true, "schema": map[string]any{"type": "integer", "enum": []int{version.SessionProtocolVersion}}})
	}
	typ := descriptor.Params
	if typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		if name := field.Tag.Get("path"); name != "" {
			parameters = append(parameters, map[string]any{"name": name, "in": "path", "required": true, "schema": map[string]any{"type": "string"}})
			continue
		}
		if raw := field.Tag.Get("query"); raw != "" {
			name, options, _ := strings.Cut(raw, ",")
			if name == "" {
				continue
			}
			parameters = append(parameters, map[string]any{"name": name, "in": "query", "required": !strings.Contains(options, "omitempty"), "schema": parameterSchema(field.Type)})
			continue
		}
		if raw := field.Tag.Get("header"); raw != "" {
			name, options, _ := strings.Cut(raw, ",")
			if name == "" {
				continue
			}
			parameters = append(parameters, map[string]any{"name": name, "in": "header", "required": !strings.Contains(options, "omitempty"), "schema": parameterSchema(field.Type)})
		}
	}
	return parameters
}

func parameterSchema(typ reflect.Type) map[string]any {
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	if typ.Kind() == reflect.Slice {
		return map[string]any{"type": "array", "items": parameterSchema(typ.Elem())}
	}
	if typ.Kind() == reflect.String {
		if enum, ok := reflect.Zero(typ).Interface().(interface{ EnumValues() []string }); ok {
			return map[string]any{"type": "string", "enum": enum.EnumValues()}
		}
	}
	switch typ.Kind() {
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		return map[string]any{"type": "integer"}
	case reflect.Bool:
		return map[string]any{"type": "boolean"}
	default:
		return map[string]any{"type": "string"}
	}
}

// operationResponses describes an operation's responses. Its error responses
// refer to shared entries of errorResponses, so operations that answer a status
// with the same codes share one declaration.
func operationResponses(descriptor httpapi.Descriptor, components, errorResponses map[string]any) (map[string]any, error) {
	mediaTypes := append([]string(nil), descriptor.ResponseMediaTypes...)
	if len(mediaTypes) == 0 {
		mediaType := descriptor.ResponseMediaType
		if mediaType == "" {
			mediaType = "application/json"
		}
		mediaTypes = []string{mediaType}
	}
	content := map[string]any{}
	for _, mediaType := range mediaTypes {
		content[mediaType] = map[string]any{"schema": schemaRef(descriptor.Output)}
	}
	success := map[string]any{"description": "Success", "content": content}
	if descriptor.Output == reflect.TypeOf(httpapi.NoBody{}) {
		success = map[string]any{"description": "Success"}
	}
	if descriptor.Stream != nil {
		// Every record's data line decodes as the payload schema (ADR 0035).
		success = map[string]any{"description": "Server-sent event stream; each record's data is one payload object",
			"content": map[string]any{"text/event-stream": map[string]any{"schema": schemaRef(descriptor.Output)}}}
	}
	headers := responseHeaders(descriptor.ResponseHeaders)
	if headers != nil {
		success["headers"] = headers
	}
	responses := map[string]any{fmt.Sprint(descriptor.Success): success}
	for _, status := range descriptor.AdditionalSuccess {
		responses[fmt.Sprint(status)] = success
	}
	for _, empty := range descriptor.EmptyResponses {
		response := map[string]any{"description": empty.Description}
		if headers != nil {
			response["headers"] = responseHeaders(optional(descriptor.ResponseHeaders))
		}
		responses[fmt.Sprint(empty.Status)] = response
	}
	for _, response := range descriptor.Errors {
		ref, err := errorResponseRef(descriptor.Tag, response, components, errorResponses)
		if err != nil {
			return nil, fmt.Errorf("operation %s status %d: %w", descriptor.ID, response.Status, err)
		}
		responses[fmt.Sprint(response.Status)] = ref
	}
	return responses, nil
}

// errorResponseRef declares an error status's response once in
// errorResponses, named for the variants it carries, and returns a reference
// to it.
func errorResponseRef(tag string, response httpapi.ErrorResponse, components, errorResponses map[string]any) (map[string]any, error) {
	if len(response.Codes) == 0 {
		return nil, errors.New("error response declares no codes")
	}
	schema, err := errorEnvelopeSchema(tag, response, components)
	if err != nil {
		return nil, err
	}
	declared := map[string]any{"description": http.StatusText(response.Status), "content": jsonContent(schema)}
	name := errorResponseName(tag, response)
	if existing, ok := errorResponses[name]; ok {
		if !reflect.DeepEqual(existing, declared) {
			return nil, fmt.Errorf("error response %s is declared with conflicting schemas", name)
		}
	} else {
		errorResponses[name] = declared
	}
	return map[string]any{"$ref": "#/components/responses/" + name}, nil
}

// errorResponseName joins the names of a response's error variants, in the
// order it declares them, without their Error suffix.
func errorResponseName(tag string, response httpapi.ErrorResponse) string {
	names := make([]string, 0, len(response.Codes))
	for _, code := range uniqueCodes(response.Codes) {
		_, hasDetails := response.Details[code]
		names = append(names, strings.TrimSuffix(errorVariantName(tag, code, hasDetails), "Error"))
	}
	return strings.Join(names, "Or")
}

// uniqueCodes returns codes without repeats, in their first order.
func uniqueCodes(codes []httpapi.ErrorCode) []httpapi.ErrorCode {
	unique := make([]httpapi.ErrorCode, 0, len(codes))
	for _, code := range codes {
		if !slices.Contains(unique, code) {
			unique = append(unique, code)
		}
	}
	return unique
}

// responseHeaders projects declared headers onto OpenAPI header objects, or
// returns nil when there are none.
func responseHeaders(declared []httpapi.ResponseHeader) map[string]any {
	if len(declared) == 0 {
		return nil
	}
	headers := map[string]any{}
	for _, header := range declared {
		headers[header.Name] = map[string]any{"description": header.Description, "required": header.Required, "schema": map[string]any{"type": "string"}}
	}
	return headers
}

// optional returns the headers with none required, as an empty response
// carries only some of a success response's headers.
func optional(declared []httpapi.ResponseHeader) []httpapi.ResponseHeader {
	result := make([]httpapi.ResponseHeader, len(declared))
	for i, header := range declared {
		header.Required = false
		result[i] = header
	}
	return result
}

func jsonContent(schema any) map[string]any { return mediaContent("application/json", schema) }

func mediaContent(mediaType string, schema any) map[string]any {
	return map[string]any{mediaType: map[string]any{"schema": schema}}
}

// errorEnvelopeSchema publishes every error status as a union of shared,
// per-code variant schemas discriminated by code (ADR 0034).
func errorEnvelopeSchema(tag string, response httpapi.ErrorResponse, components map[string]any) (map[string]any, error) {
	codes := uniqueCodes(response.Codes)
	variants := make([]any, 0, len(codes))
	mapping := make(map[string]any, len(codes))
	for _, code := range codes {
		details, hasDetails := response.Details[code]
		if hasDetails {
			if _, err := addTypeSchema(components, details); err != nil {
				return nil, err
			}
		}
		name := errorVariantName(tag, code, hasDetails)
		variant := errorVariantSchema(code, details, hasDetails)
		if existing, ok := components[name]; ok {
			if !reflect.DeepEqual(existing, variant) {
				return nil, fmt.Errorf("error variant %s is declared with conflicting schemas", name)
			}
		} else {
			components[name] = variant
		}
		ref := "#/components/schemas/" + name
		variants = append(variants, map[string]any{"$ref": ref})
		mapping[string(code)] = ref
	}
	errorSchema := map[string]any{"oneOf": variants, "discriminator": map[string]any{"propertyName": "code", "mapping": mapping}}
	return map[string]any{"type": "object", "required": []string{"error"},
		"properties": map[string]any{"error": errorSchema}}, nil
}

func errorVariantSchema(code httpapi.ErrorCode, details reflect.Type, hasDetails bool) map[string]any {
	required := []string{"code", "message"}
	properties := map[string]any{
		"code":    map[string]any{"type": "string", "enum": []string{string(code)}},
		"message": map[string]any{"type": "string", "minLength": 1, "maxLength": 1024},
	}
	if hasDetails {
		required = append(required, "details")
		properties["details"] = schemaRef(details)
	}
	return map[string]any{"type": "object", "required": required, "properties": properties}
}

// errorVariantName names generic codes without a prefix and always prefixes
// domain codes with their operation tag unless the code already begins with it.
// A generic code that carries details is a domain use of that code.
func errorVariantName(tag string, code httpapi.ErrorCode, hasDetails bool) string {
	name := pascal(string(code))
	if hasDetails || !httpapi.IsGenericErrorCode(code) {
		if !strings.HasPrefix(string(code), tag+"_") {
			name = pascal(tag) + name
		}
	}
	return name + "Error"
}

func pascal(value string) string {
	var name strings.Builder
	for _, part := range strings.FieldsFunc(value, func(r rune) bool { return r == '_' || r == '-' || r == '.' }) {
		name.WriteString(strings.ToUpper(part[:1]) + part[1:])
	}
	return name.String()
}

func schemaRef(typ reflect.Type) map[string]any {
	return map[string]any{"$ref": "#/components/schemas/" + schemaName(typ)}
}
func schemaName(typ reflect.Type) string {
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	return typ.Name()
}

// openResponseSchemas lets clients ignore members they don't know in anything
// the server sends (ADR 0095): every schema a response, error, or stream record
// reaches stops forbidding additional properties. A schema only requests reach
// keeps forbidding them, because the server rejects unknown request members.
func openResponseSchemas(components map[string]any, descriptors []httpapi.Descriptor) {
	// Only the server sends transcript content and session events.
	roots := []string{schemaName(reflect.TypeFor[protocol.TranscriptContent]()), schemaName(reflect.TypeFor[protocol.SessionEvent]())}
	for _, descriptor := range descriptors {
		if descriptor.Output != reflect.TypeOf(httpapi.NoBody{}) {
			roots = append(roots, schemaName(descriptor.Output))
		}
		for _, response := range descriptor.Errors {
			for _, typ := range response.Details {
				roots = append(roots, schemaName(typ))
			}
		}
	}
	reached := map[string]bool{}
	for len(roots) > 0 {
		name := roots[len(roots)-1]
		roots = roots[:len(roots)-1]
		if reached[name] {
			continue
		}
		reached[name] = true
		roots = append(roots, schemaRefs(components[name])...)
	}
	for name := range reached {
		allowAdditionalProperties(components[name])
	}
}

// schemaRefs lists the component schemas a schema refers to.
func schemaRefs(value any) []string {
	var names []string
	switch value := value.(type) {
	case map[string]any:
		for key, child := range value {
			if ref, ok := child.(string); ok && key == "$ref" {
				names = append(names, strings.TrimPrefix(ref, "#/components/schemas/"))
			} else {
				names = append(names, schemaRefs(child)...)
			}
		}
	case []any:
		for _, child := range value {
			names = append(names, schemaRefs(child)...)
		}
	}
	return names
}

// allowAdditionalProperties removes every additionalProperties: false from a
// schema and the schemas nested in it.
func allowAdditionalProperties(value any) {
	switch value := value.(type) {
	case map[string]any:
		if forbidden, ok := value["additionalProperties"].(bool); ok && !forbidden {
			delete(value, "additionalProperties")
		}
		for _, child := range value {
			allowAdditionalProperties(child)
		}
	case []any:
		for _, child := range value {
			allowAdditionalProperties(child)
		}
	}
}

// normalizeSchema replaces boolean JSON Schema nodes with object equivalents.
// Swift OpenAPI Generator accepts only mapping schema nodes, while an empty
// object remains the OpenAPI 3.1 equivalent of the permissive true schema.
func normalizeSchema(value any) any {
	if allowed, ok := value.(bool); ok {
		if allowed {
			return map[string]any{}
		}
		return map[string]any{"not": map[string]any{}}
	}
	schema, ok := value.(map[string]any)
	if !ok {
		return value
	}
	if encoding, ok := schema["contentEncoding"].(string); ok && encoding == "base64" {
		delete(schema, "contentEncoding")
		schema["format"] = "byte"
	}
	if types, ok := schema["type"].([]any); ok {
		var nonNull []any
		nullable := false
		for _, typ := range types {
			if typ == "null" {
				nullable = true
			} else {
				nonNull = append(nonNull, typ)
			}
		}
		if nullable && len(nonNull) == 1 {
			schema["type"], schema["nullable"] = nonNull[0], true
		}
	}
	for _, key := range []string{"properties", "patternProperties", "$defs"} {
		if children, ok := schema[key].(map[string]any); ok {
			for name, child := range children {
				children[name] = normalizeSchema(child)
			}
		}
	}
	for _, key := range []string{"items", "not", "if", "then", "else"} {
		if child, exists := schema[key]; exists {
			schema[key] = normalizeSchema(child)
		}
	}
	if child, ok := schema["additionalProperties"].(map[string]any); ok {
		schema["additionalProperties"] = normalizeSchema(child)
	}
	for _, key := range []string{"allOf", "anyOf", "oneOf", "prefixItems"} {
		if children, ok := schema[key].([]any); ok {
			for index, child := range children {
				children[index] = normalizeSchema(child)
			}
		}
	}
	return schema
}

func addTypeSchema(components map[string]any, typ reflect.Type) (string, error) {
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	if err := rejectNullPointers(typ, map[reflect.Type]bool{}); err != nil {
		return "", err
	}
	return addCheckedTypeSchema(components, typ)
}

// addCheckedTypeSchema adds the schema of a non-pointer type whose pointer
// fields have already been checked.
func addCheckedTypeSchema(components map[string]any, typ reflect.Type) (string, error) {
	name := schemaName(typ)
	// Reflection can add a placeholder definition for a union before it is
	// encountered directly. Replace that placeholder with its declared union
	// schema rather than returning the incomplete reflected object.
	if union, ok := reflect.New(typ).Elem().Interface().(unionVariants); ok {
		return addUnionSchema(components, name, typ, union.UnionVariants())
	}
	if _, exists := components[name]; exists {
		return name, nil
	}
	reflector := jsonschema.Reflector{}
	reflected := reflector.ReflectFromType(typ)
	encoded, err := json.Marshal(reflected)
	if err != nil {
		return "", err
	}
	var root map[string]any
	if err := json.Unmarshal(encoded, &root); err != nil {
		return "", err
	}
	root = normalizeSchema(root).(map[string]any)
	definitions, _ := root["$defs"].(map[string]any)
	for definitionName, definition := range definitions {
		// A reflected definition of a union is only its placeholder; keep the
		// declared union already emitted under that name.
		if existing, ok := components[definitionName].(map[string]any); ok && existing["oneOf"] != nil {
			continue
		}
		components[definitionName] = definition
	}
	var schema map[string]any
	if ref, ok := root["$ref"].(string); ok {
		definitionName := strings.TrimPrefix(ref, "#/$defs/")
		schema, _ = components[definitionName].(map[string]any)
		if definitionName != name {
			components[name] = schema
		}
	} else {
		schema = root
		components[name] = schema
	}
	for _, component := range components {
		rewriteRefs(component)
	}
	patchSchema(components, schema, typ)
	return name, nil
}

// addUnionSchema publishes a discriminated union (ADR 0032) as a oneOf of named
// variant schemas with a kind discriminator mapping. Each variant is complete:
// the union's common fields, the kind's payload fields, and kind constrained to
// the variant's value.
func addUnionSchema(components map[string]any, name string, union reflect.Type, variants []protocol.UnionVariant) (string, error) {
	common, commonRequired, err := unionCommonSchema(components, union)
	if err != nil {
		return "", err
	}
	refs := make([]any, 0, len(variants))
	mapping := make(map[string]any, len(variants))
	for _, variant := range variants {
		typ := reflect.TypeOf(variant.Payload)
		var variantName string
		if _, codec := union.FieldByName("Payload"); codec {
			if err := rejectUnionPayloadNullPointers(typ); err != nil {
				return "", err
			}
			variantName, err = addCheckedTypeSchema(components, typ)
		} else {
			variantName, err = addTypeSchema(components, typ)
		}
		if err != nil {
			return "", err
		}
		schema, _ := components[variantName].(map[string]any)
		properties, _ := schema["properties"].(map[string]any)
		if properties == nil {
			properties = map[string]any{}
			schema["properties"] = properties
		}
		for member, property := range common {
			if existing, ok := properties[member]; ok && !reflect.DeepEqual(existing, property) {
				return "", fmt.Errorf("%s variant %s redeclares common member %s", name, variantName, member)
			}
			properties[member] = cloneSchema(property)
		}
		properties["kind"] = map[string]any{"type": "string", "enum": []string{variant.Kind}}
		required := append([]string(nil), commonRequired...)
		for _, member := range append(requiredValues(schema), "kind") {
			if !contains(required, member) {
				required = append(required, member)
			}
		}
		schema["required"] = required
		ref := "#/components/schemas/" + variantName
		refs = append(refs, map[string]any{"$ref": ref})
		mapping[variant.Kind] = ref
	}
	schema := map[string]any{"oneOf": refs, "discriminator": map[string]any{"propertyName": "kind", "mapping": mapping}}
	if open, ok := reflect.New(union).Elem().Interface().(openUnion); ok && open.OpenUnion() {
		schema["x-kit-open-union"] = true
	}
	components[name] = schema
	return name, nil
}

// unionCommonSchema returns the property schemas and required members of the
// fields a union shares across kinds. Only a union that keeps its kind data in
// an untagged Payload has common fields: every other JSON field of the struct.
func unionCommonSchema(components map[string]any, union reflect.Type) (map[string]any, []string, error) {
	payload, ok := union.FieldByName("Payload")
	if !ok || union.Kind() != reflect.Struct || payload.Tag.Get("json") != "-" {
		return nil, nil, nil
	}
	reflector := jsonschema.Reflector{DoNotReference: true}
	encoded, err := json.Marshal(reflector.ReflectFromType(union))
	if err != nil {
		return nil, nil, err
	}
	var schema map[string]any
	if err := json.Unmarshal(encoded, &schema); err != nil {
		return nil, nil, err
	}
	schema = normalizeSchema(schema).(map[string]any)
	rewriteRefs(schema)
	patchSchema(components, schema, union)
	properties, _ := schema["properties"].(map[string]any)
	for member, property := range properties {
		if _, nested := property.(map[string]any)["properties"]; nested {
			return nil, nil, fmt.Errorf("%s common member %s must be a scalar", union.Name(), member)
		}
	}
	return properties, requiredValues(schema), nil
}

// cloneSchema deep-copies a JSON schema value so variants do not share nodes.
func cloneSchema(value any) any {
	switch value := value.(type) {
	case map[string]any:
		copied := make(map[string]any, len(value))
		for key, child := range value {
			copied[key] = cloneSchema(child)
		}
		return copied
	case []any:
		copied := make([]any, len(value))
		for index, child := range value {
			copied[index] = cloneSchema(child)
		}
		return copied
	case []string:
		return append([]string(nil), value...)
	default:
		return value
	}
}

func requiredValues(schema map[string]any) []string {
	if values, ok := schema["required"].([]string); ok {
		return append([]string(nil), values...)
	}
	if values, ok := schema["required"].([]any); ok {
		result := make([]string, 0, len(values))
		for _, value := range values {
			if text, ok := value.(string); ok {
				result = append(result, text)
			}
		}
		return result
	}
	return nil
}

func contains(values []string, target string) bool {
	for _, value := range values {
		if value == target {
			return true
		}
	}
	return false
}

// rejectNullPointers fails emission for a pointer field that would encode a
// nil value as null. Optional contract fields are omitted when absent, never
// null (ADR 0031), so every pointer field must be omitempty or omitzero.
func rejectNullPointers(typ reflect.Type, seen map[reflect.Type]bool) error {
	for {
		switch typ.Kind() {
		case reflect.Pointer, reflect.Slice, reflect.Array, reflect.Map:
			typ = typ.Elem()
			continue
		}
		break
	}
	if typ.Kind() != reflect.Struct || seen[typ] {
		return nil
	}
	seen[typ] = true
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		jsonName, options, _ := strings.Cut(field.Tag.Get("json"), ",")
		if jsonName == "-" && options == "" {
			continue
		}
		if field.Anonymous && jsonName == "" {
			// Promoted fields; a nil embedded pointer contributes nothing.
			if err := rejectNullPointers(field.Type, seen); err != nil {
				return err
			}
			continue
		}
		if !field.IsExported() {
			continue
		}
		if field.Type.Kind() == reflect.Pointer && !hasTagOption(options, "omitempty") && !hasTagOption(options, "omitzero") {
			return fmt.Errorf("%s.%s: pointer field must be omitempty or omitzero; optional contract fields are omitted, never null", typ.Name(), field.Name)
		}
		if err := rejectNullPointers(field.Type, seen); err != nil {
			return err
		}
	}
	return nil
}

// rejectUnionPayloadNullPointers checks the nested types of a payload of a
// codec-backed union (one that keeps its kind data in a Payload field) like
// rejectNullPointers. The payload's own pointer members may be required: the
// union's codec refuses to encode a nil required member and omits an absent
// optional one, so neither is ever null.
func rejectUnionPayloadNullPointers(typ reflect.Type) error {
	seen := map[reflect.Type]bool{typ: true}
	for i := 0; i < typ.NumField(); i++ {
		if field := typ.Field(i); field.IsExported() {
			if err := rejectNullPointers(field.Type, seen); err != nil {
				return err
			}
		}
	}
	return nil
}

func hasTagOption(options, option string) bool {
	for options != "" {
		var current string
		current, options, _ = strings.Cut(options, ",")
		if current == option {
			return true
		}
	}
	return false
}

func rewriteRefs(value any) {
	switch value := value.(type) {
	case map[string]any:
		if ref, ok := value["$ref"].(string); ok {
			value["$ref"] = strings.Replace(ref, "#/$defs/", "#/components/schemas/", 1)
		}
		delete(value, "$schema")
		delete(value, "$id")
		delete(value, "$defs")
		delete(value, "not")
		delete(value, "allOf")
		for _, child := range value {
			rewriteRefs(child)
		}
	case []any:
		for _, child := range value {
			rewriteRefs(child)
		}
	}
}

func patchSchema(components map[string]any, schema map[string]any, typ reflect.Type) {
	if _, ok := schema["required"].([]any); ok {
		schema["required"] = requiredValues(schema)
	}
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	if typ.Kind() == reflect.Slice || typ.Kind() == reflect.Array {
		elem := typ.Elem()
		for elem.Kind() == reflect.Pointer {
			elem = elem.Elem()
		}
		if union, ok := reflect.New(elem).Elem().Interface().(unionVariants); ok && elem.Name() == "SubagentLiveEvent" {
			name, err := addUnionSchema(components, schemaName(elem), elem, union.UnionVariants())
			if err == nil {
				schema["items"] = map[string]any{"$ref": "#/components/schemas/" + name}
			}
			return
		}
		return
	}
	if typ == reflect.TypeOf(json.RawMessage{}) {
		for key := range schema {
			delete(schema, key)
		}
		return
	}
	if typ.Kind() == reflect.Int64 {
		schema["format"] = "int64"
	}
	if typ.Kind() == reflect.Uint64 {
		schema["format"], schema["minimum"] = "uint64", 0
	}
	if typ.Kind() == reflect.Uint32 {
		schema["format"], schema["minimum"] = "uint32", 0
	}
	if enum, ok := reflect.New(typ).Elem().Interface().(enumValues); ok {
		values := enum.EnumValues()
		schema["enum"] = values
	}
	if typ.PkgPath() == "github.com/akonwi/kit/api/contract" && typ.Name() == "ScratchpadRevision" {
		for key := range schema {
			delete(schema, key)
		}
		schema["type"] = "string"
		schema["pattern"] = `^[1-9][0-9]*$`
		return
	}
	if typ.Kind() != reflect.Struct {
		return
	}
	if typ.PkgPath() == "github.com/akonwi/kit/api/contract" && typ.Name() == "ScratchpadErrorDetails" {
		schema["required"] = []string{"scratchpad"}
	}
	properties, _ := schema["properties"].(map[string]any)
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		jsonName, options, _ := strings.Cut(field.Tag.Get("json"), ",")
		if jsonName == "" {
			jsonName = field.Name
		}
		if jsonName == "-" {
			continue
		}
		if field.Type == reflect.TypeOf(json.RawMessage{}) {
			properties[jsonName] = map[string]any{}
			continue
		}
		property, _ := properties[jsonName].(map[string]any)
		if property == nil {
			continue
		}
		target := property
		if ref, ok := property["$ref"].(string); ok {
			target, _ = components[strings.TrimPrefix(ref, "#/components/schemas/")].(map[string]any)
		}
		if target != nil {
			patchSchema(components, target, field.Type)
		}
		base := field.Type
		for base.Kind() == reflect.Pointer {
			base = base.Elem()
		}
		if (base.Kind() == reflect.Slice || base.Kind() == reflect.Map) && options != "omitempty" {
			// Collection fields without omitempty have explicit zero values on the
			// wire. Publish them as required, non-null collections rather than
			// allowing an absent or null collection.
			delete(property, "nullable")
			if types, ok := property["type"].([]any); ok {
				nonNull := types[:0]
				for _, value := range types {
					if value != "null" {
						nonNull = append(nonNull, value)
					}
				}
				if len(nonNull) == 1 {
					property["type"] = nonNull[0]
				} else {
					property["type"] = nonNull
				}
			}
			required := requiredValues(schema)
			if !contains(required, jsonName) {
				schema["required"] = append(required, jsonName)
			}
		}
	}
	if typ == reflect.TypeFor[protocol.SessionCatalogChanged]() {
		// Use a singleton enum: the conformance validator does not support const.
		properties["changed"].(map[string]any)["enum"] = []bool{true}
	}
	if typ.PkgPath() == "github.com/akonwi/kit/api/contract" && typ.Name() == "ModelCatalog" {
		// Collection items are not patched, so the catalog publishes its
		// capabilities' open model API grammar.
		capability, _ := components["ModelCapability"].(map[string]any)
		capabilityProperties, _ := capability["properties"].(map[string]any)
		if api, ok := capabilityProperties["api"].(map[string]any); ok {
			api["pattern"] = protocol.ModelAPIPattern
		}
	}
}

// SchemaForTesting emits one post-processed component schema for focused tests.
func SchemaForTesting(typ reflect.Type) (map[string]any, error) {
	components := map[string]any{}
	name, err := addTypeSchema(components, typ)
	if err != nil {
		return nil, err
	}
	schema, _ := components[name].(map[string]any)
	return schema, nil
}
