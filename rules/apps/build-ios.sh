#!/usr/bin/env bash
# Builds the Swift module of the rules into `build/ios`, from where `ios/project.yml` takes it.
# `just generate` runs this. It does nothing if nothing has changed.
set -euo pipefail
cd "$(dirname "$0")/.."

out=apps/build/ios
targets=(aarch64-apple-ios aarch64-apple-ios-sim)
library=libtinkeeper_rules_apps.a

inputs=$(find Cargo.toml Cargo.lock src apps -path apps/build -prune -o -type f ! -name .DS_Store -print | LC_ALL=C sort)
state=$(tr '\n' '\0' <<<"$inputs" | xargs -0 shasum -a 256 | shasum -a 256)
if [[ -f $out/state && $(<$out/state) == "$state" ]]; then exit 0; fi

rustup=$(command -v rustup || ls /{opt/homebrew,usr/local}/opt/rustup/bin/rustup ~/.cargo/bin/rustup 2>/dev/null | head -1 || true)
installed=$([[ -z $rustup ]] || "$rustup" target list --installed --toolchain stable 2>/dev/null || true)
for target in "${targets[@]}"; do
  if ! grep -qx "$target" <<<"$installed"; then
    cat >&2 <<MESSAGE
The iPhone app needs the rules in rules/, and building them needs Rust with the iPhone targets.
Homebrew's rust does not have them. Its rustup does, and both can be installed. Once, about 700 MB:

    brew install rustup
    \$(brew --prefix rustup)/bin/rustup toolchain install stable --profile minimal --target ${targets[0]} --target ${targets[1]}

MESSAGE
    exit 1
  fi
done

echo "Building the rules for the iPhone, because rules/ has changed" >&2
# In a folder of its own, as `cargo` elsewhere can be another version.
export CARGO_TARGET_DIR=$PWD/target/ios CARGO_PROFILE_DEV_DEBUG=0 RUSTC
RUSTC=$("$rustup" which --toolchain stable rustc)
cargo=$("$rustup" which --toolchain stable cargo)

new=$out.new
rm -rf "$new"
mkdir -p "$new/headers"
libraries=()
for target in "${targets[@]}"; do
  "$cargo" build --quiet --locked --package tinkeeper-rules-apps --lib --profile apps --target "$target"
  libraries+=(-library "$CARGO_TARGET_DIR/$target/apps/$library" -headers "$new/headers")
done
"$cargo" run --quiet --locked --package tinkeeper-rules-apps --features bindings --bin bindings -- \
  generate "$CARGO_TARGET_DIR/${targets[0]}/apps/$library" --language swift --no-format --out-dir "$new"
mv "$new/TinkeeperRulesFFI.h" "$new/headers/"
mv "$new/TinkeeperRulesFFI.modulemap" "$new/headers/module.modulemap"
xcodebuild -create-xcframework "${libraries[@]}" -output "$new/TinkeeperRulesFFI.xcframework" >/dev/null
rm -r "$new/headers"
python3 apps/licences.py "$cargo" "${targets[0]}" "$(dirname "$RUSTC")/../share/doc/rust/licenses" >"$new/rust-licences.json"
echo "$state" >"$new/state"
rm -rf "$out"
mv "$new" "$out"
# Almost 1 GB that is only of use for the next change of the rules
rm -rf "$CARGO_TARGET_DIR"
