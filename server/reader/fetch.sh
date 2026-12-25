#!/usr/bin/env bash
# Downloads the models that `build.sh` needs into `models`, 13 MB, if they are not there yet.
# PP-OCRv5 mobile of PaddleOCR: the model that finds text, and the one that reads Latin letters.
set -euo pipefail
cd "$(dirname "$0")"

site=https://huggingface.co/PaddlePaddle
find=$site/PP-OCRv5_mobile_det_onnx/resolve/e6f4fa85f00e168c862bc462aebca69eef9b3d3d
read=$site/en_PP-OCRv5_mobile_rec_onnx/resolve/3fafbc3b5dcf93dd72add9f48368be8a3a2cd33b

# A Mac has the first, Debian the other.
is_right() {
  if command -v shasum >/dev/null; then shasum -a 256 -c --status; else sha256sum -c --status; fi 2>/dev/null <<<"$1  $2"
}
fetch() {
  local file=models/$1 sum=$2 url=$3
  if ! is_right "$sum" "$file"; then
    curl --fail --location --silent --show-error --retry 5 --output "$file.new" "$url"
    is_right "$sum" "$file.new" || { echo "$url is not the file that was expected" >&2; exit 1; }
    mv "$file.new" "$file"
  fi
}
mkdir -p models
fetch find.onnx a431985659dc921974177a95adcfbb90fd9e51989a5e04d70d0b75f597b6e61d "$find/inference.onnx"
fetch read.onnx b5f833dfc5d0eb71da397b4efa06ebeee9b431b690a47d6af40d77d8eabc557f "$read/inference.onnx"
fetch read.yml 27e91d0582f40168aa218303c76e184bc78fa7a5d105aad0cfbad8458b441067 "$read/inference.yml"
