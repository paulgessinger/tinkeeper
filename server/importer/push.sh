#!/usr/bin/env bash
# Sends the product files that tinkeeper-offpublish has made to a registry, with oras.
#
#     push.sh <folder> <registry>/<repository> [options of oras]
#
# The files go first, so that everything a list names is there already. What the registry has is
# not sent again.
set -euo pipefail
shopt -s nullglob

folder=$1 repository=$2
shift 2
lists=("$folder"/*.json)
if [[ ${#lists[@]} == 0 ]]; then
  echo "Nothing new"
  exit
fi
for file in "$folder"/blobs/*; do
  oras blob push "$@" "$repository@sha256:$(basename "$file")" "$file"
done
for list in "${lists[@]}"; do
  oras manifest push "$@" "$repository:$(basename "$list" .json)" "$list"
done
