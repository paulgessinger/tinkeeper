"""An authenticator in software, together with what the browser and our script add."""

import hashlib
import json
import re
import secrets
from base64 import urlsafe_b64decode, urlsafe_b64encode
from dataclasses import dataclass, field
from html import unescape
from typing import Any

import cbor2
from cryptography.hazmat.primitives.asymmetric.ec import (
    ECDSA,
    SECP256R1,
    EllipticCurvePrivateKey,
    generate_private_key,
)
from cryptography.hazmat.primitives.hashes import SHA256
from fastapi.testclient import TestClient
from httpx2 import Response

ORIGIN = "https://tinkeeper.example.org"
SAME_SITE = {"Sec-Fetch-Site": "same-origin"}

PRESENT, VERIFIED, HAS_KEY = 0x01, 0x04, 0x40


def encode(data: bytes) -> str:
    return urlsafe_b64encode(data).rstrip(b"=").decode()


def decode(text: str) -> bytes:
    return urlsafe_b64decode(text + "=" * (-len(text) % 4))


@dataclass
class Credential:
    user_id: bytes
    id: bytes = field(default_factory=lambda: secrets.token_bytes(20))
    key: EllipticCurvePrivateKey = field(default_factory=lambda: generate_private_key(SECP256R1()))


class Authenticator:
    """Holds the passkeys of one person. The attributes make it misbehave."""

    def __init__(self) -> None:
        self.credentials: list[Credential] = []
        self.origin = ORIGIN
        self.verifies = True
        self.count = 0
        """Stays 0, as for passkeys that are synchronised between devices."""

    def create(self, options: dict[str, Any]) -> str:
        assert options["authenticatorSelection"]["userVerification"] == "required"
        assert options["authenticatorSelection"]["residentKey"] == "required"
        known = {decode(item["id"]) for item in options.get("excludeCredentials", [])}
        assert not known & {credential.id for credential in self.credentials}
        credential = Credential(decode(options["user"]["id"]))
        numbers = credential.key.public_key().public_numbers()
        x, y = numbers.x.to_bytes(32), numbers.y.to_bytes(32)
        key = cbor2.dumps({1: 2, 3: -7, -1: 1, -2: x, -3: y})
        attested = bytes(16) + len(credential.id).to_bytes(2) + credential.id + key
        data = self._data(options["rp"]["id"], HAS_KEY) + attested
        self.credentials.append(credential)
        response = {
            "clientDataJSON": encode(self._client_data("webauthn.create", options["challenge"])),
            "attestationObject": encode(
                cbor2.dumps({"fmt": "none", "attStmt": {}, "authData": data})
            ),
        }
        return self._answer(credential, response)

    def get(self, options: dict[str, Any], credential: Credential | None = None) -> str:
        assert options["userVerification"] == "required"
        credential = credential or self.credentials[-1]
        client_data = self._client_data("webauthn.get", options["challenge"])
        data = self._data(options["rpId"], 0)
        signed = data + hashlib.sha256(client_data).digest()
        response = {
            "clientDataJSON": encode(client_data),
            "authenticatorData": encode(data),
            "signature": encode(credential.key.sign(signed, ECDSA(SHA256()))),
            "userHandle": encode(credential.user_id),
        }
        return self._answer(credential, response)

    def _client_data(self, kind: str, challenge: str) -> bytes:
        return json.dumps({"type": kind, "challenge": challenge, "origin": self.origin}).encode()

    def _data(self, host: str, flags: int) -> bytes:
        flags |= PRESENT | (VERIFIED if self.verifies else 0)
        return hashlib.sha256(host.encode()).digest() + bytes([flags]) + self.count.to_bytes(4)

    def _answer(self, credential: Credential, response: dict[str, str]) -> str:
        id = encode(credential.id)
        return json.dumps({"id": id, "rawId": id, "type": "public-key", "response": response})


def options_in(page: Response) -> dict[str, Any]:
    """What the script would read."""
    found = re.search(r'data-options="([^"]*)"', page.text)
    assert found is not None, page.text
    return json.loads(unescape(found[1]))


def link_in(page: Response) -> str:
    """From the page that shows a new link."""
    assert page.status_code == 200, page.text
    found = re.search(r'id="link" value="([^"]*)"', page.text)
    assert found is not None
    assert found[1].startswith(f"{ORIGIN}/invite#")
    return unescape(found[1])


def open_link(browser: TestClient, link: str) -> Response:
    token = link.partition("#")[2]
    return browser.post("/invite", data={"token": token}, headers=SAME_SITE)


def accept(
    browser: TestClient, link: str, name: str = "", household: str = "", device: Any = None
) -> Response:
    """Open the link and create a passkey."""
    page = open_link(browser, link)
    assert page.status_code == 200, page.text
    data = {
        "token": link.partition("#")[2],
        "name": name,
        "household": household,
        "passkey": (device or Authenticator()).create(options_in(page)),
    }
    return browser.post("/invite/accept", data=data, headers=SAME_SITE)


def sign_in(browser: TestClient, device: Authenticator, query: str = "") -> Response:
    options = options_in(browser.get(f"/login{query}"))
    data = {"passkey": device.get(options)}
    return browser.post(f"/login/passkey{query}", data=data, headers=SAME_SITE)
