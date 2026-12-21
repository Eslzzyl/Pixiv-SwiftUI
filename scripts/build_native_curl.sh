#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build/native-curl"
DOWNLOADS="$WORK/downloads"
SOURCES="$WORK/src"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

fetch() {
    local file="$1" url="$2" hash="$3"
    if [[ ! -f "$DOWNLOADS/$file" ]]; then
        curl -fL --retry 3 "$url" -o "$DOWNLOADS/$file.tmp"
        mv "$DOWNLOADS/$file.tmp" "$DOWNLOADS/$file"
    fi
    echo "$hash  $DOWNLOADS/$file" | shasum -a 256 -c -
    if [[ ! -d "$SOURCES/${file%.tar.*}" ]]; then tar -xf "$DOWNLOADS/$file" -C "$SOURCES"; fi
}
fetch_sources() {
    mkdir -p "$DOWNLOADS" "$SOURCES"
fetch openssl-3.5.4.tar.gz https://www.openssl.org/source/openssl-3.5.4.tar.gz 967311f84955316969bdb1d8d4b983718ef42338639c621ec4c34fddef355e99
fetch nghttp2-1.67.1.tar.gz https://github.com/nghttp2/nghttp2/releases/download/v1.67.1/nghttp2-1.67.1.tar.gz da8d640f55036b1f5c9cd950083248ec956256959dc74584e12c43550d6ec0ef
fetch nghttp3-1.13.1.tar.gz https://github.com/ngtcp2/nghttp3/releases/download/v1.13.1/nghttp3-1.13.1.tar.gz 07160f28af3ddc3e8b95c8bbefe08c650e7cf303375141b6ca35cc89b319f70d
fetch ngtcp2-1.16.0.tar.gz https://github.com/ngtcp2/ngtcp2/releases/download/v1.16.0/ngtcp2-1.16.0.tar.gz ac033722d41094aac74be10ae7f36133f1f355c5555c539cf2a5426dbdfd3854
fetch curl-8.17.0.tar.xz https://curl.se/download/curl-8.17.0.tar.xz 955f6e729ad6b3566260e8fef68620e76ba3c31acf0a18524416a185acf77992
}

build_slice() {
    local name="$1" sdk="$2" arch="$3" target="$4" deployment="$5" system="$6"
    local dir="$WORK/$name" prefix="$WORK/$name/prefix" sdkpath
    sdkpath="$(xcrun --sdk "$sdk" --show-sdk-path)"
    export SDKROOT="$sdkpath"
    mkdir -p "$dir" "$prefix"
    if [[ ! -f "$prefix/lib/libcrypto.a" ]]; then
        mkdir -p "$dir/openssl"
        (cd "$dir/openssl" &&
            "$SOURCES/openssl-3.5.4/Configure" "$target" no-shared no-tests no-apps --prefix="$prefix" --openssldir="$prefix/ssl" "$deployment" &&
            make -j"$JOBS" build_libs && make install_dev)
    fi
    local common=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix"
        -DCMAKE_OSX_SYSROOT="$sdkpath" -DCMAKE_OSX_ARCHITECTURES="$arch"
        -DCMAKE_C_FLAGS="$deployment" -DCMAKE_PREFIX_PATH="$prefix"
        -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH
        -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_INCLUDE_DIR="$prefix/include"
        -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.a")
    export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
    cmake -S "$SOURCES/nghttp2-1.67.1" -B "$dir/nghttp2" "${common[@]}" -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON
    cmake --build "$dir/nghttp2" -j "$JOBS"
    rm -f "$prefix"/lib/libnghttp2*.dylib
    cmake --install "$dir/nghttp2"
    cmake -S "$SOURCES/nghttp3-1.13.1" -B "$dir/nghttp3" "${common[@]}" -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON
    cmake --build "$dir/nghttp3" -j "$JOBS"
    cmake --install "$dir/nghttp3"
    cmake -S "$SOURCES/ngtcp2-1.16.0" -B "$dir/ngtcp2" "${common[@]}" -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON -DENABLE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON
    cmake --build "$dir/ngtcp2" -j "$JOBS"
    cmake --install "$dir/ngtcp2"
    cmake -S "$SOURCES/curl-8.17.0" -B "$dir/curl" "${common[@]}" -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DCURL_USE_OPENSSL=ON -DUSE_APPLE_SECTRUST=ON -DUSE_NGTCP2=ON -DUSE_NGHTTP2=ON -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_USE_LIBSSH=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DHAVE_PIPE2=0 -DUSE_LIBIDN2=OFF -DUSE_APPLE_IDN=ON -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON
    cmake --build "$dir/curl" -j "$JOBS"
    cmake --install "$dir/curl"
    libtool -static -o "$dir/libNativeCurlCore.a" "$prefix/lib/libcurl.a" "$prefix/lib/libnghttp2.a" "$prefix/lib/libnghttp3.a" "$prefix/lib/libngtcp2.a" "$prefix/lib/libngtcp2_crypto_ossl.a" "$prefix/lib/libssl.a" "$prefix/lib/libcrypto.a"
}

