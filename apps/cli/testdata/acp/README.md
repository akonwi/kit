The ACP tests in `test/acp_test.ard` drive `kit acp` as a client would and
validate every message it writes against the official Agent Client Protocol v1
JSON schema, which `ffi/acptest` embeds (see `ffi/acptest/acptest.go` for its
origin and license).

The `*.golden` files are protocol transcripts the golden tests compare with:
`->` lines are written by the client and `<-` lines by `kit acp`, with
generated identifiers, times, and paths replaced by placeholders. Each line's
JSON is compared in canonical form, with object members sorted, so member order
does not matter. Rewrite them after an intended change with, from `apps/cli`:

```sh
KIT_UPDATE_ACP_GOLDEN=1 ard test test/acp_test.ard
```

## ACP Test Compatibility Kit

`kit acp` is also checked with the [ACP Test Compatibility
Kit](https://github.com/EugeneTheDev/acp-tck) for v1, which needs
[uv](https://docs.astral.sh/uv/). `test/acp_tck_agent.ard` stands in for
`kit acp`: each process runs its own Kit server on a temporary home with the
tests' scripted provider, so the kit needs no provider login and touches no
real Kit home. The scripted prompt `slow` runs until it is cancelled. From
`apps/cli`:

```sh
ard build test/acp_tck_agent.ard --out /tmp/kit-acp-test-agent
cd path/to/acp-tck
uv run acp-tck --agent-cwd "$(mktemp -d)" --cancel-prompt slow -- /tmp/kit-acp-test-agent
```

The verdict is expected to be `CONFORMANT`, with one advisory failure,
`ACP-SESSION-004`: Kit does not connect to the MCP servers a client passes
(ADR 0063).
