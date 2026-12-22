# Tinkeeper design

Status: draft. The first version is being built. "Decided" was chosen by the owner. "Proposed" is a suggestion until confirmed.

## Goal

Know what food is at home. Track individual items, and total them by what they are ("Canned tomatoes") regardless of brand or barcode. Adding and removing items must be fast enough to do every time.

## Decided

- Monorepo, with the iOS and Android apps each in their own subtree.
- Own data model, API and look. No Grocy compatibility.
- The iPhone and Android apps are the main interface, with the same features. Neither is a companion to the other.
- The iPhone app requires iOS 27 and a recent iPhone.
- The Android app is native, written in Kotlin. The apps share data, not code.
- Package drawings have one source for the iPhone app, the Android app and the web, see "Package drawings".
- The web interface starts out very simple.
- One shared household per server, with several people. No multi-tenancy.
- Visual direction: Shelf (direction A in `mockups/core-screens.html`).
- Food only.
- Items are taken out by scanning or by tapping.
- Expiry dates are optional. The app asks for one only where that is switched on.
- After a barcode, the scanner also looks for a printed expiry date and sets it on the item just scanned. The next barcode starts the next item. Dates can also be typed.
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
- Until Pocket ID login is built, a development login is allowed. It is off by default.
- Pocket ID sends groups, and an OIDC group can be mapped to administrators. This matters for the web interface. Everyone is a regular user in the iOS app for now.
- The web interface shows stock read-only. Only administrators can change anything there.
- The server is written in Python.
- Where this document leaves an iOS question open, follow the owner's other apps, Parton and Obelisk.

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
| The same parent exists twice under different names | Parents can be merged, see below. Parent names are unique, ignoring case, so an exact repeat leads to the existing one |
| Unknown products are scanned but not sorted out yet | They wait in an inbox on the server, with count, location and date, and are not part of the stock. Home shows how many are waiting |
| Food without a barcode or brand (homemade jam, bread) | A product may have no brand and no barcode. It is shown with its parent's name |
| A multipack has its own barcode (6 x 1 l milk) | Each barcode stores how many items one scan stands for, normally 1 |
| Different sizes under one parent (400 g and 800 g tins) | The total counts items. Where all sizes are known, the parent also shows the total amount ("7, 3.6 kg"). The minimum can be set either way, see below |
| One-off parents pile up after the item is used | Parents with no stock and no minimum are hidden on Home but still found by search |
| A question wider than one parent ("how much pasta?") | Not supported. There are only two levels. Tags could be added later |

### Minimum stock (proposed)

Each parent product has at most one minimum, either as a number of items ("4 items", the default) or as an amount ("2 kg", "3 l"). It is stored as a number and a unit.

With an amount, only products with a known size of the same kind (weight or volume) can be counted. When one is added without a size, the app asks for it. Items that cannot be counted are left out of the comparison, and the parent's page says so.

Missing items are drawn as outlines. For an amount, that is as many of the last product as it takes to reach the minimum.

### Merging parent products (proposed)

"Merge into another…" on a parent's page moves all its products, with their stock and history, to another parent, and removes the first one. The other parent keeps its name, default location and expiry setting. It takes over the minimum only if it has none.

A product without a name of its own is shown with its parent's name. Such a product gets the old parent's name as a local edit, so that it is still recognisable. Merging is not an event and cannot be undone, so the app asks first.

## Layout (proposed)

    server/   Python server, SQLite, Dockerfile, simple web pages
    ios/      SwiftUI app, generated with XcodeGen
    android/  Kotlin app with Jetpack Compose
    api/      API description generated from the server, and example responses
    brand/    icon, web icons and package drawings
    docs/     design notes and mockups

FastAPI with Pydantic, and SQLite through SQLAlchemy Core, without its ORM. Alembic handles changes to the database layout: they are applied when the server starts, after a backup, and a server refuses a database made by a newer version. PostgreSQL is not supported, but may be later, so nothing should depend on SQLite where it can be avoided. Web pages are Jinja templates. The server runs as a single process to keep memory low; the Open Food Facts import runs as a separate process that ends when it is done.

A minimal test server used about 80 MB of memory in Python (FastAPI) and about 5 MB in Rust, measured on a Mac after 300 requests. Python was chosen because it fits the 256 MB target, is quicker to change, and generates the API description from the code. Memory has to be measured again with the real server and an import running together.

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

