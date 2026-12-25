set shell := ["bash", "-euo", "pipefail", "-c"]

simulator := env("TINKEEPER_SIMULATOR", "iPhone 18 Pro")

default:
  @just --list

# Run the server with the development login, on http://localhost:8377, without the copy of Open Food Facts.
[working-directory: 'server']
serve *args:
  TINKEEPER_DEV_LOGIN=true TINKEEPER_PUBLIC_URL="${TINKEEPER_PUBLIC_URL:-http://localhost:8377}" TINKEEPER_OPENFOODFACTS_COPY="${TINKEEPER_OPENFOODFACTS_COPY:-false}" uv run tinkeeper serve {{args}}

# Run the server with the settings in server/.env, such as its public address.
[working-directory: 'server']
serve-env *args: importer
  TINKEEPER_OPENFOODFACTS_IMPORTER="$PWD/importer/target/release/tinkeeper-offimport" uv run --env-file .env tinkeeper serve {{args}}

# Build and start the server in Docker with the settings in server/.env. It stays up until `docker compose down`.
[working-directory: 'server']
up:
  docker compose up -d --build

# Print a link that lets the server into your tailnet, and wait until it was opened. Only needed once.
[working-directory: 'server']
join-tailnet:
  docker compose stop tailscale
  docker compose run --rm --no-deps tailscale sh -c 'tailscaled --tun=userspace-networking --statedir=/var/lib/tailscale --socket=/tmp/tailscaled.sock 2>/dev/null & sleep 3; tailscale --socket=/tmp/tailscaled.sock up --hostname=tinkeeper'

# Fill an empty database with the stock from the mockups.
[working-directory: 'server']
demo:
  uv run tinkeeper demo

# Print an app session token for the demo user.
[working-directory: 'server']
dev-token:
  @TINKEEPER_DEV_LOGIN=true uv run tinkeeper dev-token

# Write api/openapi.json after changing the models or routes.
[working-directory: 'server']
openapi:
  uv run tinkeeper openapi ../api/openapi.json

# Write the files that the apps and the web draw packages from, after changing brand/packages.
[working-directory: 'server']
drawings:
  uv run python ../brand/packages.py

# Draft a migration after changing schema.py, e.g. `just migration "add tags"`.
[working-directory: 'server']
migration message:
  uv run tinkeeper migration {{quote(message)}}

# Build the program that fills the copy of Open Food Facts.
[working-directory: 'server/importer']
importer:
  cargo build --release --locked
  cargo build --locked

# Build what the browser needs to read expiry dates. Needs Rust from rustup, and says so.
reader:
  server/reader/build.sh

# Format, lint, type-check and test the server, the rules, and the programs in Rust.
[working-directory: 'server']
check-server: check-importer check-reader check-rules
  uv run ruff format
  uv run ruff check
  uv run pyright
  uv run pytest -q

# Also builds the program that the tests of the server use.
[working-directory: 'server/importer']
check-importer:
  cargo fmt
  cargo clippy --quiet --locked --all-targets -- -D warnings
  cargo test --quiet --locked
  cargo build --quiet --locked

# Without the models, which only `just reader` downloads.
[working-directory: 'server/reader']
check-reader:
  cargo fmt
  cargo clippy --quiet --locked --all-targets -- -D warnings
  cargo test --quiet --locked

# Format, lint and test the rules for stock and products, which the server uses.
[working-directory: 'rules']
check-rules:
  cargo fmt --all
  cargo clippy --quiet --locked --workspace --all-targets -- -D warnings
  cargo test --quiet --locked

# Build the rules as a Swift module, if they have changed. Needs Rust from rustup, and says so.
rules-ios:
  rules/apps/build-ios.sh

[working-directory: 'ios']
generate: rules-ios
  xcodegen generate --quiet

[working-directory: 'ios']
build-ios: generate
  xcodebuild -project Tinkeeper.xcodeproj -scheme Tinkeeper -destination 'platform=iOS Simulator,name={{simulator}}' -derivedDataPath DerivedData build | xcbeautify --quiet

# Find texts of the iPhone app that are unfinished, not used, or not in the catalog.
[working-directory: 'ios']
check-texts:
  uv run --no-project --python 3.14 python -m unittest -q test_texts
  uv run --no-project --python 3.14 python texts.py check

[working-directory: 'ios']
test-ios: check-texts generate
  xcodebuild -project Tinkeeper.xcodeproj -scheme Tinkeeper -destination 'platform=iOS Simulator,name={{simulator}}' -derivedDataPath DerivedData test | xcbeautify --quiet

# Test the iPhone app with a real server, which is started for this with an empty database.
[working-directory: 'ios']
test-sync: generate
  #!/usr/bin/env bash
  set -euo pipefail
  data=$(mktemp -d)
  port="${TINKEEPER_TEST_PORT:-8463}"
  export TINKEEPER_DATA_DIR="$data" TINKEEPER_DEV_LOGIN=true TINKEEPER_OPENFOODFACTS_COPY=false TINKEEPER_PUBLIC_URL="http://localhost:$port"
  # There is no such proxy, so nothing asks Open Food Facts.
  (cd ../server && HTTPS_PROXY=http://localhost:9 exec uv run --offline tinkeeper serve --port "$port") >"$data/server.log" 2>&1 &
  server=$!
  trap 'kill $server; wait $server 2>/dev/null || true; rm -rf "$data"' EXIT
  curl --silent --fail --retry 50 --retry-delay 1 --retry-connrefused --output /dev/null "http://localhost:$port/login" || { cat "$data/server.log"; exit 1; }
  export TEST_RUNNER_TINKEEPER_TEST_SERVER="http://localhost:$port"
  xcodebuild -project Tinkeeper.xcodeproj -scheme Tinkeeper -destination 'platform=iOS Simulator,name={{simulator}}' -derivedDataPath DerivedData -only-testing:TinkeeperTests/RealServerTests test | xcbeautify --quiet

[working-directory: 'android']
build-android:
  ./gradlew assembleDebug

# Build the Android app and install it on the connected phone or emulator.
[working-directory: 'android']
install-android:
  ./gradlew installDebug

[working-directory: 'android']
test-android:
  ./gradlew testDebugUnitTest lintDebug

check: check-server test-ios
