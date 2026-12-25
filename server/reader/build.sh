#!/usr/bin/env bash
# Makes what the browser needs to read expiry dates, in `static/dates` of the server: this program as
# WebAssembly, the two models, and the licences. `just reader` runs it, and so does the Dockerfile.
# None of it is committed.
set -euo pipefail
cd "$(dirname "$0")"

out=${1:-$PWD/../src/tinkeeper/static/dates}
target=wasm32-unknown-unknown

rustup=$(command -v rustup || ls /{opt/homebrew,usr/local}/opt/rustup/bin/rustup ~/.cargo/bin/rustup 2>/dev/null | head -1 || true)
toolchain=${RUSTUP_TOOLCHAIN:-stable}
installed=$([[ -z $rustup ]] || "$rustup" target list --installed --toolchain "$toolchain" 2>/dev/null || true)
if ! grep -qx "$target" <<<"$installed"; then
  cat >&2 <<MESSAGE
Reading dates in the browser needs Rust with the target for WebAssembly. Homebrew's rust does not have
it. Its rustup does, and both can be installed. Once:

    brew install rustup
    \$(brew --prefix rustup)/bin/rustup toolchain install stable --profile minimal --target $target

MESSAGE
  exit 1
fi

./fetch.sh

RUSTC=$("$rustup" which --toolchain "$toolchain" rustc)
cargo=$("$rustup" which --toolchain "$toolchain" cargo)
export RUSTC
# In a folder of its own, as `cargo` elsewhere can be another version.
export CARGO_TARGET_DIR=$PWD/target/browser
"$cargo" build --quiet --locked --release --target "$target"

new=$out.new
rm -rf "$new"
mkdir -p "$new"
cp "$CARGO_TARGET_DIR/$target/release/tinkeeper_reader.wasm" "$new/reader.wasm"
uv run --quiet --no-project --python 3.14 --with onnx==1.23.0 --with numpy --with pyyaml python prepare.py models "$new"
licences=$(dirname "$RUSTC")/../share/doc/rust/licenses
{
  printf 'PP-OCRv5 mobile, the models that find and read text\n\n'
  printf 'By the authors of PaddleOCR, https://github.com/PaddlePaddle/PaddleOCR\n'
  printf 'Changed: the weights are stored with 16 instead of 32 bits, and there are more outputs.\n\n'
  cat "$licences/Apache-2.0.txt"
  python3 licences.py "$cargo" "$target" "$licences"
} >"$new/LICENSES.txt"
chmod 644 "$new"/*
rm -rf "$out"
mv "$new" "$out"
ls -lh "$out"