Measured on 22 December 2026 on a Mac: 1.7 GB for 4.8 million products, without pictures. The first import took 12 minutes and the import process needed up to 155 MB of memory, besides the server itself. Reading one product takes about 1 ms.

- **Records in use** are also kept in the household database, so that the stock keeps its names and sizes while the copy is missing or being rebuilt. They are refreshed from the copy after each update. The copy has fewer fields than the API, so what only the API said is kept. Local edits still take priority.
- **First import**: starts by itself when the server first runs, in the background. It reads the daily CSV export (1.6 GB compressed) as a stream so that memory use stays low. Until it finishes, lookups go to the API. If the connection breaks, the download goes on where it stopped. If the server stops, the import starts from the beginning. A repeated full import updates the existing file in batches, so it does not need space for a second copy.
- **Names**: the export gives the English name where there is one, not the one in the package's own language. The API and the change files have both. The original is preferred as soon as it is known, so a product from the export can have an English name until it is changed upstream.
- **Updates**: the daily change files (20 to 50 MB each, kept for about two weeks). If the server was off for longer than that, it imports the full export again.
- **Running it**: the server starts an update every day, as a separate process. Only one runs at a time. After a failure it tries again after 10 minutes, then with growing delays up to a day. `TINKEEPER_OPENFOODFACTS_COPY=false` switches the copy off; `just serve` does that.
- **Barcodes not in the copy**: asked for from the API and stored with the records in use. The copy gets them with the next changes. "Not found" is remembered and tried again after 7 days. Errors and rate limiting are not remembered as "not found" and are retried with increasing delays.
- **Control**: the web interface shows administrators the state of the copy and has a button to import or update it now. Nothing has to be done there for normal use.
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
- Items are moved to another location from the menu next to them on the parent product's page.
- Items can also be taken out without scanning, from the parent product's page. It asks which one in the same way, across all its products.
- On the home screen, swiping a row to the left takes one item out, and asks which one if there is a choice. Swiping to the right opens the form for putting one in.
- Scanning out something that is not in stock changes nothing and says so.
- Every change can be undone. Undo adds a reversing event and keeps the history.

Rules for lots and events:

- A lot is unique by product, location and expiry date. Adding more of the same increases its count. An empty lot is kept, so that history and undo can refer to it, but it is not shown.
- An event that would take more than the lot holds is rejected as a whole.
- Sending an event again returns the event first stored, with the current counts. The same id with different content is an error.
- An event can be undone once. An undo cannot itself be undone. Undoing the "add" of an item sorted out from the inbox puts it back there. Undoing an "add" is refused if some of those items are already gone.
- A move is one event that takes items from one lot and puts them into the lot of the same product and date at the other location. It can be some or all of them, and does not change any total. Undoing it is refused if some of the moved items are already gone.
- Changing the location or date of an item just scanned is an undo followed by a new "add".

### Expiry dates while scanning

Decided: the order is barcode, date, next barcode, with no tap in between. The details are proposed:

- The date goes to the last scan, whether the product is known or not, and whether or not its parent product asks for dates. If that line counts several items, all of them get it. The same product with another date becomes a line of its own.
- It is set without asking, shown over the camera for a moment, and can be undone. Only the first date after a barcode counts, so that nothing else on the package can replace it.
- Because a wrong date is worse than none, it is only used if two readings in a row agree and it is at most ten years ahead. Dates that have passed are ignored, as they are usually production dates; those have to be typed. If several dates are visible, one has to be marked, for example with "MHD" or "best before".
- "03/2027" means the last day of March. A date without a year, such as "05.01.", is used if it is at most 180 days ahead.
- In Ask mode the date can be read before choosing Put in. Taking out does not use dates.
- **Typing**: tapping the date of an item opens a number field, where `120327`, `12032027`, `0327` and `032027` all work, above a calendar.
- Unknown products keep the date in the inbox. Items of one product with different dates keep their own when they are sorted out together, unless a date is chosen there for all.
- The text is recognized on the phone. No picture is stored or sent.

### Connection

The app needs the server for every change. If sending fails, the item stays in the scan list and can be sent again.

Two things are included from the start, because they are cheap now and are what offline use would build on:

- Each event has an id created on the phone, so sending it twice does not count it twice.
- Events say "add 2" rather than "set to 5", so changes made by two people at once both count.

Adding offline use later would mean keeping the stock and unsent events on the phone. The server and the API would not change.

## Login (proposed)

