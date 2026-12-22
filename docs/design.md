# Tinkeeper design

Status: draft. Nothing is built yet. "Decided" was chosen by the owner. "Proposed" is a suggestion until confirmed.

## Goal

Know what food is at home. Track individual items, and total them by what they are ("Canned tomatoes") regardless of brand or barcode. Adding and removing items must be fast enough to do every time.

## Decided

- Monorepo, with the iOS app in its own subtree.
- Own data model, API and look. No Grocy compatibility.
- The iPhone app is the main interface. It requires iOS 27 and a recent iPhone.
- The web interface starts out very simple.
- One shared household per server, with several people. No multi-tenancy.
- Visual direction: Shelf (direction A in `mockups/core-screens.html`).
- Food only.
- Items are taken out by scanning or by tapping.
- Expiry dates are optional. The app asks for one only where that is switched on.
- Opened and partly used items are not tracked. An item counts until it is gone.
- Unknown products do not interrupt scanning. They are sorted out at the end of the session.
- When an item is taken out, the app asks which one.
- Every product has exactly one parent product.
- Expiring items are shown on the home screen only. No notifications.
- The first version needs a connection to the server. Offline changes may come later.
- Each parent product has a default location, which can be changed per item.
- No shopping list for now.
- Terms follow Grocy: parent products and child products, not groups.
- Product data comes from Open Food Facts, is cached thoroughly, and can be corrected or added to locally.
- The server runs in Docker on an x86 machine, reachable over Tailscale. Memory target 256 MB, never more than 512 MB.
- We shop in Switzerland, Germany and France.
- Login is OIDC only (Pocket ID). Adding password login later must not require a redesign.

## Terms

- **Parent product**: what something is, such as "Canned tomatoes". It holds the minimum count, the default location and whether to ask for an expiry date. It never has a barcode or stock of its own; its total is the sum of its child products.
- **Child product**: one specific thing you can buy, such as "Mutti Peeled tomatoes 400 g". It has a brand, name, size, photo and one or more barcodes. "Product" on its own means a child product.
- **Lot**: a number of identical items. Product, count, location, optional expiry date.
- **Event**: a change to stock (add, use, discard, move, correct), with who and when.

Parent and child products are separate tables, unlike in Grocy, where both are rows in one table and a parent can also hold stock itself.

### Parent products in practice (proposed)

**Rule for choosing a parent:** put two products under the same parent only if you would accept one in place of the other. Lactose-free milk is its own parent if ordinary milk is no substitute, because otherwise ordinary milk would hide that it has run out.

For a one-off product, the parent starts as a copy: the app creates one with the product's name. These cases need more than a copy:

| Case | Handling |
|---|---|
| The copied name is too specific once a second brand arrives ("Nutella") | When a second product joins, the app offers to rename the parent ("Hazelnut spread") |
| The same parent exists twice under different names | Parents can be merged. Parent names are unique, ignoring case, so an exact repeat leads to the existing one |
| Unknown products are scanned but not sorted out yet | They wait in an inbox on the server, with count, location and date, and are not part of the stock. Home shows how many are waiting |
| Food without a barcode or brand (homemade jam, bread) | A product may have no brand and no barcode. It is shown with its parent's name |
| A multipack has its own barcode (6 x 1 l milk) | Each barcode stores how many items one scan stands for, normally 1 |
| Different sizes under one parent (400 g and 800 g tins) | The total counts items. Where all sizes are known, the parent also shows the total amount ("7, 3.6 kg"). The minimum can be set either way, see below |
| One-off parents pile up after the item is used | Parents with no stock and no minimum are hidden on Home but still found by search |
| A question wider than one parent ("how much pasta?") | Not supported. There are only two levels. Tags could be added later |

### Minimum stock (proposed)

Each parent product has at most one minimum, either as a number of items ("4 items", the default) or as an amount ("2 kg", "3 l"). It is stored as a number and a unit.

With an amount, only products with a known size of the same kind (weight or volume) can be counted. When one is added without a size, the app asks for it. Items that cannot be counted are left out of the comparison, and the parent's page says so.

## Layout (proposed)

    server/   Rust server, SQLite, Dockerfile, simple web pages
    ios/      SwiftUI app, generated with XcodeGen
    docs/     design notes and mockups

Rust (axum) with SQLite, as one small binary. A minimal test server used about 5 MB of memory in Rust and about 80 MB in Python (FastAPI), measured on a Mac after 300 requests. The real server will use more in either language.

## Product data (proposed)

Every source delivers the same normalised record, `ProductInfo`, in which every field is optional:

    name, brand, size (number and unit), categories, package shape, picture

- **Sources** are ranked: local edits, then the Open Food Facts record. Another database would be one more source, with code to convert its data to `ProductInfo`.
- **Merging** happens per field when a product is read: the first source that has the field wins. A source can also state that a field is deliberately empty, so a wrong upstream value can be removed without replacing it.
- **Open Food Facts records** are stored with their original values and never edited, so they can be converted again if `ProductInfo` changes.
- **Local edits** therefore survive every refresh, and any field can be reset. A product missing upstream simply has a local record only. They are never sent to Open Food Facts.

