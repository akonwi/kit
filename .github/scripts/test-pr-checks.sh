#!/usr/bin/env bash
set -euo pipefail
selector=$(dirname "$0")/pr-checks.sh

expect() {
  local want=$1 got
  shift
  got=$(printf '%s\0' "$@" | bash "$selector" | sed -n 's/=true$//p' | paste -sd ' ' -)
  if [[ $got != "$want" ]]; then
    printf 'Paths: %s\nExpected: %s\nGot: %s\n' "$*" "$want" "$got" >&2
    return 1
  fi
}

expect '' README.md docs/overview.md website/index.html apps/cli/README.md apps/macos/README.md
expect 'ard' apps/cli/command_line.ard apps/cli/command_line/servers.ard apps/cli/ffi/bridge.go
expect 'go ard' apps/cli/go.mod
expect 'go ard' internal/session/manager.go
expect 'macos macos_release' apps/macos/Sources/Kit/ContentView.swift
expect 'macos macos_release' apps/apple/KitShared/Sources/KitClient/HTTPClient.swift
expect 'macos macos_release swift_protocol' apps/apple/KitShared/Package.swift
expect 'go ard openapi macos macos_release macos_channel swift_protocol' api/kit-session.openapi.json
expect 'openapi' scripts/openapi-compatibility-exceptions.txt
expect 'go plugin' sdk/plugin/kit-plugin.ts
expect 'go ard plugin' api/pluginprotocol/typescript.go
expect 'plugin' docs/plugin-protocol/v2/overview.md
expect 'go plugin' docs/plugin-protocol/v2/example.schema.json
expect 'ard macos' testdata/mermaid/example.mmd
expect 'go ard macos' testdata/find/cases.json
expect 'ard macos' website/server.json
expect 'ard macos_channel' .github/actions/setup-ard/action.yml
expect 'macos macos_release macos_channel' apps/macos/script/include_kit.sh
expect 'go ard openapi' .github/workflows/go-tests.yml
expect 'macos macos_release macos_channel swift_protocol' .github/workflows/macos.yml
expect 'plugin' .github/workflows/plugin-sdk.yml
expect 'go ard openapi plugin macos macos_release macos_channel swift_protocol' .github/scripts/pr-checks.sh
expect 'ard macos macos_release' $'apps/cli/new\nfile.ard' apps/macos/old.swift
printf 'PR routing tests passed\n'
