"""The servers that the copy of Open Food Facts comes from: Open Food Facts itself, with its
exports, and the registry with the product files. Also starts the programs that ask them."""

import gzip
import hashlib
import json
import re
import subprocess
import sys
from collections.abc import Callable, Generator
from contextlib import contextmanager
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from subprocess import PIPE
from threading import Thread
from typing import Any

import pytest

from tinkeeper.config import Settings

NUTELLA = "3017620422003"
SPAGHETTI = "8076800195057"
UNKNOWN = "4000000002741"

_BUILT = Path(__file__).parents[1] / "importer" / "target" / "debug"
_SUFFIX = ".exe" if sys.platform == "win32" else ""
IMPORTER = _BUILT / f"tinkeeper-offimport{_SUFFIX}"
PUBLISHER = _BUILT / f"tinkeeper-offpublish{_SUFFIX}"

EXPORT = "openfoodfacts-products.jsonl.gz"
DAY = 86400
EXPORTED = datetime(2026, 12, 22, 10, tzinfo=UTC)
START = int(EXPORTED.timestamp()) - 4 * DAY

type Record = dict[str, Any]


def record(code: str, name: str | None = None, modified: int = 1000, **values: Any) -> Record:
    named = {"lang": "de", "product_name": name} if name else {}
    return {"code": code, "last_modified_t": modified} | named | values


class UpdateFailed(Exception):
    pass


