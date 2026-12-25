"""The rules for stock and products, written in Rust (`rules/`). All texts are JSON."""

from typing import final

OPEN_FOOD_FACTS_FIELDS: list[str]
"""What ``product_info`` reads, to ask the API for."""

EXPORT_END: str
"""The end of an exported file, see ``export_start``."""

class Refused(Exception):
    """``args`` are the index of the command, the code and the message."""

class NotUnderstood(Exception):
    """The command is from a newer app. This says nothing about whether it is possible."""

def product_info(code: str, product: str) -> str:
    """A record of Open Food Facts as ``ProductInfo``. Never fails."""

def picture_url(product: str) -> str | None:
    """Only if it is where Open Food Facts keeps its pictures."""

def only_known(rows: str) -> str:
    """Rows without the fields that do not belong to them, as phones get them."""

def codes_in_file(file: str) -> list[str]:
    """Barcodes whose records ``import_file`` should know. Raises ``Refused``."""

@final
class Household:
    """The rows of one household. Never changes: a change makes another one."""

    @staticmethod
    def load(rows: str, change: int) -> Household: ...
    @property
    def change(self) -> int:
        """The number of the household that this belongs to."""

    def rows(self) -> str:
        """All of them, as ``load`` takes them."""

    def with_rows(self, rows: str) -> Household:
        """Also has these rows, such as a part of the history."""

    def without_history(self) -> Household: ...
    def apply(self, commands: str, known: str, user_id: str, now: str) -> tuple[Household, str]:
        """All of them or none. Raises ``Refused``.

        ``known`` are commands with the same ids that were answered before, with their ``refusal``
        if they have one. Returns whether each one is ``repeated``, and the ``rows`` to store.
        """

    def needed(self, sent: str) -> str:
        """What ``answer`` needs for a command: the ``ids`` of commands and events, and the product
        whose ``transfers_of`` it. Raises ``NotUnderstood``.

        Ask again when the events with these ids are there. See ``household.rs``.
        """

    def answer(
        self, sent: str, known: str, user_id: str, device_id: str, now: str
    ) -> tuple[Household, str]:
        """One command that may be old. Raises ``NotUnderstood``.

        Returns the ``refusal`` or none, whether it ``is_repeated``, the ``rows`` to store, and
        ``made_at`` as it has to be stored.
        """

    def is_empty(self) -> bool:
        """Nothing that somebody has entered, except locations and what was deleted since."""

    def export_start(self, about: str) -> str:
        """Everything as one file, see ``api/export.md``, up to the history. After it come all
        parts of ``export_history``, and ``EXPORT_END``.

        ``about`` has the name of the ``household``, ``exported_at``, ``receipts`` and
        ``receipt_links``.
        """

    def export_history(self, rows: str, is_first: bool) -> str:
        """For the rows of the next events, in the order of the history."""

    def import_file(self, file: str, seed: str, user_id: str, now: str) -> tuple[str, list[str]]:
        """What to store to have what is in a file: ``receipts``, ``receipt_links`` and the number
        (``change``) that the household has then, and all rows, in parts to save memory. Each row
        only refers to those before it. Raises ``Refused``.

        ``is_repeated`` if the same file was stored with the same ``seed`` before.
        """

    def location(self, location_id: str) -> str | None: ...
    def current_parent(self, parent_id: str) -> str:
        """What it was merged into, or itself."""

    def lot(self, lot_id: str) -> str | None:
        """Also if it is empty by now."""

    def stock(self, today: str) -> str: ...
    def list_products(self) -> str: ...
    def search_parents(self, query: str) -> str: ...
    def parent_detail(self, parent_id: str) -> str: ...
    def product_ids(self) -> list[str]: ...
    def product(self, product_id: str, with_deleted: bool) -> str | None: ...
    def event(self, event_id: str) -> str | None: ...
    def event_result(self, event_id: str, replayed: bool) -> str | None: ...
    def list_inbox(self) -> str: ...
    def inbox_item(self, item_id: str) -> str | None: ...
    def look_up(self, code: str) -> str: ...
