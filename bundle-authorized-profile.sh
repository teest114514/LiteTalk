#!/bin/bash
set -euo pipefail

resources="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
destination="$resources/XiaoeMeiAuthorizedProfile.json"
profile="${XM_AUTHORIZED_PROFILE:-}"

# The app bundle may be reused by Xcode on an incremental build. Do not
# carry pins into an offline build or leave a prior profile on failure.
# Even when the source path is inside a previous bundle, fail closed.
if [[ -L "$destination" || -f "$destination" ]]; then
  unlink "$destination"
elif [[ -e "$destination" ]]; then
  echo "error: The authorized-profile destination is not a regular file." >&2
  exit 2
fi
if [[ "${CONFIGURATION:-}" == OfflineUI ]]; then
  if [[ "${PRODUCT_BUNDLE_IDENTIFIER:-}" != dev.agentwechat.xiaomei.offline-ui || -n "$profile" ]]; then
    echo "error: OfflineUI requires its isolated bundle identifier and does not accept an authorized profile." >&2
    exit 2
  fi
  exit 0
fi
[[ -n "$profile" ]] || exit 0
case "$profile" in
  /*) ;;
  *) echo "error: XM_AUTHORIZED_PROFILE must be an absolute path." >&2; exit 2 ;;
esac
if [[ -L "$profile" || ! -f "$profile" || ! -r "$profile" ]]; then
  echo "error: The authorized profile must be a readable regular file, not a symlink." >&2
  exit 2
fi

source "${SRCROOT:?}/Tools/rust-toolchain.sh"
xm_rust_setup
host_root="${XM_RUST_BUILD_ROOT:-${DERIVED_FILE_DIR:?}}/host-target"
archive="$host_root/debug/libxiaomei_protocol_bridge.a"
validator="${DERIVED_FILE_DIR:?}/XiaoeMeiProfileCheck"
source="${SRCROOT:?}/Tools/profile-check.c"
header="$SRCROOT/App/ProtocolBridge.h"
(
  # The validator executes on the Mac, not the selected iOS destination.
  unset IPHONEOS_DEPLOYMENT_TARGET MACOSX_DEPLOYMENT_TARGET CARGO_BUILD_TARGET
  export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  cd "$SRCROOT/ProtocolBridge"
  xm_cargo build --lib --locked --target-dir "$host_root"
  if [[ ! -x "$validator" || "$archive" -nt "$validator" || "$source" -nt "$validator" || "$header" -nt "$validator" ]]; then
    xcrun --sdk macosx clang -Wall -Wextra -Werror -I "$SRCROOT/App" \
      "$source" "$archive" -framework Security -framework VideoToolbox \
      -framework CoreMedia -framework CoreVideo -framework CoreFoundation -o "$validator"
  fi
)

mkdir -p "$resources"
umask 077
stage="$(mktemp "$resources/.XiaoeMeiAuthorizedProfile.XXXXXXXX")"
trap 'if [[ -e "$stage" ]]; then unlink "$stage"; fi' EXIT
if ! "$validator" "$profile" >"$stage"; then
  echo "error: The authorized profile did not pass the on-device Rust configuration checks." >&2
  exit 2
fi
# A signed bundle resource must be readable to the app after installation.
chmod 0644 "$stage"
mv -f "$stage" "$destination"
