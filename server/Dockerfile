# The Tinkeeper server. Build it in this folder, see README.md.

FROM rust:1-slim-trixie AS importer
WORKDIR /importer
ENV CARGO_NET_RETRY=10
COPY importer/Cargo.toml importer/Cargo.lock ./
RUN mkdir src && touch src/main.rs && cargo fetch --locked
COPY importer/src src
RUN cargo build --release --locked --offline

FROM python:3.14-slim-trixie AS build
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /bin/
ENV UV_COMPILE_BYTECODE=1 UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-dev --no-install-project
COPY README.md ./
COPY src src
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
