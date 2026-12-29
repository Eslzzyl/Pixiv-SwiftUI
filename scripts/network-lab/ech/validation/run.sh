#!/bin/bash
set -euo pipefail

if (( $# > 1 )); then
    echo "usage: $0 [patched-libcurl.a]" >&2
    exit 2
fi
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
LAB="$ROOT/scripts/network-lab/ech/validation"
SLICE="${NATIVE_CURL_XCFRAMEWORK:-$ROOT/NativeCurl/Artifacts/NativeCurlCore.xcframework}/macos-arm64_x86_64"
ARTIFACT="$SLICE/libNativeCurlCore.a"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pixiv-ech-validation.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
set -- "$@" "$ARTIFACT"
cc -std=gnu11 -Wall -Wextra -I "$SLICE/Headers" "$LAB/client.c" \
    "$@" -lz -licucore -liconv \
    -framework Security -framework CoreFoundation -framework SystemConfiguration -o "$WORK/client"
env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY -u https_proxy -u http_proxy -u all_proxy \
    go run "$LAB/server.go" "$WORK/client" "$WORK"
