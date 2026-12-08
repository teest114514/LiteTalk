#!/bin/bash
set -euo pipefail

source "${SRCROOT:?}/Tools/rust-toolchain.sh"
xm_rust_setup

case "${PLATFORM_NAME:?}" in
  iphoneos) target=aarch64-apple-ios ;;
  iphonesimulator)
    case "${CURRENT_ARCH:-${ARCHS%% *}}" in
      x86_64) target=x86_64-apple-ios ;;
      arm64|undefined_arch) target=aarch64-apple-ios-sim ;;
      *) echo "Unsupported simulator architecture" >&2; exit 2 ;;
    esac ;;
  *) echo "Unsupported platform: $PLATFORM_NAME" >&2; exit 2 ;;
esac

# The Xcode target uses the same minimum OS as the Rust archive.
export IPHONEOS_DEPLOYMENT_TARGET
export SDKROOT
root="${XM_RUST_BUILD_ROOT:-$DERIVED_FILE_DIR}/target"
xm_rust_require_target "$target"
cd "$SRCROOT/rust"
xm_cargo build --locked --release -p xiaomei-protocol-bridge --target "$target" --target-dir "$root"
cp "$root/$target/release/libxiaomei_protocol_bridge.a" "$DERIVED_FILE_DIR/"
