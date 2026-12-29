#!/bin/bash
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pixiv-image-lab.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
root="${NATIVE_CURL_XCFRAMEWORK:-NativeCurl/Artifacts/NativeCurlCore.xcframework}/macos-arm64_x86_64"
clang -O2 -Wall -Wextra -I "$root/Headers" scripts/network-lab/images/native.c "$root/libNativeCurlCore.a" -lz -licucore -liconv -framework Security -framework CoreFoundation -framework SystemConfiguration -framework ImageIO -framework CoreGraphics -o "$tmp/native"
swiftc -O scripts/network-lab/images/session.swift -o "$tmp/session"
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
"$tmp/session"
for ip in dns 104.18.42.239 172.64.145.17 172.64.145.1 104.18.10.118 104.18.11.118; do
  for mode in shared separate; do "$tmp/native" "$mode" "$ip"; done
done
printf '%s\n' 'cancellation=100ms'
LAB_CANCEL=1 "$tmp/session"
for mode in shared separate; do LAB_CANCEL=1 "$tmp/native" "$mode" 104.18.42.239; done
