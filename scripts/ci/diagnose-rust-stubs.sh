#!/usr/bin/env bash
# Fork-only, dependency-free reproduction of the Docker prefetch sequence.
set -euo pipefail
rustc --version
cargo --version

for mode in original previous-workaround cargo-clean layout-v2; do
  for layout in native explicit-target; do
    diagnostic_dir=$(mktemp -d)
    cd "$diagnostic_dir"
    mkdir -p src crates/zeroclaw-api/src apps/zerocode/src
    printf '%s\n' \
      '[package]' 'name = "zeroclaw"' 'version = "0.1.0"' 'edition = "2024"' \
      '[workspace]' 'members = ["crates/zeroclaw-api", "apps/zerocode"]' 'resolver = "3"' \
      '[dependencies]' 'zeroclaw-api = { path = "crates/zeroclaw-api" }' \
      '[profile.release]' 'lto = true' 'codegen-units = 1' 'panic = "abort"' > Cargo.toml
    printf '%s\n' '[package]' 'name = "zeroclaw-api"' 'version = "0.1.0"' 'edition = "2024"' \
      > crates/zeroclaw-api/Cargo.toml
    printf '%s\n' '[package]' 'name = "zerocode"' 'version = "0.1.0"' 'edition = "2024"' \
      '[dependencies]' 'zeroclaw-api = { path = "../../crates/zeroclaw-api" }' \
      > apps/zerocode/Cargo.toml
    printf 'fn main() {}\n' > src/main.rs
    printf 'fn main() {}\n' > apps/zerocode/src/main.rs
    printf '' > crates/zeroclaw-api/src/lib.rs
    cargo_args=(--release -p zeroclaw -p zerocode)
    diagnostic_target=target/release
    if [ "$layout" = explicit-target ]; then
      cargo_args+=(--target x86_64-unknown-linux-gnu)
      diagnostic_target=target/x86_64-unknown-linux-gnu/release
    fi
    echo "=== $mode / $layout: prefetch ==="
    cargo build "${cargo_args[@]}"
    echo '=== Fingerprints and library artifacts BEFORE cleanup ==='
    find target -maxdepth 5 -type d | sort
    find target -maxdepth 6 -iname '*zeroclaw*' -printf '%p\n' | sort
    # Same patterns as the production source Dockerfiles.
    rm -rf "$diagnostic_target"/.fingerprint/zeroclaw-* \
      "$diagnostic_target"/deps/zeroclaw-* \
      "$diagnostic_target"/incremental/zeroclaw-* \
      "$diagnostic_target"/deps/zeroclaw_* \
      "$diagnostic_target"/incremental/zeroclaw_* \
      "$diagnostic_target"/.fingerprint/zerocode-* \
      "$diagnostic_target"/deps/zerocode-* \
      "$diagnostic_target"/incremental/zerocode-*
    if [ "$mode" = previous-workaround ]; then
      rm -rf "$diagnostic_target"/.fingerprint/zeroclaw-api-* \
        "$diagnostic_target"/deps/zeroclaw_api-* \
        "$diagnostic_target"/incremental/zeroclaw_api-*
    elif [ "$mode" = cargo-clean ]; then
      clean_args=(--release -p zeroclaw -p zeroclaw-api -p zerocode)
      if [ "$layout" = explicit-target ]; then
        clean_args+=(--target x86_64-unknown-linux-gnu)
      fi
      cargo clean "${clean_args[@]}"
    elif [ "$mode" = layout-v2 ]; then
      rm -rf "$diagnostic_target"/build/zeroclaw-api
    fi
    echo '=== Fingerprints AFTER cleanup ==='
    find target -maxdepth 5 -type d -name '*zeroclaw*' | sort
    printf 'pub mod lifecycle { pub fn marker() {} }\npub mod jsonrpc { pub fn marker() {} }\n' \
      > crates/zeroclaw-api/src/lib.rs
    # COPY preserves older source mtimes while the stub has just been built.
    touch -t 202001010000 crates/zeroclaw-api/src/lib.rs
    printf 'fn main() { zeroclaw_api::lifecycle::marker(); zeroclaw_api::jsonrpc::marker(); }\n' \
      > apps/zerocode/src/main.rs
    touch src/main.rs apps/zerocode/src/main.rs
    echo '=== Build real sources ==='
    set +e
    CARGO_LOG=cargo::core::compiler::fingerprint=info cargo build -vv "${cargo_args[@]}"
    diagnostic_status=$?
    set -e
    echo "RESULT mode=$mode layout=$layout exit=$diagnostic_status"
  done
done
