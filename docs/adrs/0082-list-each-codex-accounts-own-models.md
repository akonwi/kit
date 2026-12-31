# 0082: List each Codex account's own models

## Status

Moved to [droids ADR 0014](https://github.com/akonwi/droids/blob/main/docs/adrs/0014-list-each-codex-accounts-own-models.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0082 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0082-list-each-codex-accounts-own-models.md).

## Kit

The Kit server caches the listing in `$KIT_HOME/.cache/openai-codex-models.json`
and logs listing failures as warnings. It fetches the listing whenever it
refreshes the catalog: at startup, daily, and from **Refresh models**.
Signing out of Codex resets the provider's listing. A successful Codex login
resets it and asks for a refresh, because the account decides which models
are listed. A Codex failure during **Refresh models** is logged,
and the command reports the refreshed catalog.

The server still checks every model against the session contract before
sending the catalog, so no provider's metadata can make clients reject it.
