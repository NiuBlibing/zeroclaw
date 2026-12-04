#!/usr/bin/env bash
# Fork-only, dependency-free reproduction of the Docker prefetch sequence.
set -euo pipefail
rustc --version
cargo --version

for mode in original layout-adapted; do
  for layout in native explicit-default explicit-alpine; do
    diagnostic_dir=$(mktemp -d)
    cd "$diagnostic_dir"
    mkdir -p src crates/zeroclaw-api/src apps/zerocode/src vendor/cached-dependency/src
    printf '%s\n' \
      '[package]' 'name = "zeroclaw"' 'version = "0.1.0"' 'edition = "2024"' \
      '[workspace]' 'members = ["crates/zeroclaw-api", "apps/zerocode"]' 'exclude = ["vendor/cached-dependency"]' 'resolver = "3"' \
      '[dependencies]' 'zeroclaw-api = { path = "crates/zeroclaw-api" }' \
      '[profile.release]' 'lto = true' 'codegen-units = 1' 'panic = "abort"' > Cargo.toml
    printf '%s\n' '[package]' 'name = "zeroclaw-api"' 'version = "0.1.0"' 'edition = "2024"' \
      > crates/zeroclaw-api/Cargo.toml
    printf '%s\n' '[package]' 'name = "cached-dependency"' 'version = "0.1.0"' 'edition = "2024"' \
      > vendor/cached-dependency/Cargo.toml
    printf 'pub fn marker() {}\n' > vendor/cached-dependency/src/lib.rs
    printf '%s\n' '[package]' 'name = "zerocode"' 'version = "0.1.0"' 'edition = "2024"' \
      '[dependencies]' 'zeroclaw-api = { path = "../../crates/zeroclaw-api" }' \
      'cached-dependency = { path = "../../vendor/cached-dependency" }' \
      > apps/zerocode/Cargo.toml
    printf 'fn main() {}\n' > src/main.rs
    printf 'fn main() {}\n' > apps/zerocode/src/main.rs
    printf 'fn main() {}\n' > apps/zerocode/build.rs
    printf '' > crates/zeroclaw-api/src/lib.rs
    cargo_args=(--release -p zeroclaw -p zerocode)
    diagnostic_target=target/release
    if [ "$layout" != native ]; then
      cargo_args+=(--target x86_64-unknown-linux-gnu)
      diagnostic_target=target/x86_64-unknown-linux-gnu/release
    fi
    RUST_TARGET=x86_64-unknown-linux-gnu
    echo "=== $mode / $layout: prefetch ==="
    cargo build "${cargo_args[@]}"
    echo '=== Fingerprints and library artifacts BEFORE cleanup ==='
    find target -maxdepth 5 -type d | sort
    find target -maxdepth 6 -iname '*zeroclaw*' -printf '%p\n' | sort
    dependency_receipt() {
      find target -type f \( -name '*cached_dependency*' -o -path '*/cached-dependency/*' -o -path '*/.fingerprint/cached-dependency-*/*' \) \
        -exec stat -c '%n %s %y' '{}' + | sort
    }
    dependency_receipt > dependency-before.txt
    test -s dependency-before.txt
    # Same patterns as the production source Dockerfiles.
    rm -rf "$diagnostic_target"/.fingerprint/zeroclaw-* \
      "$diagnostic_target"/deps/zeroclaw-* \
      "$diagnostic_target"/incremental/zeroclaw-* \
      "$diagnostic_target"/deps/zeroclaw_* \
      "$diagnostic_target"/incremental/zeroclaw_* \
      "$diagnostic_target"/.fingerprint/zerocode-* \
      "$diagnostic_target"/deps/zerocode-* \
      "$diagnostic_target"/incremental/zerocode-* \
      "$diagnostic_target"/build/zerocode-* \
      target/release/.fingerprint/zerocode-* \
      target/release/build/zerocode-*
    if [ "$mode" = layout-adapted ]; then
      case "$layout" in
        native) diagnostic_dockerfile=Dockerfile.debian ;;
        explicit-default) diagnostic_dockerfile=Dockerfile ;;
        explicit-alpine) diagnostic_dockerfile=Dockerfile.alpine ;;
      esac
      # Exercise the actual patched Dockerfile cleanup, not a copied variant.
      source <(awk '
        /rm -rf target.*release\/build\/zeroclaw/ { capture = 1 }
        capture {
          if (/^    && / && !/rm -rf/) exit
          sub(/^    && rm/, "    rm")
          final = /&& *\\$/
          sub(/ && *\\$/, "")
          sub(/\\$/, "")
          printf "%s ", $0
          if (final) exit
        }
        END { print "" }
      ' "/source/$diagnostic_dockerfile")
    fi
    echo '=== Fingerprints AFTER cleanup ==='
    find target -maxdepth 5 -type d -name '*zeroclaw*' | sort
    printf 'pub mod lifecycle { pub fn marker() {} }\npub mod jsonrpc { pub fn marker() {} }\n' \
      > crates/zeroclaw-api/src/lib.rs
    # COPY preserves older source mtimes while the stub has just been built.
    touch -t 202001010000 crates/zeroclaw-api/src/lib.rs
    printf 'fn main() { zeroclaw_api::lifecycle::marker(); zeroclaw_api::jsonrpc::marker(); cached_dependency::marker(); include!(concat!(env!("OUT_DIR"), "/marker.rs")); }\n' \
      > apps/zerocode/src/main.rs
    printf '%s\n' 'fn main() { std::fs::write(std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("marker.rs"), "()").unwrap(); }' \
      > apps/zerocode/build.rs
    touch -t 202001010000 apps/zerocode/build.rs
    touch src/main.rs apps/zerocode/src/main.rs
    echo '=== Build real sources ==='
    set +e
    CARGO_LOG=cargo::core::compiler::fingerprint=info cargo build -vv "${cargo_args[@]}"
    diagnostic_status=$?
    set -e
    echo "RESULT mode=$mode layout=$layout exit=$diagnostic_status"
    if [ "$mode" = layout-adapted ]; then
      test "$diagnostic_status" -eq 0
    fi
    dependency_receipt > dependency-after.txt
    diff -u dependency-before.txt dependency-after.txt
    echo "CACHE PRESERVED mode=$mode layout=$layout"
  done
done
