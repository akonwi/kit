# A Google (Gemini) provider for droids: research

This is an exploration, not a decision. It was checked against Kit at
`00e5eb96` (session protocol 51) and against Google's and OpenCode's public
documentation and endpoints on 2026-11-30. The proposal it led to is
[ADR 0077](../adrs/0077-add-a-native-gemini-provider-to-droids.md).

## Summary

- **Gemini models can't be used from Kit today.** OpenCode Zen sells twelve
  Gemini models. The embedded models.dev snapshot lists them under the
  `opencode` provider with `provider.npm = "@ai-sdk/google"` and
  `provider.api = "https://opencode.ai/inference/google/v1beta"`.
  `modelFromCatalog` (`droids/model_catalog.go`) maps only `@ai-sdk/openai`,
  `@ai-sdk/anthropic` and `@ai-sdk/openai-compatible`, so it drops them.
  `OpenCodeModels()` and `OpenCodeGoModels()` return no Gemini model (checked
  with a throwaway test). OpenCode Go lists none.
- **Google has two native APIs.** `generateContent` and
  `streamGenerateContent` are now labelled "legacy, fully supported". The
  **Interactions API** (`POST /v1/interactions`) has been GA in `v1` since
  June 2026 and is "the recommended interface for all new projects … where new
  models and capabilities launch". Both serve every current Gemini text model.
- **OpenCode Zen serves the Interactions API too.** An unauthenticated probe of
  `https://opencode.ai/inference/google/v1beta/interactions` validates the body
  (`model must be a non-empty string`), then returns 401 for a known model and
  "Model is unavailable" for an unknown one. Unknown paths under the same
  prefix return 404. Zen's docs also describe native `generateContent` at
  `…/v1beta/models/{id}`. Interactions on Zen still needs a keyed live test.
- **The OpenAI-compatible endpoint is a poor fit.** It's still beta. Gemini 3
  and 4 reject a function-call history without its thought signature (HTTP
  400). The compat layer carries the signature in
  `tool_calls[].extra_content.google.thought_signature`, which droids' Chat
  adapter (`openCodeChatChunk`) neither parses nor replays. It also returns
  thought summaries only through `extra_body`.
- **Signing in with a Google account through Gemini CLI / Code Assist OAuth is
  explicitly forbidden for third-party tools.** Gemini CLI's
  `docs/resources/tos-privacy.md` says: "Directly accessing the services
  powering Gemini CLI (for example, the Gemini Code Assist service) using
  third-party software … is a violation of applicable terms and policies. Such
  actions may be grounds for suspension or termination of your account." This
  is unlike the Anthropic and Codex sign-ins Kit offers.
- **Thought signatures need no new durable types.** `ThinkingContent`,
  `TextContent` and `ToolCall` already carry an opaque `Signature`, and the
  Interactions API puts signatures only on `thought` steps.

## Surfaces

| Surface | Endpoint and auth | Fit |
| --- | --- | --- |
| Gemini API (AI Studio key) | `generativelanguage.googleapis.com`, `x-goog-api-key`; env `GEMINI_API_KEY` or `GOOGLE_API_KEY` | An API key, like `openai` or `opencode`. Free and paid tiers. On the unpaid tier Google may use prompts and responses to improve its products (Gemini API terms, unpaid services). |
| Vertex AI, now "Gemini Enterprise Agent Platform" | `aiplatform.googleapis.com` per project and region; ADC or a service account (recommended) or an express-mode API key | Serves both APIs. ADC and service accounts need a token minter and a new credential shape in `internal/auth`. GCP terms apply. |
| Google account (Gemini CLI / Code Assist OAuth) | `cloudcode-pa.googleapis.com` with Gemini CLI's OAuth client | Forbidden for third-party software (see above). Not proposed. |

## Models

The `google` provider in models.dev (`npm @ai-sdk/google`, env
`GOOGLE_API_KEY`, `GOOGLE_GENERATIVE_AI_API_KEY`, `GEMINI_API_KEY`) lists 36
entries. Many aren't chat models. models.dev has no API-family field, so a
family allowlist decides what to list, as `openAIResponsesCatalogModel` does:

