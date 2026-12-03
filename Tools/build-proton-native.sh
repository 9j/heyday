#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GO_DIR="$ROOT_DIR/ProtonNative"
OUT_DIR="$ROOT_DIR/Vendor"
XCFRAMEWORK="$OUT_DIR/ProtonNative.xcframework"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/proton-native-build.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

mkdir -p "$OUT_DIR"

# Write a clean, minimal C header & modulemap for Swift's Clang importer.
HEADERS_DIR="$BUILD_DIR/Headers"
mkdir -p "$HEADERS_DIR"

cat > "$HEADERS_DIR/ProtonNative.h" <<'EOF'
#ifndef PROTON_NATIVE_H
#define PROTON_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

extern char* proton_login(const char* reqJSON);
extern char* proton_submit_2fa(uint64_t handle, const char* reqJSON);
extern char* proton_submit_mailbox_password(uint64_t handle, const char* reqJSON);
extern char* proton_resume(const char* reqJSON);
extern char* proton_latest_auth(uint64_t handle);
extern char* proton_close(uint64_t handle, int logout);

extern char* proton_get_labels(uint64_t handle);
extern char* proton_create_label(uint64_t handle, const char* reqJSON);
extern char* proton_list_messages(uint64_t handle, const char* reqJSON);
extern char* proton_get_message_rfc822(uint64_t handle, const char* reqJSON);
extern char* proton_set_read(uint64_t handle, const char* reqJSON);
extern char* proton_label_messages(uint64_t handle, const char* reqJSON);
extern char* proton_delete_messages(uint64_t handle, const char* reqJSON);
extern char* proton_import_message(uint64_t handle, const char* reqJSON);
extern char* proton_send_message(uint64_t handle, const char* reqJSON);
extern char* proton_poll_events(uint64_t handle, const char* reqJSON);
extern void proton_cancel_poll(uint64_t handle);

extern void proton_free_string(char* str);

#ifdef __cplusplus
}
#endif

#endif /* PROTON_NATIVE_H */
EOF

cat > "$HEADERS_DIR/module.modulemap" <<'EOF'
module ProtonNative {
    header "ProtonNative.h"
    export *
}
EOF

build_slice() {
    local name="$1"
    local goos="$2"
    local goarch="$3"
    local sdk="$4"
    local target_flag="$5"

    local sdk_path
    sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
    local clang_path
    clang_path="$(xcrun --sdk "$sdk" --find clang)"

    local out_lib="$BUILD_DIR/$name/libprotonnative.a"
    mkdir -p "$BUILD_DIR/$name"

    echo "==> Building $name ($goos/$goarch, sdk=$sdk)"
    (
        cd "$GO_DIR"
        CGO_ENABLED=1 \
        GOOS="$goos" \
        GOARCH="$goarch" \
        CC="$clang_path" \
        CXX="$(xcrun --sdk "$sdk" --find clang++)" \
        CGO_CFLAGS="-isysroot $sdk_path $target_flag -O2" \
        CGO_LDFLAGS="-isysroot $sdk_path $target_flag" \
        go build -buildmode=c-archive -trimpath -ldflags="-s -w" -o "$out_lib" .
    )
}

build_slice "macos-arm64" "darwin" "arm64" "macosx" "-target arm64-apple-macos15.0"
build_slice "macos-x86_64" "darwin" "amd64" "macosx" "-target x86_64-apple-macos15.0"
build_slice "ios-arm64" "ios" "arm64" "iphoneos" "-target arm64-apple-ios18.0"
build_slice "ios-sim-arm64" "ios" "arm64" "iphonesimulator" "-target arm64-apple-ios18.0-simulator"
build_slice "ios-sim-x86_64" "ios" "amd64" "iphonesimulator" "-target x86_64-apple-ios18.0-simulator"

mkdir -p "$BUILD_DIR/universal-macos" "$BUILD_DIR/universal-ios-sim"
lipo -create \
    "$BUILD_DIR/macos-arm64/libprotonnative.a" \
    "$BUILD_DIR/macos-x86_64/libprotonnative.a" \
    -output "$BUILD_DIR/universal-macos/libprotonnative.a"

lipo -create \
    "$BUILD_DIR/ios-sim-arm64/libprotonnative.a" \
    "$BUILD_DIR/ios-sim-x86_64/libprotonnative.a" \
    -output "$BUILD_DIR/universal-ios-sim/libprotonnative.a"

rm -rf "$XCFRAMEWORK"
xcodebuild -create-xcframework \
    -library "$BUILD_DIR/universal-macos/libprotonnative.a" -headers "$HEADERS_DIR" \
    -library "$BUILD_DIR/ios-arm64/libprotonnative.a" -headers "$HEADERS_DIR" \
    -library "$BUILD_DIR/universal-ios-sim/libprotonnative.a" -headers "$HEADERS_DIR" \
    -output "$XCFRAMEWORK"

echo "==> Created $XCFRAMEWORK"
du -sh "$XCFRAMEWORK"
