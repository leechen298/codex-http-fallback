#!/bin/sh
set -eu

source_dir=$1
artifact_dir=$2
target=$3
version=$(python3 "$source_dir/.github/scripts/rusty_v8_bazel.py" resolved-v8-crate-version)
version_suffix=$(printf '%s' "$version" | tr '.' '_')
profile=ptrcomp_sandbox_release
checksums="rusty_v8_${profile}_${target}.sha256"
archive="librusty_v8_${profile}_${target}.a.gz"
binding="src_binding_${profile}_${target}.rs"
base_url="https://github.com/openai/codex/releases/download/rusty-v8-v$version"
expected=$(awk -v file="$checksums" '$2 == file {print $1}' \
    "$source_dir/third_party/v8/rusty_v8_${version_suffix}_release_manifests.sha256")
[ -n "$expected" ] || { printf 'No upstream V8 checksums for %s\n' "$target" >&2; exit 1; }

mkdir -p "$artifact_dir"
cd "$artifact_dir"

fetch() {
    [ -f "$1" ] && return
    curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 \
        "$base_url/$1" -o "$1.partial"
    mv "$1.partial" "$1"
}

fetch "$checksums"
printf '%s  %s\n' "$expected" "$checksums" | shasum -a 256 -c - >&2
fetch "$archive"
fetch "$binding"
tr -d '\r' < "$checksums" | shasum -a 256 -c - >&2