class Upstream:
    """The changes are one file per day, from ``START``."""

    def __init__(self) -> None:
        self.export = [
            record(NUTELLA, "Nutella", quantity="400 g", product_quantity=400),
        ]
        self.changes: list[list[Record]] = [[], [], [], []]
        self.first = 0
        # What the registry has, by tag and by hash
        self.manifests: dict[str, bytes] = {}
        self.blobs: dict[str, bytes] = {}
        self.is_registry_down = False
        self.now = int(EXPORTED.timestamp())
        # Where the connection breaks during large files
        self.break_at: list[int] = []
        self.etag = '"1"'
        self.status = 200
        self.requests: list[str] = []
        self.senders: set[str | None] = set()
        self.ranges: list[str | None] = []
        self.on_request: Callable[[], None] = lambda: None
        self.address = ""

    # The programs

    def start_update(self, settings: Settings, *options: str) -> subprocess.Popen[str]:
        """Without product files, it goes on with the exports at once."""
        path = settings.openfoodfacts_path
        options = ("--space-needed", "0", "--patience", "0", *self._options, *options)
        return subprocess.Popen([IMPORTER, path, *options], stdout=PIPE, stderr=PIPE, text=True)

    def update(self, settings: Settings, *options: str) -> str:
        with self.start_update(settings, *options) as process:
            output, errors = process.communicate(timeout=20)
        if process.returncode:
            raise UpdateFailed(errors)
        return output

    def publish(self, folder: Path, *options: str) -> str:
        """Make the product files, and send what is new to the registry."""
        command = [PUBLISHER, folder, *self._options, *options]
        process = subprocess.run(command, capture_output=True, text=True, timeout=30, check=False)
        if process.returncode:
            raise UpdateFailed(process.stderr)
        for blob in (folder / "blobs").iterdir():
            assert hashlib.sha256(blob.read_bytes()).hexdigest() == blob.name
            self.blobs[blob.name] = blob.read_bytes()
        for manifest in folder.glob("*.json"):
            self.manifests[manifest.stem] = manifest.read_bytes()
        return process.stdout

    @property
    def _options(self) -> list[str]:
        registry = f"{self.address}/v2/products"
        options = {"registry": registry, "source": self.address, "first-delay": 0, "now": self.now}
        return [text for name, value in options.items() for text in (f"--{name}", str(value))]

    # The servers

    def name(self, day: int) -> str:
        start = START + day * DAY
        return f"openfoodfacts_products_{start}_{start + DAY}.json.gz"

    def answer(self, request: BaseHTTPRequestHandler) -> None:
        self.on_request()
        path = request.path.partition("?")[0]
        name = path.rpartition("/")[2]
        if path.startswith(("/v2/", "/token", "/storage/")):
            return self._answer_from_registry(request, path, name)
        self.requests.append(name)
        self.senders.add(request.headers.get("User-Agent"))
        days = range(self.first, len(self.changes))
        if self.status != 200:
            return self.send(request, b"", self.status)
        if name == "index.txt":
            return self.send(request, "".join(f"{self.name(d)}\n" for d in reversed(days)).encode())
        for day in days:
            if name == self.name(day):
                return self.send(request, _compress(self.changes[day]))
        assert name == EXPORT
        self._send_part(request, _compress(self.export))

    def _answer_from_registry(self, request: BaseHTTPRequestHandler, path: str, name: str) -> None:
        """Like ghcr.io: with a token for everyone, and the files on another server."""
        sender = request.headers.get("User-Agent") or ""
        assert "@" not in sender, "The contact address is only for Open Food Facts"
        if self.is_registry_down:
            return self.send(request, b"", 503)
        if path == "/token":
            assert "scope=repository" in request.path
            return self.send(request, b'{"token": "abc"}')
        if path.startswith("/storage/"):
            assert request.headers.get("Authorization") is None
            self.requests.append(name)
            return self._send_part(request, self.blobs[name])
        if request.headers.get("Authorization") != "Bearer abc":
            wanted = f'Bearer realm="{self.address}/token",service="x",scope="repository:x:pull"'
            return self.send(request, b"", 401, {"WWW-Authenticate": wanted})
        if match := re.fullmatch(r"/v2/products/blobs/sha256:([0-9a-f]{64})", path):
            other = self.address.replace("127.0.0.1", "localhost")
            return self.send(request, b"", 307, {"Location": f"{other}/storage/{match[1]}"})
        self.requests.append(name)
        assert path == f"/v2/products/manifests/{name}"
        assert request.headers["Accept"] == "application/vnd.oci.image.manifest.v1+json"
        if manifest := self.manifests.get(name):
            return self.send(request, manifest)
        self.send(request, b'{"errors": [{"code": "MANIFEST_UNKNOWN"}]}', 404)

    def _send_part(self, request: BaseHTTPRequestHandler, content: bytes) -> None:
        self.ranges.append(request.headers.get("Range"))
        start = int(request.headers.get("Range", "bytes=0-")[6:-1])
        end = self.break_at.pop(0) if self.break_at else None
        length = None if end is None else max(end - start, 0)
        self.send(request, content[start:], 206 if start else 200, end=length)

    def send(
        self,
        request: BaseHTTPRequestHandler,
        body: bytes,
        status: int = 200,
        headers: dict[str, str] | None = None,
        end: int | None = None,
    ) -> None:
        request.send_response(status)
        request.send_header("ETag", self.etag)
        request.send_header("Last-Modified", EXPORTED.strftime("%a, %d %b %Y %H:%M:%S GMT"))
        request.send_header("Content-Length", str(len(body)))
        for name, value in (headers or {}).items():
            request.send_header(name, value)
        request.end_headers()
        # If it is less than that, the connection breaks.
        request.wfile.write(body[:end])


def _compress(records: list[Record]) -> bytes:
    return gzip.compress("\n".join(json.dumps(it) for it in records).encode(), mtime=0)


@contextmanager
def running_upstream() -> Generator[Upstream]:
    if not IMPORTER.exists() or not PUBLISHER.exists():
        pytest.fail("The programs that are tested here are missing: run `just importer`")
    upstream = Upstream()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            upstream.answer(self)

        def log_message(self, format: str, *args: object) -> None:
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        upstream.address = f"http://127.0.0.1:{server.server_port}"
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        yield upstream
        server.shutdown()
        thread.join()