`ProductInfo` is our own structure, not a copy of the Open Food Facts one, which has many overlapping, language-specific and free-text fields.

Source records belong to a barcode; local edits belong to a product, because one product can have several barcodes. A product uses the source records of its first barcode.

Parent product, minimum count, default location and stock are not product information and are not part of `ProductInfo`.

### Local copy of Open Food Facts

The server keeps its own copy of all products worldwide, in a separate SQLite file that can be rebuilt at any time and needs no backup. There is no country filter: it would save little, and would miss products bought elsewhere or not marked with a country.

Besides the fields for `ProductInfo`, it keeps ingredients, allergens, traces, additives, labels, serving size, Nutri-Score, NOVA group and the eight main nutrition values per 100 g. These are not used yet. The remaining columns of the export (mostly rare nutrients) are dropped; the complete file would be about 14 GB uncompressed.

Expected size: about 3 GB for 5.0 million products, without pictures. This is an estimate from the first 100 MB of the export, not a full measurement. Lookups by barcode took 0.1 ms in a test copy with 1.8 million products.

- **First import**: starts by itself when the server first runs, in the background. It reads the daily CSV export (1.6 GB compressed) as a stream so that memory use stays low. Until it finishes, lookups go to the API. In a test, the download ran at 1.9 MB/s, which makes about 14 minutes; processing adds little. A repeated full import updates the existing file in batches, so it does not need space for a second copy.
- **Updates**: the daily change files (about 50 MB each, kept for about two weeks). If the server was off for longer than that, it imports the full export again.
- **Barcodes not in the copy**: asked for from the API and added to the copy. "Not found" is remembered and tried again after 7 days. Errors and rate limiting are not remembered as "not found" and are retried with increasing delays.
- **Control**: the web interface shows the state of the copy and has an "Import now" button. Nothing has to be done there for normal use.
- **Not in the Docker image**: it would be out of date at once, make the image much larger, and publishing the image would mean publishing the Open Food Facts data under its licence.
- **Pictures**: fetched when a product is first used, in the small size, and stored on the server.

The API allows 15 product lookups per minute per IP address. That is enough for the few products missing from the copy. One search request can also ask for several barcodes at once (tried with three), but search is limited to 10 requests per minute and sometimes refused anonymous requests.

### When the lookup finds nothing

The user takes a photo. The phone suggests the brand, name and parent product. Size comes only from text recognition and stays blank if it is not found. The server does no image recognition.

### Special barcodes

Shop-internal barcodes (such as weighed produce) are not globally unique and can contain a price or weight. The app says so and offers to add the item by hand. They are never looked up or remembered.

## Stock (proposed)

- The scanner has three modes, always visible and switched with one tap:
  - **Ask** (the default): each known product shows two large choices, Put in and Take out.
  - **Put in**: for putting away shopping. Every scan is put in without asking.
  - **Take out**: for cooking. Every scan is taken out without asking for the direction.
- The mode stays until it is changed or the scanner is closed. It then goes back to Ask, so that a forgotten mode does not cause wrong entries later.
- Taking out asks which item it is, in every mode, with a list by expiry date and location and the earliest date at the top. If there is only one, or all are identical, there is nothing to choose.
- Items can also be taken out without scanning, from the parent product's page. It asks which one in the same way, across all its products.
- Scanning out something that is not in stock changes nothing and says so.
- Every change can be undone. Undo adds a reversing event and keeps the history.

### Connection

The app needs the server for every change. If sending fails, the item stays in the scan list and can be sent again.

Two things are included from the start, because they are cheap now and are what offline use would build on:

- Each event has an id created on the phone, so sending it twice does not count it twice.
- Events say "add 2" rather than "set to 5", so changes made by two people at once both count.

Adding offline use later would mean keeping the stock and unsent events on the phone. The server and the API would not change.

## Login (proposed)

The server, not the app, is the OIDC client. The app opens the server's login page in the system browser sheet, and receives a one-time code that it exchanges for a Tinkeeper session. The exchange is bound to the app instance that started it (PKCE).

Users and login methods are separate tables: a user has one or more identities, each identified by issuer and subject. The app only ever sees Tinkeeper sessions, so password login would be a second identity type and a form on the login page. The app would not change.

An account is created at first login. Who may log in is controlled in Pocket ID by limiting the client to a user group.

## Web interface (proposed)

Login, a read-only list of stock with search, and a settings page for the Open Food Facts copy. It uses the same Pocket ID login as the app. There is no separate admin login: everyone in the household can use the settings page. Plain HTML from the server, no JavaScript build.

## Package drawings (proposed)

The Shelf look needs a shape for each product. About ten shapes cover most food: tin, jar, bottle, carton, box, bag, tub, tube, tray, plus a plain fallback. The shape is guessed from Open Food Facts packaging and category data and can be changed. The colour comes from the product picture.
