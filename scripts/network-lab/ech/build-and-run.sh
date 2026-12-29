#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
LAB="$ROOT/scripts/network-lab/ech"
SLICE="${NATIVE_CURL_XCFRAMEWORK:-$ROOT/NativeCurl/Artifacts/NativeCurlCore.xcframework}/macos-arm64_x86_64"
SLICE="$(cd "$SLICE" && pwd)"
ARTIFACT="$SLICE/libNativeCurlCore.a"
HEADERS="$SLICE/Headers"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pixiv-ech.XXXXXXXX")"
cleanup() {
    if [[ "${ECH_KEEP:-0}" == 1 ]]; then
        printf 'Scratch: %s\n' "$WORK" >&2
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

build_curl() {

fetch() {
    local file="$1" url="$2" digest="$3"
    if [[ -n "${ECH_SOURCE_CACHE:-}" ]]; then
        cp "$ECH_SOURCE_CACHE/$file" "$WORK/$file"
    else
        /usr/bin/curl -fsSL --connect-timeout 15 --max-time 240 "$url" -o "$WORK/$file"
    fi
    printf '%s  %s\n' "$digest" "$WORK/$file" | shasum -a 256 -c - >&2
    tar -xf "$WORK/$file" -C "$WORK"
}

fetch curl-8.24.0.tar.bz2 https://curl.se/download/curl-8.24.0.tar.bz2 ceb3210eb2fb7b7fe7f461fb128da4eb7e71214717d7418ecfd01149041e7822
fetch openssl-4.1.1.tar.gz https://github.com/openssl/openssl/releases/download/openssl-4.1.1/openssl-4.1.1.tar.gz cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62

if [[ ${1:-} == --patched ]]; then
    patch -d "$WORK/curl-8.24.0" -p1 -F0 -f < "$ROOT/scripts/patches/curl-ech-apple-sectrust.patch" >&2
fi

mkdir "$WORK/openssl-build"
if ! (
    cd "$WORK/openssl-build"
    "$WORK/openssl-4.1.1/Configure" darwin64-arm64 no-shared no-tests no-apps \
        --prefix="$WORK/openssl-install" -mmacosx-version-min=14.0
    make -j"${JOBS:-4}" build_generated
) >"$WORK/openssl.log" 2>&1; then
    cat "$WORK/openssl.log" >&2
    exit 1
fi

if ! cmake -S "$WORK/curl-8.24.0" -B "$WORK/curl-build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    "-DCMAKE_C_FLAGS=-I$WORK/openssl-4.1.1/include" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF \
    -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DCURL_USE_OPENSSL=ON \
    "-DOPENSSL_INCLUDE_DIR=$WORK/openssl-build/include" \
    "-DOPENSSL_SSL_LIBRARY=$ARTIFACT" "-DOPENSSL_CRYPTO_LIBRARY=$ARTIFACT" \
    -DUSE_APPLE_SECTRUST=ON -DUSE_ECH=ON -DUSE_NGHTTP2=OFF -DUSE_NGTCP2=OFF \
    -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_USE_LIBSSH=OFF \
    -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DUSE_LIBIDN2=OFF -DUSE_APPLE_IDN=ON \
    -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON >"$WORK/cmake.log" 2>&1; then
    cat "$WORK/cmake.log" >&2
    exit 1
fi
grep -q 'ECH enabled' "$WORK/cmake.log"
if ! cmake --build "$WORK/curl-build" -j "${JOBS:-4}" >"$WORK/build.log" 2>&1; then
    cat "$WORK/build.log" >&2
    exit 1
fi

}

case "${1:-}" in
    --artifact) libs=() ;;
    --patched|'')
        build_curl "${1:-}"
        libs=("$WORK/curl-build/lib/libcurl.a") ;;
    *) echo "usage: $0 [--patched|--artifact]" >&2; exit 2 ;;
esac

link() {
    local source="$1" output="$2"; shift 2
    cc -I "$HEADERS" "$LAB/$source" "$@" "$ARTIFACT" \
        -lz -licucore -liconv -framework Security -framework CoreFoundation \
        -framework SystemConfiguration -o "$output"
}
link native_request.c "$WORK/ech-native" ${libs[@]+"${libs[@]}"}
link native_request.c "$WORK/project-native"
link native_probe.c "$WORK/project-capability"
"$WORK/project-capability" >&2
link native_probe.c "$WORK/ech-capability" ${libs[@]+"${libs[@]}"}
"$WORK/ech-capability" >"$WORK/capability.txt"
cat "$WORK/capability.txt" >&2
grep -q '^CURLOPT_ECH hard=0 ' "$WORK/capability.txt"
grep -q '^CURLOPT_ECH ecl=0 ' "$WORK/capability.txt"

cd "$ROOT"
env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY -u https_proxy -u http_proxy -u all_proxy \
    -u SSLKEYLOGFILE -u ECH_LAB_PORT go run "$LAB/main.go" -mode native \
    -experimental "$WORK/ech-native" -project "$WORK/project-native"
