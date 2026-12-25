"""Open Food Facts: asking its API, and converting its records to ``ProductInfo``."""

import json
import math
import os
import re
import time
from collections import deque
from collections.abc import Callable
from pathlib import Path
from tempfile import NamedTemporaryFile
from threading import BoundedSemaphore, Lock
from typing import Any, cast
from uuid import UUID

import httpx2
import tinkeeper_rules

from tinkeeper.models import ProductInfo

SOURCE = "openfoodfacts"

API = "https://world.openfoodfacts.org/api/v2/product"
NAME = "Tinkeeper/0.1"
FIELDS = tinkeeper_rules.OPEN_FOOD_FACTS_FIELDS


# Converting records, which the rules do, so that the apps get the same without a server.


def to_product_info(code: str, payload: dict[str, Any]) -> ProductInfo:
    """Never fails: what cannot be understood becomes ``None``."""
    return ProductInfo.model_validate_json(tinkeeper_rules.product_info(code, _write(payload)))


def picture_url(payload: dict[str, Any]) -> str | None:
    """The small front picture, if it is where Open Food Facts keeps its pictures."""
    return tinkeeper_rules.picture_url(_write(payload))


def _write(payload: dict[str, Any]) -> str:
    known = {field: payload[field] for field in FIELDS if field in payload}
    # Without broken Unicode, which nothing else can read
    return json.dumps(known, ensure_ascii=False).encode(errors="ignore").decode()


# Asking the API.

# The limit is 15 per minute. The extra seconds allow for requests that arrive late.
REQUESTS = 15
# Of those, so that one household cannot use up all of them.
REQUESTS_OF_ONE = 10
PERIOD = 63.0
FIRST_DELAY = 10.0
LONGEST_DELAY = 3600.0

PICTURE_LIMIT = 2 * 1024 * 1024
PICTURE_SECONDS = 20.0
PICTURE_RETRY = 60.0


class Unavailable(Exception):
    """There is no answer now. This says nothing about the product."""


def _headers(contact: str | None) -> dict[str, str]:
    return {"User-Agent": f"{NAME} ({contact})" if contact else NAME}


class Client:
    """Use the one instance below, because the limits apply to the whole process."""

    def __init__(
        self,
        transport: httpx2.BaseTransport | None = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._http = httpx2.Client(
            transport=transport,
            timeout=httpx2.Timeout(5, connect=3),
            follow_redirects=False,
        )
        self._clock = clock
        self._lock = Lock()
        self._sent: deque[tuple[float, UUID]] = deque(maxlen=REQUESTS)
        self._failures = 0
        self._failed_at = -math.inf
        self._blocked_until = -math.inf
        self._picture_slots = BoundedSemaphore(2)
        self._picture_retry: dict[str, float] = {}

    def fetch(self, code: str, household_id: UUID, contact: str | None) -> dict[str, Any] | None:
        """The record as it is upstream, or ``None`` if there is none.

        The household is only for sharing the limit. Open Food Facts is not told who asks, only
        how to reach whoever runs this server. Without this address nothing is sent.
        """
        if contact is None:
            raise Unavailable
        started = self._take_turn(household_id)
        try:
            response = self._http.get(
                f"{API}/{code}", params={"fields": ",".join(FIELDS)}, headers=_headers(contact)
            )
        except httpx2.HTTPError as error:
            self._failed(started)
            raise Unavailable from error
        if response.status_code in (200, 404):
            try:
                answer = response.json()
            except ValueError, RecursionError:
                answer = None
            if isinstance(answer, dict):
                values = cast(dict[str, Any], answer)
                product = values.get("product")
                if response.status_code == 200 and isinstance(product, dict):
                    self._succeeded()
                    return cast(dict[str, Any], product)
                # A 404 without this comes from something else than the product database.
                if values.get("status") == 0:
                    self._succeeded()
                    return None
        self._failed(started, response.headers.get("Retry-After"))
        raise Unavailable

    def _take_turn(self, household_id: UUID) -> float:
        with self._lock:
            now = self._clock()
            if now < self._blocked_until:
                raise Unavailable
            recent = [asker for sent, asker in self._sent if now - sent < PERIOD]
            if len(recent) >= REQUESTS or recent.count(household_id) >= REQUESTS_OF_ONE:
                raise Unavailable
            self._sent.append((now, household_id))
            return now

    def _succeeded(self) -> None:
        with self._lock:
            self._failures = 0

    def _failed(self, started: float, retry_after: str | None = None) -> None:
        with self._lock:
            if started <= self._failed_at:
                return  # Sent before the last failure was known, so not a new one
            self._failed_at = self._clock()
            self._failures += 1
            delay = FIRST_DELAY * 2 ** min(self._failures - 1, 20)
            if retry_after and re.fullmatch(r"[0-9]{1,6}", retry_after):
                delay = max(delay, float(retry_after))
            self._blocked_until = self._failed_at + min(delay, LONGEST_DELAY)

    def fetch_picture(
        self, code: str, payload: dict[str, Any], folder: Path, contact: str | None
    ) -> Path | None:
        """The stored picture, fetched first if necessary. ``None`` if there is none now.

        Pictures are not part of the API, so the contact address is not needed for them.
        """
        if stored := _stored_picture(code, folder):
            return stored
        url = picture_url(payload)
        if url is None or self._clock() < self._picture_retry.get(code, -math.inf):
            return None
        # Open Food Facts asks for pictures one at a time. Do not keep too many waiting.
        if not self._picture_slots.acquire(timeout=10):
            return None
        try:
            if stored := _stored_picture(code, folder):
                return stored
            if path := self._download_picture(code, url, folder, contact):
                return path
        finally:
            self._picture_slots.release()
        with self._lock:
            now = self._clock()
            retry = {c: until for c, until in self._picture_retry.items() if until > now}
            self._picture_retry = retry | {code: now + PICTURE_RETRY}
        return None

    def _download_picture(
        self, code: str, url: str, folder: Path, contact: str | None
    ) -> Path | None:
        folder.mkdir(parents=True, exist_ok=True)
        deadline = self._clock() + PICTURE_SECONDS
        with NamedTemporaryFile(dir=folder, prefix=".download-", delete=False) as file:
            temporary = Path(file.name)
            try:
                with self._http.stream("GET", url, headers=_headers(contact)) as response:
                    if response.status_code != 200:
                        return None
                    start, size = b"", 0
                    for chunk in response.iter_bytes():
                        size += len(chunk)
                        if size > PICTURE_LIMIT or self._clock() > deadline:
                            return None
                        if len(start) < 12:
                            start += chunk[:12]
                        file.write(chunk)
                file.close()
                suffix = _picture_suffix(start)
                if suffix is None:
                    return None
                path = folder / f"{code}{suffix}"
                os.replace(temporary, path)
                return path
            except httpx2.HTTPError:
                return None
            finally:
                # Windows cannot delete an open file.
                file.close()
                temporary.unlink(missing_ok=True)


def _picture_suffix(start: bytes) -> str | None:
    if start.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if start.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if start[:4] == b"RIFF" and start[8:12] == b"WEBP":
        return ".webp"
    return None


def _stored_picture(code: str, folder: Path) -> Path | None:
    paths = (folder / f"{code}{suffix}" for suffix in (".jpg", ".png", ".webp"))
    return next((path for path in paths if path.is_file()), None)


client = Client()
