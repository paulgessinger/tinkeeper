# Exported households

"Export everything" in the settings of the web interface or the iPhone app saves a household as one JSON file. An administrator can import it into an empty household on the same or another server, and on an iPhone without a server anyone can import it into an empty household there. Other programs can read such a file, and also write one. `rules/src/transfer.rs` has the types, `server/src/tinkeeper/transfer.py` the server side, and `ios/Tinkeeper/Sources/Local/LocalTransfer.swift` the iPhone side.

It is not a backup of the server: nothing about signing in is in it. For that, see "Backups" in `server/README.md`.

## The file

```json
{
  "format": "tinkeeper-household",
  "version": 2,
  "household": "Home",
  "exported_at": "2026-12-25T17:03:28Z",
  "locations": [{"name": "Pantry"}],
  "parent_products": [
    {
      "id": "46b87209-062d-51c8-9ff1-25b31270aa0b",
      "name": "Canned tomatoes",
      "default_location": "Pantry",
      "asks_for_expiry": true,
      "asks_for_weight": false,
      "asks_for_amount": false,
      "minimum": {"value": 4, "unit": "items"},
      "products": [
        {
          "id": "81bcdfaa-3cf8-58b6-8f03-9b3b1095fb52",
          "name": "Chopped tomatoes",
          "brand": "Cirio",
          "size": {"value": 400, "unit": "g"},
          "shape": "tin",
          "barcodes": [{"code": "4000000000013", "items_per_scan": 1}],
          "stock": [{"count": 2, "location": "Pantry", "expires_on": "2027-05-01"}],
          "edits": {"name": "Chopped tomatoes"},
          "created_at": "2026-12-01T10:00:00Z"
        }
      ]
    }
  ],
  "inbox": [],
  "people": [{"id": "0c4e…", "name": "Ada"}],
  "receipts": [],
  "receipt_links": [],
  "history": [
    {
      "id": "5f3a…",
      "type": "add",
      "made_at": "2026-12-01T10:00:00Z",
      "arrived_at": "2026-12-01T10:00:02Z",
      "person_id": "0c4e…",
      "product_id": "81bcdfaa-3cf8-58b6-8f03-9b3b1095fb52",
      "changes": [{"delta": 2, "location": "Pantry", "expires_on": "2027-05-01"}],
      "price": {"value": 1.29, "currency": "EUR"}
    }
  ]
}
```

What is empty is mostly left out. Times are in UTC. Locations go by their names, which are unique in a household. Everything else that is referred to has an id.

- **`parent_products`** have their products in them, and those their `stock`. With `grams`, one item weighs that much, and with `left`, only that much is still in it: `{"value": 4, "unit": "pieces"}`. Units are `g`, `ml` and `pieces`, for a minimum also `items`.
- **`name`, `brand`, `size`, `shape` and `categories`** of a product are what the app shows. A product without a `name` goes by that of its parent product. `edits` has what somebody has entered in the household, and `cleared` what they made empty on purpose. The rest is from Open Food Facts, under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/).
- **`deleted_at`**: these are only here because the history is about them.
- **`history`** is in the order in which it happened, with one line in the file for each change. It comes last, as it is the longest part. The types are those of events: `add`, `use`, `discard`, `move`, `set_expiry`, `set_weight`, `set_left`, `correct` and `undo`, with the id of the other change in `undoes`. The stock is the sum of all `changes`. `short` says how many of the items were gone already. `amount` is what was taken out of one item, whose `changes` then lead from the full one to the one with what is `left`.
- **`inbox`** has all scans of unknown products. One waits if it has neither `event_id` nor `discarded_at`.
- **`receipts`** have amounts in cents. `event_id` of a line is the change that put it in. `receipt_links` say which product a line of a chain stands for.
- **Phone exports**: when exported from the iPhone app, `household` is empty (`""`) and `receipts` and `receipt_links` are empty (`[]`), because phones do not keep receipts. Export from the web interface to include receipts and receipt links. Without a server, the local user has no name, so `people` is empty and `person_id` is omitted on events and inbox items.

Not in it: pictures, roles, passkeys, sessions, invites, which phone made a change, and what merged parent products were called.

## Importing

- **Only into a household without products and scans that wait.** What was deleted there before stays in its history. Everything is imported, or nothing if something in the file is wrong.
- **Everything gets a new id**, so that a file can also go back to where it came from. The same form sent twice counts once.
- **Locations** with the same name are used, others are added. None are removed.
- **People** who are in the household, or were, are recognised by their id or else by their name, if only one person has it. All others only become a name in the history, like members who were removed. Nobody gets access through a file.
- **Open Food Facts**: the server uses its own records. What it does not know about a barcode becomes a local edit, as a file must not change what other households see.
- **Phones** get it with the next sync, like any other change.
- **Importing on an iPhone without a server**: `receipts` and `receipt_links` are ignored (not stored on the phone), and the app tells the user if any were in the file. If the household is later connected to a server, only the current products, stock and locations go along — the history on the phone (both imported and later changes) stays behind and is deleted at the end. To keep it, export from the phone and import that file on the web instead.
- A file may have 20 MB, which is about 60,000 changes.

**A file from another program** only needs `format`, `version`, `locations`, and `parent_products` with a `default_location`. Without `edits`, all that is said about a product counts as entered. For stock that `history` does not explain, there will be one change by whoever imports it. Ids have to be UUIDs, and only have to be unique in the file.

## Changing the format

`version` goes up when a file can have something in it that older servers would lose or get wrong. They refuse files with a higher version. Newer servers have to read all older ones.

| Version | New |
|---|---|
| 2 | `left`, `amount`, `set_left` and `asks_for_amount`, for items that something was taken out of |
