#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build/native-curl"
DOWNLOADS="$WORK/downloads"
SOURCES="$WORK/src"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
ECH_PATCH="$ROOT/scripts/patches/curl-ech-apple-sectrust.patch"

fetch() {
    local file="$1" url="$2" hash="$3"
    if [[ ! -f "$DOWNLOADS/$file" ]]; then
        curl -fL --retry 3 "$url" -o "$DOWNLOADS/$file.tmp"
        mv "$DOWNLOADS/$file.tmp" "$DOWNLOADS/$file"
    fi
    echo "$hash  $DOWNLOADS/$file" | shasum -a 256 -c -
    if [[ "$file" != curl-* && ! -d "$SOURCES/${file%.tar.*}" ]]; then tar -xf "$DOWNLOADS/$file" -C "$SOURCES"; fi
}
fetch_sources() {
    mkdir -p "$DOWNLOADS" "$SOURCES"
fetch openssl-4.1.1.tar.gz https://github.com/openssl/openssl/releases/download/openssl-4.1.1/openssl-4.1.1.tar.gz cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62
fetch nghttp2-1.72.0.tar.gz https://github.com/nghttp2/nghttp2/releases/download/v1.72.0/nghttp2-1.72.0.tar.gz 443b05d6cae9ffe934257d350c6fb93a68d0a082503f09030a08f4b32d798dcd
fetch nghttp3-1.20.0.tar.xz https://github.com/ngtcp2/nghttp3/releases/download/v1.20.0/nghttp3-1.20.0.tar.xz f1a1e398cf4351e9f9949165cb8e5051888762e1c69dc0b0d47deb348d1d7864
fetch ngtcp2-1.27.0.tar.xz https://github.com/ngtcp2/ngtcp2/releases/download/v1.27.0/ngtcp2-1.27.0.tar.xz 47a45831928b84f6829834326820b25ecc5728a4971dd1b0cbd7dd4aed99c4d7
fetch curl-8.24.0.tar.bz2 https://curl.se/download/curl-8.24.0.tar.bz2 ceb3210eb2fb7b7fe7f461fb128da4eb7e71214717d7418ecfd01149041e7822
}

prepare_curl() {
    local src="$1"
    mkdir -p "$src"
    tar -xf "$DOWNLOADS/curl-8.24.0.tar.bz2" --strip-components=1 -C "$src"
    patch -p1 -F0 -f -d "$src" < "$ECH_PATCH"
}

build_slice() {
    local name="$1" sdk="$2" arch="$3" target="$4" deployment="$5" system="$6"
    local dir="$WORK/$name" prefix="$WORK/$name/prefix" sdkpath build_key
    sdkpath="$(xcrun --sdk "$sdk" --show-sdk-path)"
    export SDKROOT="$sdkpath"
    build_key="$(cat "$ROOT/scripts/build_native_curl.sh" "$ECH_PATCH" | shasum -a 256 | cut -d ' ' -f 1)"
    if [[ ! -f "$dir/.build-key" ]] || [[ "$(< "$dir/.build-key")" != "$build_key" ]]; then
        rm -rf "$prefix" "$dir/openssl" "$dir/nghttp2" "$dir/nghttp3" "$dir/ngtcp2" "$dir/curl"
        rm -rf "$dir/curl-src"
        prepare_curl "$dir/curl-src"
        printf '%s\n' "$build_key" > "$dir/.build-key"
    fi
    mkdir -p "$prefix"
    if [[ ! -f "$prefix/.openssl-complete" ]]; then
        mkdir -p "$dir/openssl"
        (cd "$dir/openssl" &&
            "$SOURCES/openssl-4.1.1/Configure" "$target" no-shared no-tests no-apps --prefix="$prefix" --openssldir="$prefix/ssl" "$deployment" &&
            make -j"$JOBS" build_libs && make install_dev)
        touch "$prefix/.openssl-complete"
    fi
    local common=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix"
        -DCMAKE_OSX_SYSROOT="$sdkpath" -DCMAKE_OSX_ARCHITECTURES="$arch"
        -DCMAKE_C_FLAGS="$deployment" -DCMAKE_PREFIX_PATH="$prefix"
        -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH
        -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_INCLUDE_DIR="$prefix/include"
        -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.a")
    export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
    cmake -S "$SOURCES/nghttp2-1.72.0" -B "$dir/nghttp2" "${common[@]}" -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON
    cmake --build "$dir/nghttp2" -j "$JOBS"
    rm -f "$prefix"/lib/libnghttp2*.dylib
    cmake --install "$dir/nghttp2"
    cmake -S "$SOURCES/nghttp3-1.20.0" -B "$dir/nghttp3" "${common[@]}" -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON
    cmake --build "$dir/nghttp3" -j "$JOBS"
    cmake --install "$dir/nghttp3"
    cmake -S "$SOURCES/ngtcp2-1.27.0" -B "$dir/ngtcp2" "${common[@]}" -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON -DENABLE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON
    cmake --build "$dir/ngtcp2" -j "$JOBS"
    cmake --install "$dir/ngtcp2"
    cmake -S "$dir/curl-src" -B "$dir/curl" "${common[@]}" -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DCURL_USE_OPENSSL=ON -DUSE_APPLE_SECTRUST=ON -DUSE_ECH=ON -DUSE_NGTCP2=ON -DUSE_NGHTTP2=ON -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=ON -DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_USE_LIBSSH=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DHAVE_PIPE2=0 -DUSE_LIBIDN2=OFF -DUSE_APPLE_IDN=ON -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON
    for feature in USE_ECH HAVE_SSL_SET1_ECH_CONFIG_LIST USE_APPLE_SECTRUST USE_NGTCP2; do
        grep -qx "#define $feature 1" "$dir/curl/lib/curl_config.h" || { echo "Missing curl feature: $feature" >&2; return 1; }
    done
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