The server, not the app, is the OIDC client. The app opens the server's login page in the system browser sheet, and receives a one-time code that it exchanges for a Tinkeeper session. The exchange is bound to the app instance that started it (PKCE).

Users and login methods are separate tables: a user has one or more identities, each identified by issuer and subject. The app only ever sees Tinkeeper sessions, so password login would be a second identity type and a form on the login page. The app would not change.

On the web the login page has a button, so that signing out does not sign in again at once. From the app it goes straight to Pocket ID.

An account is created at first login. Who may log in is controlled in Pocket ID by limiting the client to a user group.

### Administrators

- The server asks for the `groups` scope and reads the `groups` claim. The names of the administrator groups are a server setting. If none is set, nobody is an administrator.
- The mapping is applied again at every login, so removing someone from the group takes effect at their next login. Web sessions therefore last 12 hours. App sessions last longer.
- Administrator actions need a web session of an administrator. An app session never has these rights, even if its user is an administrator. The API does tell the app whether the user is one, so this can change later.

### Development login

A page on the server that asks for a name and whether to be an administrator, instead of going to Pocket ID. Everything after it (one-time code, exchange, sessions) is the real flow, so the app does not change when Pocket ID is added. It must be switched on by a setting, and the server refuses to start if both it and OIDC are configured.

## Web interface (proposed)

Login, a read-only list of stock with search, and a page for each parent product. Administrators also get a settings page: state of the Open Food Facts copy, "Import now", locations and users. It uses the same Pocket ID login as the app. Plain HTML from the server, no JavaScript build.

## Package drawings (proposed)

The Shelf look needs a shape for each product. About forty shapes cover most food, from tins, jars, bottles and boxes to fresh produce, fridge packs and drinks; `PackageShape` in `server/src/tinkeeper/models.py` lists them, plus a plain fallback. The shape is guessed from Open Food Facts packaging and category data and can be changed.

The colour comes from the product picture. Until then it is picked from a fixed palette by the product's id.

### One source (decided)

The web and the iPhone app draw from it. Details are in `brand/README.md`.

- **Source**: the SVGs in `brand/packages/`, one for each shape and one for its outline when it is missing. They are the only reference for how a package looks. Colours stand for roles, such as body, label or detail.
- **Script**: turns them into one `packages.json` with sizes, paths, roles and palettes. It only writes a few basic path commands, so that a short parser is enough.
- **Apps**: each has one small function that draws the paths in the colours of the product. Any colour works, also in dark mode, and a new shape needs no code. Missing items are drawn as dashed outlines from the same file.
- **Web**: draws the same paths as SVG.

No SVG library, and no code shared between the apps. Picking the shape and colour for a product is written on each platform.

Still proposed: rules that have to give the same result everywhere (picking a drawing, expiry dates, barcodes, server addresses, sizes, wording of changes) get shared test cases as JSON in `api/`, which the tests of each platform run.

## Next steps

### In progress

- **Scanning in the Android app**, with sorting out unknown products and reading expiry dates.

### Requested

On hold until there is a proof of concept of the Android app:

- **Adding a new product from its parent's page.** The + there only offers known products. Proposed: a "New product…" row that either opens the scanner or the form without a barcode, with the parent already chosen. The form is also missing for food without any barcode; it only opens after a shop's own barcode was scanned.
- **Counting what is in a package, such as eggs.** Wanted: "always 12 eggs", whether that is one box of 12 or two of 6. Today a box counts as one item, so a minimum can only be a number of boxes. Proposed: pieces as a third kind of size, next to weight and volume. A product then holds "6 pieces", the parent shows "2 at home, 18 pieces", and a minimum can be "12 pieces". It follows the rules for amounts: products without a known number are left out, and the page says so. Decided: boxes are put in and taken out whole, as partly used items are not tracked. A box with one egg left still counts as 6. Open: whether the unit can have a name ("eggs").

### Put off

By the owner on 22 December 2026, in no particular order:

- **Docker image** for x86, and a check that the server stays within its memory limit in it.
- **Deployment** to the home server. Until then the server runs on a Mac, reachable over Tailscale.
- **Photo recognition** for products that the lookup does not find.
- **Package colours from the product picture.** The drawings use fixed colours.

### Other ideas

Described above or worth doing, but not built:

- Offering to rename a parent when a second product joins it.
- Offline use.
- Trying the app with VoiceOver and with Reduce Motion.
