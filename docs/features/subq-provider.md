# SubQ

SubQ is a built-in API-key provider. Set `SUBQ_API_KEY` on the server or use
Kit's standard provider login to save a key under `subq`. Environment credentials
take precedence over stored credentials; stored key changes take effect without
a server restart.

Select `subq/subq-savant-latest`, `subq/subq-savant-1.4` (preview), or
`subq/subq-savant-1.5` (early access). Availability depends on the account.
The reviewed catalog is available offline. Model refresh uses authenticated
`GET https://api.subq.ai/v1/models` to list only the reviewed Savant models the
key can use; unknown IDs are not assumed to have compatible capabilities.
A successful Snap-only or empty listing advertises no agent models. A failed
listing retains the current catalog. Account listings are not persisted and are
reset to the reviewed catalog when saved credentials change or are removed.
Previously resolved models remain resolvable by namespaced selector for existing
sessions, following the shared registry contract; that does not grant access.

## Protocol and capabilities

Kit uses stateless OpenAI-compatible Chat Completions with SSE streaming,
function tools, and full assistant/tool-result transcript replay. It shares the
Chat Completions adapter with OpenCode, but sends SubQ's own bearer credential,
endpoint, and `x-session-id` cache-affinity header. The SDK config is
`droids.SubQ{APIKey: key}` or `APIKeySource` for rotating keys; `BaseURL` and
`HTTPClient` support private routing and HTTP fixtures.

Savant has a documented 4M-token shared input/output context window. Kit records
that ceiling as the output upper bound, not as a separately guaranteed output
capacity, and normally reserves 32K tokens for output. Reasoning and answer
share that allowance. Supported efforts are `low`, `high`, and `max`; the
provider default is `high`. Reasoning cannot be disabled. Temperature is always
1, so Kit omits temperature instead of sending a value SubQ rejects.

SubQ streams encrypted reasoning separately from visible text. Kit preserves it
as opaque provider metadata and replays it unchanged on later turns; it does not
display ciphertext as thinking. No readable reasoning summary is promised.
Images use inline PNG, JPEG, or WebP in user input, not remote image URLs or
separate uploads. Kit reserves a 24 MiB base64 image budget beneath SubQ's
25 MiB total request limit; large text can still exhaust that total. Context and
tool-result images use the shared placeholder behavior.

SubQ Snap is not exposed: its typed Decisions API is not a chat/tool-agent
protocol. SubQ Responses is not used because its documented function-result
continuation requires the immediately preceding `previous_response_id`, unlike
Kit's durable stateless replay. No server-managed conversation state, built-in
web search, file upload API, or undocumented model capability is enabled.

Cost metadata is unspecified, so Kit does not provide SubQ billing estimates.
The published prices are promotional and distinguish image input from text,
which Kit's single input-price contract cannot represent faithfully. Consult
[SubQ pricing](https://subq.ai/pricing) for billing.

## Official references

- [Models and restrictions](https://docs.subq.ai/markdown/using-the-api/models.md)
- [Chat Completions, streaming, and reasoning replay](https://docs.subq.ai/markdown/endpoints/chat-completions-api.md)
- [Function calling](https://docs.subq.ai/markdown/using-the-api/function-calling.md)
- [Account model listing](https://docs.subq.ai/markdown/endpoints/models-api.md)
- [Responses continuation restrictions](https://docs.subq.ai/markdown/endpoints/responses-api.md)

Implementation tests use synthetic credentials and local HTTP fixtures only.
Live account entitlement and provider interoperability have not been exercised.