build_named_slice() {
    case "$1" in
        macos-arm64) build_slice macos-arm64 macosx arm64 darwin64-arm64 -mmacosx-version-min=14.0 Darwin ;;
        macos-x86_64) build_slice macos-x86_64 macosx x86_64 darwin64-x86_64 -mmacosx-version-min=14.0 Darwin ;;
        ios-arm64) build_slice ios-arm64 iphoneos arm64 ios64-xcrun -miphoneos-version-min=17.0 iOS ;;
        simulator-arm64) build_slice simulator-arm64 iphonesimulator arm64 iossimulator-arm64-xcrun -mios-simulator-version-min=17.0 iOS ;;
        simulator-x86_64) build_slice simulator-x86_64 iphonesimulator x86_64 iossimulator-x86_64-xcrun -mios-simulator-version-min=17.0 iOS ;;
        *) echo "Unknown slice: $1" >&2; return 1 ;;
    esac
}

assemble() {
mkdir -p "$WORK/macos" "$WORK/simulator" "$WORK/headers"
lipo -create "$WORK/macos-arm64/libNativeCurlCore.a" "$WORK/macos-x86_64/libNativeCurlCore.a" -output "$WORK/macos/libNativeCurlCore.a"
lipo -create "$WORK/simulator-arm64/libNativeCurlCore.a" "$WORK/simulator-x86_64/libNativeCurlCore.a" -output "$WORK/simulator/libNativeCurlCore.a"
cp -R "$WORK/macos-arm64/prefix/include/curl" "$WORK/headers/"
printf 'module NativeCurlCore { umbrella "curl" export * }\n' > "$WORK/headers/module.modulemap"
rm -rf "$WORK/NativeCurlCore.xcframework"
xcodebuild -create-xcframework -library "$WORK/macos/libNativeCurlCore.a" -headers "$WORK/headers" -library "$WORK/ios-arm64/libNativeCurlCore.a" -headers "$WORK/headers" -library "$WORK/simulator/libNativeCurlCore.a" -headers "$WORK/headers" -output "$WORK/NativeCurlCore.xcframework"
mkdir -p "$ROOT/NativeCurl/Artifacts"
rm -rf "$ROOT/NativeCurl/Artifacts/NativeCurlCore.xcframework"
cp -R "$WORK/NativeCurlCore.xcframework" "$ROOT/NativeCurl/Artifacts/"
}

case "${1:-}" in
    '')
        fetch_sources
        for slice in macos-arm64 macos-x86_64 ios-arm64 simulator-arm64 simulator-x86_64; do
            build_named_slice "$slice"
        done
        assemble
        ;;
    --slice)
        [[ $# -eq 2 ]] || { echo "Usage: $0 [--slice NAME | --assemble]" >&2; exit 2; }
        fetch_sources
        build_named_slice "$2"
        ;;
    --assemble)
        [[ $# -eq 1 ]] || { echo "Usage: $0 [--slice NAME | --assemble]" >&2; exit 2; }
        assemble
        ;;
    *) echo "Usage: $0 [--slice NAME | --assemble]" >&2; exit 2 ;;
esac