| Family | Listed models (not deprecated, `tool_call`) | Thinking levels (Interactions `thinking_level`) |
| --- | --- | --- |
| `gemini` | `gemini-4-carbon`, `gemini-4-argon` | low, medium (default), high |
| `gemini` | `gemini-4-neon`, `gemini-4-hydrogen` | low, medium, high (default), xhigh |
| `gemini-flash` | `gemini-3.8-flash`, `gemini-flash-latest` | low, medium, high |
| `gemini-flash` | `gemini-3.6-flash`, `gemini-3-flash-preview` | minimal, low, medium, high |
| `gemini-flash-lite` | `gemini-3.5-flash-lite`, `gemini-flash-lite-latest` | minimal (default), low, medium, high |
| `gemini-flash-lite` | `gemini-2.5-flash-lite` | models.dev: toggle + budget; Interactions: low, medium, high (default off) |
| `gemini-pro` | `gemini-3.1-pro-preview`, `…-customtools`, `gemini-pro-latest` | low, medium, high |
| `gemma` | `gemma-4-31b-it`, `gemma-4-26b-a4b-it` | models.dev: `toggle` only; free; text and image |

The allowlist excludes the `gemini-live*`, `gemini-tts*`, `nano-banana*`,
`gemini-embedding`, `lyria*` and `gemini-deep-research*` families. Deep
Research reports `tool_call: true` but is an Interactions *agent*, not a model.

Facts that matter for droids' `Model`:

- **Context.** models.dev reports `context 1048576` and `output 65536`
  (Carbon and Argon: 32768 for non-streaming hops). Gemini 4 shares one
  1,048,576-token window across input, thinking and output, which matches
  droids' `ContextWindow` ("combined input and output"). Gemini 3 documents a
  separate 1M input and 64K output, so the combined reading is slightly
  conservative there. One request outputs at most 65,536 tokens. Long decode
  (continuation tokens) is out of scope; droids already reserves at most 32K
  by default (`defaultMaxTokens`).
- **Thinking.** `max_output_tokens` covers thinking and output together.
  Gemini 3 and 4 can't turn thinking off. `minimal` is rejected on Gemini 4
  and 3.8 Flash. Changing `thinking_level` invalidates the whole implicit
  cache, but it is allowed mid-conversation.
- **Temperature.** Interactions `v1` `generation_config` has no temperature.
  Google's troubleshooting guide says temperature and top_p are "ignored on
  Gemini 3.6+ and 4" and should stay at the default on earlier Gemini 3.
- **Pricing.** Thinking tokens bill as output. Cached input is 90–95% off,
  with no write surcharge. 3.1 Pro has a price tier above 200K tokens, which
  droids' flat `Cost` can't express; the catalog's base rate applies.
- **Structured output.** Every listed model supports it, but droids'
  `Request` has no response-format field, so it's out of scope.

### Image input

Gemini accepts PNG, JPEG, WebP, HEIC and HEIF. Inline data counts toward the
request size. The image guide says 20 MB per request; the newer file-input
guide says 100 MB per payload. A request can carry up to 3,600 images. Images
are tiled at 768 px, and `resolution` (`low`…`ultra_high`) caps the tokens per
image. Gemini 3 and later accept images inside function results (image/png,
jpeg, webp). Gemma and Gemini 2.5 aren't documented to.

### Caching

- **Implicit caching** is on by default for Gemini 2.5 and later. The prefix
  floor is 4,096 tokens on Gemini 3 and 4 (2,048 on 2.5). Entries live up to
  24 hours, best effort, and have no storage fee. Gemini 4 always processes at
  least the last 2,050 tokens uncached. The request is serialized as thinking
  config, then tools, then system instruction, then history; adding or
  reordering tools invalidates everything after them. droids already keeps
  tools and the system prompt stable at the front.
- **Explicit caching** (`cachedContents`) is `v1beta` only and not supported
  on Gemini 4. Not worth building.
- Interactions `store=true` with `previous_interaction_id` keeps server-side
  state (55 days on the paid tier, 1 day on free). It isn't needed for cache
  hits, since implicit caching works statelessly.

## Protocol

### Interactions API (stateless)

- **Request.** `model`, `input` (a string or an array of steps),
  `system_instruction`, `tools`, `generation_config` (`thinking_level`,
  `thinking_summaries: auto|none`, `max_output_tokens`, `tool_choice`,
  `stop_sequences`, `seed`), `stream`, `store`, `service_tier`,
  `safety_settings`. Stateless use sends `store: false` and the full history
  in `input`.
