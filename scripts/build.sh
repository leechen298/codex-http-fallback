#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work_dir=${CODEX_HTTP_FALLBACK_BUILD_DIR:-"$repo_root/build"}
case "$work_dir" in
    /*) ;;
    *) work_dir="$PWD/$work_dir" ;;
esac
source_dir="$work_dir/codex"
patch_file="$repo_root/patches/reconnect-http-fallback.patch"
upstream_tag=rust-v0.174.0-alpha.17
upstream_commit=097a2c3a077df104c771fd85e4707ed8030b0579
toolchain=1.99.1

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

command -v cargo >/dev/null 2>&1 || die "Install Rust $toolchain with rustup first."
[ -f "$patch_file" ] || die "Patch file missing: $patch_file"
[ "$(uname -s)" = Darwin ] || die "This build script targets macOS."
case "$(uname -m)" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *) die "Unsupported macOS architecture." ;;
esac
mkdir -p "$work_dir"

if [ ! -d "$source_dir/.git" ]; then
    git clone --depth 1 --branch "$upstream_tag" https://github.com/openai/codex.git "$source_dir"
fi

[ "$(git -C "$source_dir" rev-parse HEAD)" = "$upstream_commit" ] ||
    die "Unexpected upstream version in $source_dir"
git -C "$source_dir" diff --quiet -- . ':(exclude)codex-rs/Cargo.lock' ||
    die "Unstaged changes in $source_dir"
[ -z "$(git -C "$source_dir" ls-files --others --exclude-standard)" ] ||
    die "Untracked files in $source_dir"

if git -C "$source_dir" diff --cached --quiet --; then
    git -C "$source_dir" apply --index "$patch_file"
else
    git -C "$source_dir" -c core.quotePath=true diff --cached --no-ext-diff --binary --full-index > "$work_dir/applied.patch"
    cmp -s "$work_dir/applied.patch" "$patch_file" || die "Staged changes differ from the checked-in patch."
fi

# The tagged manifest has its release version. Its lockfile still lists 0.0.0
# for workspace packages. Update only those labels and keep all dependency pins.
python3 - "$source_dir" "${upstream_tag#rust-v}" <<'PY'
from pathlib import Path
import re
import subprocess
import sys

source = Path(sys.argv[1])
version = sys.argv[2]
lock = source / 'codex-rs/Cargo.lock'
original = subprocess.check_output(['git', 'show', 'HEAD:codex-rs/Cargo.lock'], cwd=source)
separator = b'\n[[package]]\n'
packages = original.split(separator)
for i, package in enumerate(packages[1:], 1):
    if not re.search(rb'^source = ', package, flags=re.MULTILINE):
        packages[i] = re.sub(rb'^version = "0\.0\.0"$', f'version = "{version}"'.encode(),
                             package, flags=re.MULTILINE)
expected = separator.join(packages)
actual = lock.read_bytes()
if actual not in (original, expected):
    sys.exit(f'Unexpected dependency changes in {lock}')
if actual != expected:
    lock.write_bytes(expected)
PY

artifact_dir="$work_dir/v8/$target"
"$repo_root/scripts/prepare-v8.sh" "$source_dir" "$artifact_dir" "$target"
export RUSTY_V8_ARCHIVE="$artifact_dir/librusty_v8_ptrcomp_sandbox_release_$target.a.gz"
export RUSTY_V8_SRC_BINDING_PATH="$artifact_dir/src_binding_ptrcomp_sandbox_release_$target.rs"

cd "$source_dir/codex-rs"
export CARGO_TARGET_DIR="$work_dir/target"
export CARGO_INCREMENTAL=0
export CARGO_PROFILE_RELEASE_OPT_LEVEL=2
export CARGO_PROFILE_RELEASE_LTO=false
export CARGO_PROFILE_RELEASE_DEBUG=0
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
export CARGO_PROFILE_RELEASE_STRIP=symbols

cargo "+$toolchain" build --release --locked -p codex-cli --bin codex
printf '%s\n' "$CARGO_TARGET_DIR/release/codex"
