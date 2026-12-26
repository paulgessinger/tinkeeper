# Commands

A command is one change that somebody made: taking something out, a new name, a barcode, a merge. Phones keep them until a server has answered, and the server makes them out of the forms of the web pages and the requests of its API. `rules/` says what each one does. `rules/src/command.rs` has the types, `rules/tests/commands.json` an example of every one.

Phones send them with `POST /api/v1/sync`, see "Syncing" in `README.md`. The iPhone app does, also for what is changed while it has a connection. `docs/plans/local-mode.md` has the plan.

**A phone can keep commands for years** before it connects to a server, so every server has to understand what any version of an app has ever written:

- Types, fields and units can be added, but never removed or given another meaning.
- A new field is optional, and leaving it out means what it meant before.
- Examples in `commands.json` are added, but never changed.

A household that a phone brings along is sent as these commands, with their ids and times, from the first one on. Before, the phone puts in the ids of the server's locations and leaves out the commands that change locations: each location becomes one that is there. If somebody wants to have one added, a `create_location` with a new id comes first. As several locations can become one, a `move` can lead to where the items are already, which does nothing. The phone adds an `edit_product` for what it knows about a product and the server does not. If the server has refused all of them and is still empty, the phone sends them again with other ids. `rules/src/connect.rs` does this.

If the household on the server has something in it already, only what is there now is sent, as new commands (`rules/src/merge.rs`): `create_parent`, `create_product`, `set_barcode`, `add` for each lot and `add_to_inbox`. When somebody connects a second time, or has changed something on the phone meanwhile, there can also be `correct`, edits and deletions for what came from this phone before.

## One command

```json
{
  "id": "00000009-0000-4000-8000-000000000003",
  "made_at": "2026-12-24T10:00:00Z",
  "seen": 41,
  "content": {
    "type": "use",
    "lot": {
      "product_id": "00000003-0000-4000-8000-000000000001",
      "location_id": "00000001-0000-4000-8000-000000000001",
      "expires_on": "2027-05-01"
    },
    "count": 1
  }
}
```

| | |
|---|---|
| `id` | Made by the phone. If the command makes an event, the event has the same one |
| `made_at` | By the clock of the phone. If that is ahead, the time of arrival counts, and if it is before 2000, the start of 2000. Stored in whole microseconds |
| `seen` | The number of the household (`change`) as the phone knew it when this was made, and not when it is sent. Left out by a phone that never had a server |

Null is the same as leaving a field out. That is why `edit_parent` has `no_minimum`, and `edit_product` has `clear` and `reset`.

**What is not known stops everything.** With an unknown type, field, unit or shape, a command is not understood (`NotUnderstood`), as doing only a part of it would be something else than what was meant. This is not a refusal: the phone keeps this command and all after it, and says that the server needs an update.

## Types

A **lot** is named by what makes it unique, in `lot`: `product_id`, `location_id`, and `expires_on`, `weight` and `left` if it has them. `left` is what is still in one item that something was taken out of: `{"value": 4, "unit": "pieces"}`. For `add` and `resolve_inbox` these fields stand next to the others.

| Type | Fields | |
|---|---|---|
| `add` | lot, `count`, `price`, `receipt_line_id` | |
| `use`, `discard` | `lot`, `count`, `amount` | With `amount`, only that much of one item, and `count` is 1. The amount is what was taken, never what is left then |
| `move` | `lot`, `count`, `location_id` | |
| `set_expiry` | `lot`, `count`, `expires_on` | Without a date, they have none any more |
| `set_weight` | `lot`, `count`, `weight` | The same |
| `set_left` | `lot`, `count`, `left` | What somebody found in it. Without it, the item is full |
| `correct` | `lot`, `delta` | The difference to what was expected, never the new count |
| `undo` | `event_id` | |
| `add_to_inbox` | `item_id`, `code`, `scans`, `location_id`, `expires_on` | |
| `resolve_inbox` | `item_id`, lot, `items_per_scan`, `price`, `receipt_line_id` | Puts in `scans` × `items_per_scan`, which is what the barcode stood for on the phone. Without it, what it stands for when this arrives. The product needs the barcode, so `create_product` or `set_barcode` come first |
| `discard_inbox` | `item_id` | |
| `create_location`, `rename_location` | `location_id`, `name` | |
| `delete_location` | `location_id` | Only if it was never used, and not the last one |
| `create_parent` | `parent_id`, `name`, `default_location_id`, `minimum`, `asks_for_expiry`, `asks_for_weight`, `asks_for_amount` | |
| `edit_parent` | `parent_id`, and what was changed: the same fields, or `no_minimum` | |
| `delete_parent` | `parent_id`, `product_count` | With its products. `product_count` is how many somebody was told about |
| `merge_parent` | `parent_id`, `into_id` | |
| `create_product` | `product_id`, `parent_id`, `barcode`, `edits` | `edits` has only what somebody typed, not what was looked up |
| `edit_product` | `product_id`, and what was changed: `parent_id`, `edits`, `clear`, `reset` | `clear` makes fields empty on purpose, `reset` removes the local edit |
| `delete_product` | `product_id` | |
| `set_barcode` | `product_id`, `code`, `items_per_scan` | Adds it, or changes `items_per_scan` |
| `remove_barcode` | `product_id`, `code` | |

- **Edits have only what was changed.** Sending the rest too would undo what others did meanwhile.
- **Prices** are for one item: `{"value": 1.29, "currency": "EUR"}`. They and the line of the receipt belong to the event and not to the lot, because purchases at different prices can end up in one lot.
- **Barcodes** are the digits that were scanned. A phone expands UPC-E before.

## Two ways to send them

| | From a queue (`Household::answer`) | From somebody who is waiting (`Household::apply`) |
|---|---|---|
| Used for | Syncing | Web forms, and the other routes of the API |
| Together | Each is a transaction of its own. A refusal does not stop those after it | All in one transaction, or none, as in "new parent product, new product, put 2 in" |
| Something has changed meanwhile | Resolved if it is clear what was meant, otherwise refused | Always refused, as the page can ask at once |
| A refusal | Is stored. Sent again, the same command is refused again, even if it was possible by now | Is not stored. The corrected form can use the same ids |

What was done is stored in both cases, so sending it again does nothing. The same id with other content is refused with `id_reused`.

Commands of one phone have to arrive in the order in which they were made. **Which phone it was** (`device_id`) is stored with the events. Together with `seen` it tells whether the phone knew that an item was moved: it knows what the server had told it, and what it did itself. The server takes the id of the app session for it, so no phone can pretend to be another one. After signing in again it counts as a new phone, which only matters for what it had sent before without getting an answer.

**Locations** can be changed by everyone, like products. Until 25 December 2026 the server refused the three commands for them from phones, with `not_admin`, and older servers still do.

## What comes out

For each command: done, or a refusal with a `code` as in the API and a message. `location_in_use` and `last_location` are only for locations. The first never comes from a queue: a location that was used meanwhile stays, and the command counts as done. `line_done` means that the line of the receipt was put in or left out by somebody else. The app reads everything else from the rows that come with the answer:

- An event with `short` says how many of the items were gone already. If all of them were, `changes` is empty, and the history does not show it. For a part of an item, `amount` is what was really taken, which can be less than the command said.
- A row in `gone` says that something became something else (`became`), or that it was removed. Everything that refers to the old id means the new one from then on, in commands and in rows that are still on the phone.

A phone gets the same result before that by running its queue on the confirmed rows (`Household::replay`). What it shows can differ from what the server says later, as others can be faster.