- **Steps.** `user_input` (content blocks: `text`, `image{data|uri,
  mime_type, resolution}`, `document`, `audio`, `video`); `model_output`
  (content blocks); `thought` (`signature` is required, `summary` holds
  content); `function_call` (`id`, `name`, `arguments`); `function_result`
  (`call_id`, `name`, `result` as a string or content blocks); plus
  built-in-tool steps that droids won't enable.
- **Thought replay.** The thinking guide: "You MUST always resend all `thought`
  blocks exactly as they were received … When switching models within a
  session, you should still resend the previous model's thought blocks. The
  backend manages compatibility." Signatures appear only on `thought` steps
  and built-in-tool steps, never on outputs or standard function calls.
- **Streaming (SSE).** `interaction.created`; `step.start` (step type; a
  `function_call` arrives with `id`, `name` and empty `arguments`);
  `step.delta` (`text`, `thought_summary`, `thought_signature` as the last
  delta before `step.stop`, `arguments_delta` with partial JSON);
  `step.stop`; `interaction.status_update`; `interaction.completed` (status
  and usage); `error` (`code`, `message`); then `data: [DONE]`.
- **Status.** `completed`, `requires_action` (function calls pending),
  `incomplete` ("e.g. hitting max_tokens"), `requires_continuation`
  (long decode), `failed`, `cancelled`, `in_progress`.
- **Usage.** `total_input_tokens`, `total_cached_tokens`,
  `total_output_tokens`, `total_thought_tokens`, `total_tool_use_tokens`,
  `total_tokens`, plus per-modality breakdowns. The thinking guide's example
  (530 = 62 + 171 + 297) shows output excludes thought tokens.
- **Function schemas.** `parameters` takes JSON Schema directly: "Supports a
  subset of JSON Schema. `minLength`, `maxLength`, `minProperties`,
  `maxProperties`, `uniqueItems`, `contains`, `minContains`, and `maxContains`
  are ignored". `$defs` and `$ref` work, but recursion through required
  properties can exceed the constrained-decoding state limits (400
  `INVALID_ARGUMENT`). Google recommends roughly 10–20 active tools; past
  20–30 it suggests tool retrieval.
- **Parallel calls.** Several `function_call` steps arrive in one response.
  Results go back after all the calls, not interleaved, which is the order
  droids already produces.

### generateContent, for comparison

Thought signatures ride on parts. The first `functionCall` of each step must
carry its signature (otherwise HTTP 400, or finish reason
`MISSING_THOUGHT_SIGNATURE`). Parallel calls carry it only on the first call,
and a response without calls may put it on a trailing empty text part.
Foreign function calls need the dummy signature
`skip_thought_signature_validator`. `functionCall.id` is always returned on
Gemini 3. Finish reasons include `STOP`, `MAX_TOKENS`, `SAFETY`,
`RECITATION`, `LANGUAGE`, `BLOCKLIST`, `PROHIBITED_CONTENT`, `SPII`,
`MALFORMED_FUNCTION_CALL`, `UNEXPECTED_TOOL_CALL`, `TOO_MANY_TOOL_CALLS`,
`MISSING_THOUGHT_SIGNATURE`, `CONTINUATION` and `PUP_LIMITED_DISABLED`.
`promptFeedback.blockReason` reports a blocked prompt. Usage arrives as
`promptTokenCount` (including cached), `cachedContentTokenCount`,
`candidatesTokenCount`, `thoughtsTokenCount` and `toolUsePromptTokenCount`.
This mapping is heavier than the Interactions one, and Google steers new
work away from it.

### Errors, rate limits and retries

- **Google's error body** is `google.rpc.Status`:
  `{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":…,"details":[{"@type":"…RetryInfo","retryDelay":"33s"},{"@type":"…QuotaFailure",…}]}}`.
  Without a key, Google returns 403 `PERMISSION_DENIED`. An invalid key is a
  400 whose `ErrorInfo.reason` is `API_KEY_INVALID`.
- **OpenCode Zen's error body** has a different shape:
  `{"type":"error","error":{"type":"AuthError",…}}` or
  `{"error":{"code":"invalid_request",…}}`.
- **Retries.** Google recommends exponential backoff with jitter on 429, 408
  and 5xx, and no retry on 400, 402 or 403. droids' `ProviderError.RetryAfter`
  can carry `retryDelay`. A daily `QuotaFailure` is a usage limit, not a
  short rate limit.
