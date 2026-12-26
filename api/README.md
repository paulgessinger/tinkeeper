# API contract

- `openapi.json` is generated from `server/src/tinkeeper/models.py` and `routes/api.py` with `just openapi`. A test fails if it is out of date.
- `examples/` holds one file per important request and response. The server tests check them against the models, the app tests against the Swift and Kotlin types, and the apps can run on them alone (`ExampleAPI`, `ExampleApi`).
- `cases/` holds shared test cases as JSON for rules that have to give the same result everywhere (barcodes, expiry dates, package drawings, server addresses, sizes and the wording of changes). They are currently run by the Rust (`rules`), Python (`server`), and Swift (`ios`) test suites; Android is not wired up yet while on hold. A few intentional or locale-dependent differences stay out of `cases/`:
  - **Event weights**: the web puts an event's weight in parentheses (`"Used 2 Bag of cherries (450 g each)"`), whereas iOS appends it after a comma (`"Used 2 Bag of cherries, 450 g each"`).
  - **`set_expiry` with a date**: formatting a concrete `expires_on` uses `"1 May 2030"` on the web and the device locale on iOS, so `changes.json` only covers `expires_on: null` and absent `dated`.
  - **Web `discard` and non-zero `undo` wording**: the web says `"Threw away …"` and `"Undid a change: <n> … back in"` / `"out again"`, whereas iOS says `"Discarded …"` and `"Undid a change: +<n> …"` / `"−<n> …"`.
  - **6-digit UPC-E in typed barcodes**: iOS `ScannedCode.typed` also expands 6-digit UPC-E codes (without the number system and check digit); `rules` and `server` only expand 8-digit UPC-E.
  - **Large sizes (≥ 1000)**: iOS uses locale-aware grouping (`en_US` formats thousands with a comma), whereas the web formats numbers without grouping separators.
- `commands.md` describes the changes that phones send, `export.md` the file of an exported household, and `products.md` the files with the products of Open Food Facts.

To change the contract: change the models, run `just openapi`, update the examples, `ios/Tinkeeper/Sources/API/Models.swift` and `api/Models.kt` in the Android app, then run `just check` and `just test-android`.

## Rules that the types do not show

- Errors are always `{"error": {"code", "message"}}`. Clients act on the code.
- **Sending again**: every request that creates something carries an id from the phone, and sending it again has no further effect.
  - Events and inbox items: the same id with different content fails with `id_reused`. An event sent again returns `replayed: true` and current counts.
  - Locations, parents and products can be edited after they were created, so the content is not compared. The answer is the entry as it is now.
  - Merging: sending it again returns the parent that was merged into.
