#!/bin/sh
# Builds the static libraries the app links (macOS + Xcode only, used by CI):
#   build/core/libsnoopcore.a + libsnoopcore.h  - ipatool + core/bridge.go (Go c-archive)
#   build/core/libunicorn.a                     - CPU emulator ipatool uses for Apple's request signing
#   build/core/libidevice_ffi.a + idevice.h     - idevice, to install IPAs via the device's installation_proxy
# Mirrors ipatool's own tools/build-ios.sh, except Unicorn is built for aarch64:
# ipatool's SAP/anisette engine opens an ARM64 emulator (upstream script builds x86 only).
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
IPATOOL_REF=${IPATOOL_REF:-3b02b4c55576562f2a55284cda9db9a4411d3067}
UNICORN_VERSION=2.1.4
UNICORN_SHA=ea8863f095a0136388694e5a6063afd9bb7650e30243dd6251af59c5ce5601f4

WORK="$ROOT/build/work"
OUT="$ROOT/build/core"
rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

echo "== ipatool @ $IPATOOL_REF"
git init -q "$WORK/ipatool"
git -C "$WORK/ipatool" fetch -q --depth 1 https://github.com/majd/ipatool.git "$IPATOOL_REF"
git -C "$WORK/ipatool" checkout -q FETCH_HEAD

SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
CC=$(xcrun --sdk iphoneos --find clang)
export SDKROOT CC
export IPHONEOS_DEPLOYMENT_TARGET=16.0

echo "== Unicorn $UNICORN_VERSION"
curl -fsSL --retry 3 "https://github.com/unicorn-engine/unicorn/archive/refs/tags/$UNICORN_VERSION.tar.gz" -o "$WORK/unicorn.tar.gz"
echo "$UNICORN_SHA  $WORK/unicorn.tar.gz" | shasum -a 256 -c -
tar -xzf "$WORK/unicorn.tar.gz" -C "$WORK"
patch -d "$WORK/unicorn-$UNICORN_VERSION" -p1 < "$WORK/ipatool/tools/patches/unicorn-ios.patch"
ARCHFLAGS='-arch arm64' cmake -S "$WORK/unicorn-$UNICORN_VERSION" -B "$WORK/unicorn-build" \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDKROOT" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_C_FLAGS='-target arm64-apple-ios16.0' -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF -DUNICORN_ARCH=aarch64 -DUNICORN_BUILD_TESTS=OFF -DUNICORN_INSTALL=OFF
cmake --build "$WORK/unicorn-build" --parallel "$(sysctl -n hw.ncpu)"
cp "$WORK/unicorn-build/libunicorn.a" "$OUT/"

echo "== Go core (c-archive)"
mkdir -p "$WORK/ipatool/snoopbridge"
cp "$ROOT/core/bridge.go" "$WORK/ipatool/snoopbridge/"
cd "$WORK/ipatool"
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 \
CGO_CFLAGS="-isysroot $SDKROOT -arch arm64 -miphoneos-version-min=16.0" \
CGO_LDFLAGS="-isysroot $SDKROOT -arch arm64 -miphoneos-version-min=16.0" \
  go build -trimpath -buildmode=c-archive -o "$OUT/libsnoopcore.a" ./snoopbridge

echo "== idevice (on-device installer over the loopback VPN)"
# SideStore's idevice fork (what SideStore ships). Upstream from Oct 2026 closes the
# lockdown session right after starting a service, which kills AFC over the VPN.
IDEVICE_REF=${IDEVICE_REF:-3e55c8486b2057e40c1f74aaaa1155c82341cf76}
IDEVICE_REPO=${IDEVICE_REPO:-https://github.com/SideStore/idevice.git}
git init -q "$WORK/idevice"
git -C "$WORK/idevice" fetch -q --depth 1 "$IDEVICE_REPO" "$IDEVICE_REF"
git -C "$WORK/idevice" checkout -q FETCH_HEAD
rustup target add aarch64-apple-ios
cd "$WORK/idevice/ffi"
env -u SDKROOT -u CC IPHONEOS_DEPLOYMENT_TARGET=16.0 cargo build --release --target aarch64-apple-ios \
  --no-default-features --features "ring tcp afc installation_proxy heartbeat"
cp "$WORK/idevice/target/aarch64-apple-ios/release/libidevice_ffi.a" "$OUT/"
cp "$WORK/idevice/ffi/idevice.h" "$OUT/"

ls -lh "$OUT"
