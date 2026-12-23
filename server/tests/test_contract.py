"""The files in ``api/`` are what the iOS app is built and tested against."""

import json
from pathlib import Path
from typing import Any

import pytest
from pydantic import TypeAdapter

from tinkeeper import models
from tinkeeper.app import build_app

API = Path(__file__).parents[2] / "api"

EXAMPLES: dict[str, Any] = {
    "stock": models.Stock,
    "parent": models.ParentDetail,
    "products": models.ProductList,
    "history": models.History,
    "inbox": list[models.InboxItem],
    "lookup-known": models.BarcodeLookup,
    "lookup-found": models.BarcodeLookup,
    "lookup-not-found": models.BarcodeLookup,
    "event-result": models.EventResult,
    "session": models.Session,
    "error": models.ErrorResponse,
    "request-add": models.EventRequest,
    "request-use": models.EventRequest,
    "request-correct": models.EventRequest,
    "request-move": models.EventRequest,
    "request-set-expiry": models.EventRequest,
    "request-set-weight": models.EventRequest,
    "request-merge": models.ParentMerge,
    "request-parent-update": models.ParentUpdate,
    "request-undo": models.EventRequest,
    "request-product": models.ProductCreate,
    "request-product-update": models.ProductUpdate,
}


def test_description_is_up_to_date() -> None:
    stored = json.loads((API / "openapi.json").read_text("utf-8"))
    assert stored == build_app().openapi(), "Run `just openapi`"


def test_every_example_is_checked() -> None:
    assert {file.stem for file in (API / "examples").glob("*.json")} == set(EXAMPLES)


@pytest.mark.parametrize("name", EXAMPLES)
def test_example(name: str) -> None:
    adapter = TypeAdapter[Any](EXAMPLES[name])
    text = (API / "examples" / f"{name}.json").read_text("utf-8")
    parsed = adapter.validate_json(text)
    if not name.startswith("request-"):
        # Responses always carry every field, so the examples have to as well.
        assert adapter.dump_python(parsed, mode="json") == json.loads(text)
