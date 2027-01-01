# 0100: Bring your own loopback inference

## Status

Proposed

## Decision

Droids exposes a text-only Chat Completions provider for explicit loopback
endpoints and shares wire handling with the OpenCode Chat Completions path.
The application supplies serving model IDs and effective context and output
limits. Credentials are optional and scoped to the endpoint. The transport
neither uses a proxy nor follows redirects. The runtime owns weight downloads,
model loading, GPU placement, and chat templates.

Kit Server owns registration. It adds explicitly configured loopback providers
alongside the built-in providers. The existing authentication flows, catalog
refresh, and model selection remain in place. Requests for a local model are
routed to that endpoint, and do not fall back to a cloud provider on failure.
Model selection uses the existing session API and model catalog.

## Rationale

A user-managed service makes local inference usable without making Kit ship
runtimes, drivers, or model artifacts. A server-owned registry works for every
client and makes the location of inference unambiguous. Explicit model limits
avoid presenting a publisher's theoretical context as the context a local
runtime can serve. Loopback is a request-routing guarantee, not an egress
sandbox for the runtime or Kit's tools.

See [Local model endpoints](../features/local-models.md) for configuration.