- **Minimums**: `held` is what counts towards `minimum`, in its unit. `uncounted` items are not in it, because their weight or size is not known or of another kind. `missing` says what to draw as outlines, so clients do not work it out themselves.
- **Moves** have a `delta` of 0. `moved` says how many items are where now, also for the undo of a move.
- **Sizes** are in `g`, `ml` or `pieces`. The size of a product is at least 0.001. Pieces are whole numbers from 1 to 10000, for a product and in a minimum. A `total` can be more.
- **Prices** are for one item, and belong to the event and not to the lot. `price` and `receipt_line_id` in an "add" are optional. Nothing returns them yet.
- **Looks** (`look`) are the drawing and the palette that the user chose, by their names in `brand/packages.json`. Without one, clients pick them from the id of the product, all in the same way. One that the shape does not have is dropped without an error, also when only the shape changes. Resetting the field goes back to automatic. Clients ignore names they do not know.
- **Weights** are whole grams of one item and belong to the lot (`weight`), for food that is weighed in the shop. In grams, an item counts with the weight of its lot, or else with the size of its product. `asks_for_weight` of a parent only says whether to show a field for it; leaving it out of an update does not change it. Any `add` can have a weight, and so can resolving an inbox item, for each of its items.
- **New weights** (`set_weight`) work like new expiry dates. `weighed` says how many items have which weight now. Without `weight`, it is removed. The `weight` of an event is something else: what one of the items weighs that were added, taken out or corrected.
- **`total`** of a parent is what all its items at home hold together. It is empty if there are none, if it is not known for every item, or if they are of different kinds. An item with a weight counts in grams, whatever the size of its product.
- **A part of an item**: a `use` or `discard` with `amount` takes that much out of one item (`count` is 1), such as 2 of the 6 eggs in a box. An amount is `{"value": 2, "unit": "pieces"}`, always whole, and in the unit of what the item holds: its `weight`, or else the size of its product. If neither is known, or there is not that much in it, it is refused. The item goes into the lot with what is `left` in it, and is gone once that is nothing.
- **`left`** of a lot is what is still in one of its items. Empty means full. It belongs to what makes the lot unique, like the weight, so its id is another one. `add` takes it too, for something that is opened already. `set_left` works like `set_weight`: `measured` says how many items have how much left now, and without `left` they are full.
- **Events about a part** have an `amount`, and a `delta` of 0, or of -1 if that was the rest (and of 1 if that is undone). `left` is what is in the item since then, and empty if it is gone. For events about whole items, `left` is what was in one of them if it was opened.
- **Counts and amounts**: `count` has opened items in it, and `started` says how many. `total` and, for minimums that are an amount, `held` only have what is really left.
- **`asks_for_amount`** of a parent only says whether to ask how much is taken out. Leaving it out of an update does not change it.
- **New expiry dates** (`set_expiry`) work like moves, into the lot with the other date. `dated` says how many items have which date now. Without `expires_on`, the date is removed.
- **Deleting** a product or parent product is refused with `still_in_stock` while something of it is at home. With `product_count`, how many products the user was told about, deleting a parent product is refused with `products_changed` if it has another number by now. Sending it again succeeds. Afterwards it is "not found" everywhere, except that events keep its name; `parent_deleted` says that there is no page to open. Undoing such an event fails with `cannot_undo`. Creating something with the id of what was deleted is `not_found`, too, as it could be an old request.
  - An event sent again after its parent product was deleted still returns `replayed: true`. Its `parent` is then empty, with the name from before.
- **All products** (`GET /products`) also has the parent products that `GET /stock` leaves out. "Unused" are those with a `count` of 0 and no `minimum`.
- **Lots and events** follow the rules in `docs/design.md`, "Stock".
- **Unknown barcodes**: the app puts them in the inbox while scanning. To sort one out, it creates the product with the barcode (`POST /products`) or adds the barcode to an existing one, then resolves the inbox item, which adds the stock.
- **Taking out** starts with a lookup. The app picks a lot from `product.lots` and sends `use` with its id. An empty list means it is not in stock; nothing is sent.
- **Shop-internal barcodes** cannot be stored on a product or in the inbox (`invalid_barcode`).
- **`unavailable`** means that the product database could not be asked. The app treats the item like an unknown one; its information may appear in the inbox later.

- **The history** (`GET /events`, `last_event`) leaves out what a phone sent too late to change anything.

## Syncing

`POST /api/v1/sync` sends the changes of a phone and gets those of everybody else. The iPhone app uses it for everything that it can do without a connection. For an app that has the rows of the household and runs the rules itself (`rules/`), it takes the place of all requests about stock and products. `examples/request-sync.json` and `sync.json` belong together.

```json
{"position": {"change": 812, "id": "…", "after": null}, "commands": ["…"]}
```

**Commands** are those of `commands.md`, in the order in which they were made, at most 100. A request may have 32 kB.

- `results` has one for each command that was done or refused, from the first one on. A refusal is final, and does not stop the commands after it.
- **Those without a result are sent again**, in the next request. If the server took too long, there are fewer results than commands. If `needs_update` is true, the first of them is from a newer app, and it makes no sense to send it before the server was updated.
- Sending a command again gives the same result and has no further effect. So a phone removes commands from its queue only when it has the answer, together with taking over the rows.
- Whoever sends, and from which phone, is known from the session. Commands cannot say it. The answer has both as `user_id` and `device_id`, which a phone needs to run its queue on the new rows with the same result.

**Rows** are all that changed since the position, also by the commands of this request: `{"table": "lot", "row": {…}}`. `rules/src/rows.rs` describes them.

- A row replaces the one with the same table and `id` (`code` for a `record`). A row in `gone` removes the one with the same `thing` and `id`, and has to be kept itself.
- Fields and tables that an app does not know are left out. After an update it may know them, so it then starts again without a position.
- A `record` is what Open Food Facts says about a barcode in a product or in the inbox. If nobody has looked it up yet, there is none: `GET /barcodes/{code}` does that, and the record comes with the next request.

