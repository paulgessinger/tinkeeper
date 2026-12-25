#!/usr/bin/env bash
# Builds the rules in rules/ for this Mac as the Swift module `TinkeeperRules`, which the files of the
# app need. Run it before the first `swift build`, and again after changing the rules.
set -euo pipefail
cd "$(dirname "$0")"

out=$PWD/rules
library=libtinkeeper_rules_apps.a
cd ../../rules
export CARGO_TARGET_DIR=$PWD/target/mac
cargo build --quiet --locked --package tinkeeper-rules-apps --lib --profile apps

rm -rf "$out"
mkdir -p "$out/headers" "$out/TinkeeperRules"
cargo run --quiet --locked --package tinkeeper-rules-apps --features bindings --bin bindings -- \
  generate "$CARGO_TARGET_DIR/apps/$library" --language swift --no-format --out-dir "$out"
mv "$out/TinkeeperRules.swift" "$out/TinkeeperRules/"
mv "$out/TinkeeperRulesFFI.h" "$out/headers/"
mv "$out/TinkeeperRulesFFI.modulemap" "$out/headers/module.modulemap"
xcodebuild -create-xcframework -library "$CARGO_TARGET_DIR/apps/$library" -headers "$out/headers" \
  -output "$out/TinkeeperRulesFFI.xcframework" >/dev/null
rm -r "$out/headers"
# Hundreds of MB that are only of use for the next change of the rules
rm -rf "$CARGO_TARGET_DIR"
