#!/usr/bin/env bash
# Read NUL-separated changed paths, and print GitHub Actions job outputs.
set -euo pipefail

go=false ard=false openapi=false plugin=false
macos=false macos_release=false macos_channel=false swift_protocol=false

while IFS= read -r -d '' path; do
  case "$path" in
    .github/scripts/pr-checks.sh|.github/scripts/test-pr-checks.sh|.github/workflows/pr-changes.yml)
      go=true ard=true openapi=true plugin=true
      macos=true macos_release=true macos_channel=true swift_protocol=true ;;
    apps/cli/README.md|apps/macos/README.md|apps/apple/KitShared/README.md) continue ;;
  esac

  # Ard builds the daemon and exercises the Go bridges. The Go suite also
  # validates the generated SDK types, repository plugins and the CLI go.mod.
  case "$path" in
    api/*|droids/*|internal/*|go.mod|go.sum|apps/macos/perf/seed/*|apps/cli/go.mod|apps/cli/go.sum|sdk/plugin/*|.kit/plugins/*|docs/plugin-protocol/v2/*.schema.json|testdata/find/*|.github/workflows/go-tests.yml)
      go=true ;;
  esac
  case "$path" in
    apps/cli/*|api/*|droids/*|internal/*|go.mod|go.sum|assets/kit/*|testdata/*|website/server.json|.github/actions/setup-ard/*|.github/workflows/go-tests.yml)
      ard=true ;;
  esac
  case "$path" in
    api/kit-session.openapi.json|scripts/*openapi-compatibility*|.github/workflows/go-tests.yml)
      openapi=true ;;
  esac
  case "$path" in
    api/pluginprotocol/*|sdk/plugin/*|.kit/plugins/ui-api-demo/*|docs/plugin-protocol/v2/*|.github/workflows/plugin-sdk.yml)
      plugin=true ;;
  esac

  # The macOS staging build bundles a published CLI release, not the CLI
  # under review. The channel smoke test builds from source, but checks the
  # Apple packaging boundary rather than exercising ordinary CLI changes.
  case "$path" in
    apps/macos/*|apps/apple/*|api/kit-session.openapi.json|api/contract/*|internal/version/*|internal/serverbundle/*|internal/apphome/*|assets/kit/*|.github/actions/setup-ghostty/*|.github/workflows/macos.yml)
      macos=true macos_release=true ;;
    testdata/*|website/server.json)
      macos=true ;;
  esac
  case "$path" in
    apps/apple/KitShared/Package.swift|apps/apple/KitShared/Package.resolved|apps/apple/KitShared/Sources/KitClient/openapi-generator-config.yaml|apps/apple/KitShared/Sources/KitClient/GeneratedSources/*|apps/apple/KitShared/script/generate_openapi.sh|api/kit-session.openapi.json|.github/workflows/macos.yml)
      swift_protocol=true ;;
  esac
  case "$path" in
    apps/macos/script/*|api/kit-session.openapi.json|internal/version/*|internal/serverbundle/*|internal/apphome/*|.github/actions/setup-ard/*|.github/workflows/macos.yml)
      macos_channel=true ;;
  esac
done

for check in go ard openapi plugin macos macos_release macos_channel swift_protocol; do
  printf '%s=%s\n' "$check" "${!check}"
done