**The position** belongs to the rows and is stored with them, as it is. The first request has none.

- Its `change` is what commands have as `seen`. Use only one with an empty `after` for that.
- With `after`, there is more: ask again at once with the new position. Until it is empty, the rows do not fit together, so nothing of them is shown.
- `starts_over` means that the rows start from the beginning, because there was no position, or because the server does not know it: its database was replaced by a backup. The phone then removes all rows it has, but not its queue.

A phone can only have one of these requests at a time. A second one is answered with 429, also if the app has given up waiting for the first.

## Receipts

See "Receipts" in `docs/design.md`. The routes are in `openapi.json`; the iPhone app has the types in `Receipts/ReceiptsAPI.swift` and, in debug builds, answers them with example data. An older server answers `GET /api/v1/receipts` with 404, and the apps then hide receipts. Amounts are whole cents, weights whole grams, levels `sure`, `likely`, `guess` or `unknown`.

`POST /api/v1/receipts`, what the phone read:

```json
{
  "id": "…", "chain": "REWE", "date": "2026-12-21", "time": "09:15", "number": "4321",
  "currency": "EUR", "total": 1903,
  "lines": [
    {"id": "…", "kind": "item", "text": "GOESS.RADL.0,00", "amount": 639, "count": 6,
     "count_from_deposit": true, "unit_price": null, "grams": null, "deposit": 48, "discount": 0},
    {"id": "…", "kind": "bag", "text": "TRAGETASCHE", "amount": 25, "count": 1, "count_from_deposit": false,
     "unit_price": null, "grams": null, "deposit": 0, "discount": 0}
  ]
}
```

The answer, also of `GET /api/v1/receipts/{id}` and of the changes below, is the receipt with each line as sent, plus:

```json
{
  "already_read": false, "adds_up": true,
  "lines": [{
    "id": "…", "state": null, "level": "guess", "product_id": null, "event_id": null,
    "candidates": [
      {"product": null, "found": {"code": "9000000000001",
        "info": {"…": "a ProductInfo, as for a scan, with shape and size"},
        "suggested_parent": {"id": "…", "name": "Beer"}, "without_barcode": false}},
      {"product": {"…": "a Product, as GET /products has it"}, "found": null}
    ]
  }]
}
```

`state` is `null` while a line is open, `put_in` or `not_food`. Only open item lines have a level and candidates; a line that was put in has its product as the only candidate, while it is not deleted. `GET /api/v1/receipts` returns the open ones without their lines.

`POST /api/v1/receipts/{id}/put-in`:

```json
{"lines": [{"line_id": "…", "event_id": "…", "product_id": "…", "code": null, "parent_id": null,
            "location_id": "…", "count": 6, "weight": null, "expires_on": null}]}
```

Each line becomes an `add` with that event id, and the price per item is the line's amount divided by `count`, not rounded (6,39 / 6). Sending it again has no further effect, as with events. `code` and `parent_id` come together, for a product the household does not have yet: it is created with `product_id`, that barcode and what the copy of Open Food Facts knows. If the candidate says `without_barcode`, the barcode is shop-internal: it is sent all the same, but the product is created without it, with name, brand, shape and size as local edits (no size for a line with `grams`). A line that is done already is refused with `line_done`.

An `add` event can also mark a line, as adding without a barcode does:

```json
{"type": "add", "…": "…", "receipt_line_id": "…", "price": {"value": 1.065, "currency": "EUR"}}
```

Undoing it opens the line again. `POST` and `DELETE /api/v1/receipts/{id}/lines/{line_id}/not-food` mark a line and take it back.

## Signing in

1. The app opens `/login?client=app&state=<random>&code_challenge=<S256>` on the server in a system browser sheet.
2. The server signs the user in (with a passkey, or another way that the page offers) and redirects to `tinkeeper://login?code=<one-time code>&state=<same>`.
3. The app checks `state` and sends `POST /api/v1/session` with the code and its `code_verifier`.

`tinkeeper://connect?server=<address>` is a link for new members. The app fills the address into its sign-in page and does nothing else. If the iPhone app is used without a server, that is the page for connecting its household. The app ignores the link while signed in, and refuses addresses that could not be typed either.

A code works once and for 60 seconds. The challenge is `BASE64URL(SHA256(code_verifier))` without padding. The web interface uses `/login` without parameters and gets a cookie, which the API does not accept.
