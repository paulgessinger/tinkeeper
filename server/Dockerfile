# The Tinkeeper server. Built from the root of the repository, see README.md.

FROM rust:1-slim-trixie AS importer
WORKDIR /importer
ENV CARGO_NET_RETRY=10
COPY server/importer/Cargo.toml server/importer/Cargo.lock ./
RUN mkdir src && touch src/lib.rs src/main.rs && cargo fetch --locked
COPY server/importer/src src
RUN cargo build --release --locked --offline --bin tinkeeper-offimport

# What browsers need to read expiry dates
FROM python:3.14-slim-trixie AS reader
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates gcc libc6-dev
COPY --from=rust:1-slim-trixie /usr/local/rustup /usr/local/rustup
COPY --from=rust:1-slim-trixie /usr/local/cargo /usr/local/cargo
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /bin/
ENV PATH=/usr/local/cargo/bin:$PATH RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo \
    CARGO_NET_RETRY=10 UV_PYTHON_DOWNLOADS=never
RUN rustup target add wasm32-unknown-unknown
WORKDIR /server/reader
COPY server/reader/fetch.sh ./
RUN ./fetch.sh
COPY rules /rules
COPY server/reader ./
RUN RUSTUP_TOOLCHAIN=$(rustup show active-toolchain | cut -d' ' -f1) ./build.sh /dates

FROM python:3.14-slim-trixie AS build
# Rust builds the rules for the Python of this image.
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev
COPY --from=rust:1-slim-trixie /usr/local/rustup /usr/local/rustup
COPY --from=rust:1-slim-trixie /usr/local/cargo /usr/local/cargo
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /bin/
ENV PATH=/usr/local/cargo/bin:$PATH RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo \
    CARGO_NET_RETRY=10 UV_COMPILE_BYTECODE=1 UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
WORKDIR /app
COPY server/pyproject.toml server/uv.lock ./
# uv.lock says where the rules are, seen from here.
COPY rules/python/pyproject.toml /rules/python/
RUN uv sync --locked --no-dev --no-install-project --no-install-package tinkeeper-rules
COPY rules /rules
RUN uv sync --locked --no-dev --no-install-project
COPY server/README.md ./
COPY server/src src
COPY --from=reader /dates src/tinkeeper/static/dates
RUN uv sync --locked --no-dev --no-editable

FROM python:3.14-slim-trixie
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin tinkeeper \
    && install -d -o tinkeeper -g tinkeeper /data
COPY --from=build /app/.venv /app/.venv
COPY --from=importer /importer/target/release/tinkeeper-offimport /usr/local/bin/
ENV PATH=/app/.venv/bin:$PATH PYTHONUNBUFFERED=1 TINKEEPER_DATA_DIR=/data
USER tinkeeper
VOLUME /data
EXPOSE 8377
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s \
    CMD ["python", "-c", "import urllib.request as r; r.urlopen('http://127.0.0.1:8377/healthz', timeout=4)"]
CMD ["tinkeeper", "serve", "--host", "0.0.0.0"]
