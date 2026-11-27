"""Focused build-script checks with a fake Rustup; no installs or network."""
import os
from pathlib import Path
import subprocess
import tempfile


IOS = Path(__file__).resolve().parents[1]
PIN = "1.94.2"

RUSTUP = r"""#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_LOG"
test "$CARGO_HOME" = "$XM_RUST_BUILD_ROOT/cargo"
test "$RUSTUP_HOME" = "$XM_RUST_BUILD_ROOT/rustup"
case "$1" in
  which)
    test "$2" = "--toolchain" && test "$3" = "$EXPECTED_PIN" && test "$4" = cargo
    if [[ "${MOCK_NO_TOOLCHAIN:-}" = 1 ]]; then exit 1; fi
    printf '/fake/cargo\n'
    ;;
  target)
    test "$2" = list && test "$3" = --installed &&
      test "$4" = --toolchain && test "$5" = "$EXPECTED_PIN"
    printf 'aarch64-apple-ios\naarch64-apple-darwin\n'
    ;;
  run)
    test "$2" = "$EXPECTED_PIN" && test "$3" = cargo && test "$4" = build
    shift 4
    profile=debug
    target=""
    destination=""
    while (($#)); do
      case "$1" in
        --target) target="$2"; shift ;;
        --target-dir) destination="$2"; shift ;;
        --release) profile=release ;;
      esac
      shift
    done
    test -n "$destination"
    target_dir="$destination"
    if [[ -n "$target" ]]; then target_dir="$target_dir/$target"; fi
    mkdir -p "$target_dir/$profile"
    printf 'mock %s\n' "${target:-host}" > "$target_dir/$profile/libxiaomei_protocol_bridge.a"
    ;;
  *) exit 70 ;;
esac
"""

XCRUN = r"""#!/bin/bash
set -euo pipefail
test "$1" = --sdk && test "$2" = macosx
if [[ "$3" = --show-sdk-path ]]; then
  printf '/fake/macosx/sdk\n'
  exit 0
fi
test "$3" = clang
while (($#)); do
  if [[ "$1" = -o ]]; then
    printf '#!/bin/bash\nexec /bin/cat "$1"\n' > "$2"
    chmod +x "$2"
    exit 0
  fi
  shift
done
exit 71
"""


def require(result, code, text=None):
    assert result.returncode == code, result.stderr
    if text:
        assert text in result.stderr, result.stderr


def main():
    with tempfile.TemporaryDirectory(prefix="xiaomei-toolchain-checks-") as path:
        temp = Path(path)
        root = temp / "checkout"
        srcroot = root / "packages/ios"
        (srcroot / "ProtocolBridge").mkdir(parents=True)
        (srcroot / "Tools").symlink_to(IOS / "Tools", target_is_directory=True)
        (srcroot / "App").symlink_to(IOS / "App", target_is_directory=True)
        config = root / "rust-toolchain.toml"
        pin_line = f'channel = "{PIN}"'
        config.write_text(f'[toolchain]\n{pin_line} # newly pinned by upstream\n')

        toolchain = temp / "rust with spaces"
        bin_dir = toolchain / "cargo/bin"
        bin_dir.mkdir(parents=True)
        for name, stub in [("rustup", RUSTUP), ("xcrun", XCRUN)]:
            entry = bin_dir / name
            entry.write_text(stub)
            entry.chmod(0o755)
        log = temp / "rustup.log"
        derived = temp / "derived"
        derived.mkdir()
        app = temp / "XiaoeMei.app"
        app.mkdir()
        profile = temp / "synthetic.json"
        profile.write_text('{"fixture": true}\n')
        dest = app / "XiaoeMeiAuthorizedProfile.json"
        env = dict(os.environ, PATH="/usr/bin:/bin", SRCROOT=str(srcroot),
                   XM_RUST_BUILD_ROOT=str(toolchain), RUSTUP_TOOLCHAIN="ignored",
                   MOCK_LOG=str(log), EXPECTED_PIN=PIN, DERIVED_FILE_DIR=str(derived),
                   TARGET_BUILD_DIR=str(temp), UNLOCALIZED_RESOURCES_FOLDER_PATH=app.name,
                   XM_AUTHORIZED_PROFILE="", PLATFORM_NAME="iphoneos")

        def run(script, **override):
            log.write_text("")
            return subprocess.run(["/bin/bash", str(IOS / script)],
                                  env=env | override, capture_output=True, text=True)

        require(run("build-protocol.sh"), 0)
        assert (derived / "libxiaomei_protocol_bridge.a").read_text() == "mock aarch64-apple-ios\n"
        assert f"run {PIN} cargo build --locked --release --target aarch64-apple-ios" in log.read_text()
        require(run("build-protocol.sh", PLATFORM_NAME="iphonesimulator", CURRENT_ARCH="arm64"), 2,
                f"rustup target add aarch64-apple-ios-sim --toolchain {PIN}")
        assert "run " not in log.read_text(), "missing target must stop before Cargo"
        require(run("build-protocol.sh", MOCK_NO_TOOLCHAIN="1"), 2, f"rustup toolchain install {PIN}")
        assert "run " not in log.read_text()

        config.write_text(f'[toolchain]\n{pin_line}\n{pin_line}\n')
        require(run("build-protocol.sh"), 2, "Expected one pinned Rust version")
        assert not log.read_text()
        config.write_text(f'[toolchain]\n{pin_line}\n')

        dest.write_text("stale fixture")
        require(run("bundle-authorized-profile.sh", MOCK_NO_TOOLCHAIN="1"), 0)
        assert not dest.exists() and not log.read_text(), "demo bundling needs no host compiler"
        dest.write_text("stale fixture")
        require(run("bundle-authorized-profile.sh", XM_AUTHORIZED_PROFILE=str(profile), MOCK_NO_TOOLCHAIN="1"),
                2, f"rustup toolchain install {PIN}")
        assert not dest.exists(), "failed validation must not leave a prior profile in the bundle"

        require(run("bundle-authorized-profile.sh", XM_AUTHORIZED_PROFILE=str(profile)), 0)
        assert dest.read_bytes() == profile.read_bytes()
        assert f"run {PIN} cargo build --lib --locked" in log.read_text()

    print("Toolchain checks passed: shared pin, device archive, missing-target/installation diagnostics, and fail-closed bundling.")


if __name__ == "__main__":
    main()