- **Timeouts.** Google advises at least 20 minutes per call for Gemini 4, so
  the client needs no total timeout. droids already bounds streams by context.
- **Safety blocks.** The Interactions reference documents `safety_settings`
  but not how a blocked prompt or output surfaces in a stream (status `failed`
  with an `error`, or `incomplete`). A live test has to find out.

## Kit integration

- **Credentials.** `internal/auth` stores API keys for an allowlist
  (`supportedAPIKeyProvider`). A `google` API key is one more ID with the
  existing record shape. Vertex ADC or a service account would be a new
  credential shape; OAuth isn't proposed.
- **Server.** `providersFromEnvironment` builds each provider from the
  environment or the auth store (`providerAPIKey`), and
  `availableProviderIDs` reports which are configured. `providerlogin.Providers`
  is the list `GET /providers` returns.
- **Clients.**
  - macOS and iOS read the provider list from the server (`ProviderClient`,
    `ProviderSignIn.options`). The Mac sheet hardcodes only an optional
    "where to create a key" link, for Anthropic and OpenAI.
  - The web client already names `google` as "Google" in model menus
    (`apps/web/src/session/models.ts`) and has no provider sign-in.
  - The TUI hardcodes its sign-in list (`apps/cli/tui/auth.ard`: items,
    `provider_label`, `provider_id`).
- **Model pickers.** Pickers group the server's model list by provider, so new
  models appear with no client change. The thinking menu comes from
  `supportedThinkingLevels` (`internal/session/configuration.go`). Its
  `validateThinkingLevel` duplicates droids' `validateReasoning`, and both
  allow "off" for every non-OpenAI API, which would offer an "off" Gemini 3
  and 4 can't honour.
- **Contract.** Provider IDs and thinking levels are open strings in `api/`,
  but `ModelCapability.api` carries `droids.ModelAPI` and
  `api/contract/validate.go` accepts only the four existing values. The
  server validates its catalog before sending it, and released Go clients
  validate it on receipt, so a new model API is a breaking change (found
  during implementation; ADR 0077 opens the vocabulary in protocol 52).
- **Selectors.** Once both `google` and `opencode` list `gemini-4-hydrogen`,
  the registry marks the bare ID ambiguous (`rebuildIndex`), so it has to be
  namespaced. No existing selector resolves to a Gemini model, so nothing
  reroutes.

## Live findings

These came from live runs through OpenCode Zen (`gemini-3.5-flash-lite` and
`gemini-3.8-flash`) and OpenCode Go (`gemini-4-argon`, served at
`https://opencode.ai/inference/go/google/v1beta`, which requires the
`x-opencode-session` header), and from a manual run of a development build
with a free-tier AI Studio key against Google's endpoint.

1. **Zen serves the full stateless Interactions request** at
   `/inference/google/v1beta/interactions` with the Zen key: `store: false`,
   replayed `thought` steps, parallel `function_call` steps with
   `function_result` replies, and inline images.
2. **Foreign function calls need a signature.** Interactions enforces the
   same rule as `generateContent`: a current turn whose function calls lack a
   thought signature fails with HTTP 400 ("Function call is missing a
   thought_signature in functionCall parts"). A preceding `thought` step whose
   signature is Google's placeholder, `skip_thought_signature_validator`,
   satisfies it.
3. **Usage.** `total_input_tokens` includes `total_cached_tokens`. In
   8,008 = 3,929 + 4,077 + 2, the third and fourth figures are cached and
   output. `total_output_tokens` excludes `total_thought_tokens`
   (79 = 15 + 1 + 63). Implicit caching hit on the second identical
   8K-token request.

4. **Interactions errors aren't `google.rpc.Status`.** Google's endpoint
   answered HTTP 429 and 503 with
   `{"error":{"message":…,"code":"too_many_requests"}}`. Quota failures are
   described only in the message. A model the key's tier has no quota for says
   `limit: 0 … on Free Tier` (Gemini 4 Carbon, Neon and Argon on a free key),
   which waiting never fixes.

Still open:

1. How safety blocks and recitation surface in an Interactions stream.
2. Whether Kit's real tool schemas (MCP tool schemas especially) pass
   Gemini's JSON Schema subset unchanged.
3. Whether thought signatures from Zen replay against Google directly. They
   don't need to: droids replays thoughts only to the provider that produced
   them.
