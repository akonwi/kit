#!/usr/bin/env bash
# Makes Kit for Mac's update signing key (ADR 0078): an Ed25519 private key
# that signs every update archive and the appcast. Run it yourself; an agent
# never makes or reads this key.
#
#   make_update_key.sh [KEY_FILE]
#
# KEY_FILE defaults to ~/.apple-developer/keys/kit_sparkle_ed25519.key. The
# file holds the private key's 32-byte seed in base64, the form Sparkle's
# sign_update takes with --ed-key-file. It is written with mode 600 and never
# overwritten. Only the public half is printed: it goes in build_and_run.sh as
# KIT_SPARKLE_PUBLIC_KEY.
#
# Afterwards, add a row for the key to ~/.apple-developer/README.md and keep
# the folder backed up: losing the key means installed copies can only move to
# a new one through a release whose enclosure is a disk image signed with
# Kit's Developer ID, or a manual install (ADR 0078).
set -euo pipefail
key="${1:-$HOME/.apple-developer/keys/kit_sparkle_ed25519.key}"
[[ ! -e "$key" ]] || { echo "$key exists; it is never overwritten" >&2; exit 2; }
mkdir -p "$(dirname "$key")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/keygen.swift" <<'SWIFT'
import CryptoKit
import Foundation
let path = CommandLine.arguments[1]
let key = Curve25519.Signing.PrivateKey()
let seed = Data(key.rawRepresentation.base64EncodedString().utf8)
guard FileManager.default.createFile(atPath: path, contents: seed, attributes: [.posixPermissions: 0o600]) else {
    FileHandle.standardError.write(Data("Couldn't write \(path)\n".utf8))
    exit(1)
}
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
(umask 077 && swift "$work/keygen.swift" "$key")
[[ "$(stat -f %Lp "$key")" == 600 ]] || { echo "$key isn't mode 600" >&2; exit 1; }
echo "Wrote $key (mode 600). The line above is the public key." >&2
