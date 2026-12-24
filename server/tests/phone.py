"""A phone that keeps the rows of the server and a queue of commands, as the apps are going to."""

import json
from typing import Any, cast
from uuid import UUID, uuid4

from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, Engine, select
from tinkeeper_rules import Household, only_known

from tinkeeper import auth, rules
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.schema import events, sessions

type Json = dict[str, Any]
type Rows = dict[tuple[str, ...], Json]


class Phone:
    def __init__(self, app: FastAPI, settings: Settings, user_id: UUID) -> None:
        with cast(Engine, app.state.engine).connect() as db:
            with transaction(db):
                token, _ = auth.create_session(db, user_id, "app", settings.app_session_lifetime)
            this = sessions.c.token_hash == auth.hash_secret(token)
            self.id = db.scalars(select(sessions.c.id).where(this)).one()
        self.user_id = user_id
        self.client = TestClient(app, headers={"Authorization": f"Bearer {token}"})
        self.rows: Rows = {}
        self.position: Json | None = None
        self.queue: list[Json] = []
        self.refused: dict[str, str] = {}
        self.parts = 0

    @property
    def number(self) -> int | None:
        return None if self.position is None else self.position["change"]

    @property
    def is_complete(self) -> bool:
        return self.position is not None and self.position["after"] is None

    def make(self, content: Json, /, **more: Any) -> str:
        """Puts it into the queue."""
        command = {"id": str(uuid4()), "made_at": now().isoformat(), "seen": self.number}
        self.queue.append(command | {"content": content} | more)
        return self.queue[-1]["id"]

    def send(self, count: int = 100) -> Json:
        """One request, whose answer can still be lost."""
        body = {"position": self.position, "commands": self.queue[:count]}
        response = self.client.post("/api/v1/sync", json=body)
        assert response.status_code == 200, response.text
        return response.json()

    def take_over(self, answer: Json) -> None:
        for result, command in zip(answer["results"], list(self.queue), strict=False):
            assert result["id"] == command["id"]
            if result["refusal"]:
                self.refused[result["id"]] = result["refusal"]["code"]
            self.queue.remove(command)
        if answer["starts_over"]:
            self.rows = {}
        for row in answer["rows"]:
            if row["table"] == "gone":
                self.rows.pop((row["row"]["thing"], row["row"]["id"]), None)
            self.rows[key(row)] = row
        self.position = answer["position"]
        self.parts += 1

    def sync(self) -> None:
        """Until everything was sent and received."""
        self.take_over(self.send())
        while self.queue or not self.is_complete:
            self.take_over(self.send())

    def shown(self) -> Household:
        """What the pages show: the queue on top of what the server says."""
        home = Household.load(rules.write(list(self.rows.values())), self.number or 0)
        for command in self.queue:
            home = self.replay(home, command)[0]
        return home

    def replay(self, home: Household, command: Json) -> tuple[Household, Json]:
        ids = str(self.user_id), str(self.id)
        home, result = home.answer(json.dumps(command), "[]", *ids, command["made_at"])
        return home, json.loads(result)


def key(row: Json) -> tuple[str, ...]:
    values = row["row"]
    if row["table"] == "gone":
        return "gone", values["thing"], values["id"]
    return row["table"], values["code" if row["table"] == "record" else "id"]


def in_database(db: Connection, household_id: UUID) -> Rows:
    """What every phone has to have in the end."""
    db.rollback()
    ids = {
        "event": db.scalars(select(events.c.id).where(events.c.household_id == household_id)).all()
    }
    found = [*rules.rows(db, household_id), *rules.rows(db, household_id, ids)]
    return {key(row): row for row in json.loads(only_known(rules.write(found)))}


def without_old_records(rows: Rows) -> Rows:
    """A phone keeps what it knows about a barcode that was removed."""
    codes = {b["code"] for row in rows.values() for b in row["row"].get("barcodes", ())}
    codes |= {row["row"]["code"] for row in rows.values() if row["table"] == "inbox"}
    return {k: row for k, row in rows.items() if k[0] != "record" or k[1] in codes}
