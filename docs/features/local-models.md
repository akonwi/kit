# Local model endpoints

Kit Server can use a text model served by an OpenAI-compatible Chat Completions
endpoint on the same machine. You install and run the inference service and
obtain the model separately. Kit doesn't install a runtime or download weights.

## Configure your server

In the **server's** Kit home, create `local-models.json`. For example, with a
local Ollama instance and GLM already installed:

```json
{
  "endpoints": [
    {
      "id": "local-ollama",
      "baseURL": "http://127.0.0.1:11434/v1",
      "models": [
        {
          "id": "glm-4.7-flash:q4_K_M",
          "name": "GLM 4.7 Flash",
          "contextWindow": 8192,
          "maxOutputTokens": 2048
        }
      ]
    }
  ]
}
```

The model ID must match the ID the runtime serves. Set the context window to
what the runtime actually allocates, not the model card's maximum. The output
limit includes any generated thinking tokens. Endpoint IDs start with `local-`
and use lowercase letters, digits, and hyphens. The base URL includes the API
prefix (usually `/v1`) but not `/chat/completions`. Use a literal loopback IP
and port, e.g. `127.0.0.1:11434` or `[::1]:11434`. Connections do not use HTTP
proxies or follow redirects. If the runtime requires a bearer token, add
`"tokenEnv": "KIT_OLLAMA_TOKEN"` to that endpoint and provide the token in the
server's environment. Keyless endpoints don't send an authorization header.

Start or restart that Kit Server to read the file. Select the model in your
usual model picker; its full selector is `local-ollama/glm-4.7-flash:q4_K_M` in
this example. Models are listed from the file, not discovered or checked for
readiness. A stopped runtime or missing model fails at request time. Editing
the endpoint or model list requires a server restart.

Local models appear alongside models from your existing providers. Adding this
file does not change cloud logins, catalog refresh, or a valid existing default
model. If a local inference request fails, Kit does not retry it on a cloud
model. To remove the local choices, delete the file and restart the server.

## Runtime compatibility and privacy

The runtime and its chat template must support streaming and structured tool
calls for agent work. Kit displays streamed reasoning when the endpoint sends
it separately, but it does not control runtime thinking effort. The current
picker's **Off** value means Kit sends no thinking setting, not that the model
will never think. Enable `"replayReasoning": true` on a model only if the exact
runtime template expects prior assistant `reasoning_content`. Keep the endpoint
ID stable for the same trusted service; use a new ID when changing its identity.

Loopback is relative to **Kit Server**, not to the Mac or iPhone running a Kit
client. Loopback constrains where Kit sends inference requests; it cannot
verify what the inference service does with them. Use installed local weights
and disable runtime cloud features (see [Ollama's local FAQ](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)). Network-capable
shell commands, integrations, and other application features are not sandboxed
by this setting. A separately configured compaction model or subagent model can
still be a cloud model, even when the session uses a local model. For offline
use, select local models for those paths too (or leave compaction on the session
model), and deny external network access to Kit, the runtime, and their child
processes.
