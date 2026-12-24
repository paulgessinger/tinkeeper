# Rules

What a change of the household does, and when it is refused: stock, undo, products, parent products, merging, deleting, the inbox, totals, and what is missing. The server and both apps are going to use this library. Nothing uses it yet, see `docs/plans/local-mode.md`.

It has no database, no network and no clock. Rows and commands go in, changed rows or a refusal come out.

    cargo test                            # in rules/
    cargo clippy --all-targets -- -D warnings
    ROUNDS=3000 cargo test --test phones  # more random phones, about a minute

| | |
|---|---|
| `command.rs` | The commands. `api/commands.md` describes the format |
| `rows.rs` | What is stored, and sent to the phones |
| `household.rs` | All rows of a household in memory, and which of them have to be loaded |
| `apply.rs` | Runs commands. Locations, products and inbox |
| `items.rs` | Runs commands that change the stock |
| `views.rs` | From rows to the JSON of the API |
| `names.rs`, `barcodes.rs`, `looks.rs` | Comparing names, checking barcodes, which colours a shape has |
| `drawings.rs` | Generated from `brand/packages.json`. A test fails if it is out of date |

Converting records of Open Food Facts and matching two households are planned to be here too, but are not written.

## Changes that arrive late

`docs/plans/local-mode.md`, "Changes that overlap", has the table. The idea behind it:

- What is clear is done without asking. It is clear where items went if they were moved to one place only. If nothing of a product is left, there is nothing to ask about either.
- Nobody else's work is undone: something that is in use again is not deleted, and what became another thing is not edited.
- What is not clear is refused as a whole, for the app to list.

## Tests

| | |
|---|---|
| `commands.rs` | The format. Its examples in `commands.json` may never change |
| `python.rs` | Random commands of one person do the same as in the Python code before, with every page compared at the end |
| `late.rs` | Every case of the table, and the ways in which it could go wrong |
| `phones.rs` | Two to four phones and a server, with random commands and lost answers. All have to end up with the same rows, and each lot has to be the sum of its changes |

`python.json` was recorded from `stock.py`, `products.py` and `admin.py` at commit `080cebe`. It is only right for the rules of that time: when a rule changes on purpose, remove the steps that show the old one. Five households are kept, with every kind of result. 640 more, with 77,000 commands, were compared once.

### Different from the Python code on purpose

- A parent product that was merged is still found under its old id, and leads to the one it became. It was "not found".
- Every command is recognised when it is sent again, not only events and new things.
- Deleting something that is deleted already is not an error, also for locations.
- Locations are deleted by the rules, with a refusal of their own (`location_in_use`).
