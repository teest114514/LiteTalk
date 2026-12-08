# Sourced by the Xcode device/simulator build and macOS profile validator.
# Read the upstream pin once; don't accidentally execute a Homebrew cargo
# or allow an ambient Rustup override to pick another compiler.

xm_rust_setup() {
  if [[ -n "${XM_RUST_BUILD_ROOT:-}" ]]; then
    export CARGO_HOME="$XM_RUST_BUILD_ROOT/cargo"
    export RUSTUP_HOME="$XM_RUST_BUILD_ROOT/rustup"
  fi
  local bin="${CARGO_HOME:-$HOME/.cargo}/bin"
  export PATH="$bin:/opt/homebrew/bin:/usr/local/bin:${PATH:-/usr/bin:/bin}"

  local pin_file="${SRCROOT:?}/rust-toolchain.toml"
  if [[ -r "$pin_file" ]]; then
    xm_rust_version="$(sed -nE 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*(#.*)?$/\1/p' "$pin_file")"
  else
    xm_rust_version=""
  fi
  if [[ ! "$xm_rust_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: Expected one pinned Rust version in the repository's rust-toolchain.toml." >&2
    return 2
  fi

  if [[ -x "$bin/rustup" ]]; then
    xm_rustup="$bin/rustup"
  elif ! xm_rustup="$(command -v rustup)" || [[ "$xm_rustup" != /* || ! -x "$xm_rustup" ]]; then
    echo "error: Rustup is required to build the Rust protocol. Install Rustup, or set XM_RUST_BUILD_ROOT to the existing isolated Rustup root." >&2
    return 2
  fi
  if ! xm_cargo_bin="$("$xm_rustup" which --toolchain "$xm_rust_version" cargo 2>/dev/null)" ||
     ! xm_rustc_bin="$("$xm_rustup" which --toolchain "$xm_rust_version" rustc 2>/dev/null)"; then
    echo "error: Rust $xm_rust_version is missing from the selected Rustup home. Run: rustup toolchain install $xm_rust_version" >&2
    return 2
  fi
  export PATH="$(dirname "$xm_cargo_bin"):$PATH"
}

xm_rust_require_target() {
  local target="${1:?}"
  local installed
  if ! installed="$("$xm_rustup" target list --installed --toolchain "$xm_rust_version")" ||
     ! grep -Fxq "$target" <<< "$installed"; then
    echo "error: Rust target $target is missing from $xm_rust_version. Run: rustup target add $target --toolchain $xm_rust_version" >&2
    return 2
  fi
}

xm_cargo() {
  RUSTC="$xm_rustc_bin" "$xm_cargo_bin" "$@"
}
