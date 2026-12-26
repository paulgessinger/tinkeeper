# AGENTS.md

This file provides guidance to coding agents when working with code in this repository.

## Status

Tinkeeper is a self-hosted household food inventory: an iPhone app backed by a small server. **The first playable version works**: scanning, sorting out unknown products, stock, moving items, merging parent products, minimums by number or amount, history with undo, several households, and the web interface. People sign in with passkeys and join through invites. Reading expiry dates, the labels of weighed food, and photos of unknown products with the camera is new and has not been tried on real packages. The Android app does all of this except scanning and sorting out unknown products. The iPhone app also does everything except receipts and new barcodes without a connection (without a server, also those of the countries it keeps), and can be used without a server, with everything on the phone. Such a household can be connected to a server later, also if the household there has something in it already. `docs/design.md`, "Next steps", lists what is planned and what was put off.

The server can be put on the public internet, but has not been yet. `docs/plans/households.md` has the steps and says which are done.

## Commands

    just serve          # server with the development login, http://localhost:8377; needs Rust, like all of the server
    just serve-env      # server with the settings in server/.env
    just up             # the same in Docker, stays up, in the tailnet; server/README.md has the setup
    just demo           # fill an empty database with the stock from the mockups
    just check-server   # format, lint, type-check, test, also the rules, the importer and the date reader
    just check-rules    # only the rules, in Rust
    just importer       # build the program that fills the copy of Open Food Facts
    just reader         # make what the browser needs to read expiry dates; needs Rust from rustup
    just test-ios       # check the texts, generate the project, build, test; needs Rust from rustup, and says how to get it
    just test-sync      # only the tests of the iPhone app against a real server, which it starts
    just check-texts    # only the texts of the iPhone app
    just test-android   # unit tests and lint; android/README.md has the setup
    just migration "…"  # draft a migration after changing schema.py
    just openapi        # after changing the API models or routes
    docker build -t tinkeeper -f server/Dockerfile .   # the image; server/README.md explains how to run it
    just drawings       # after changing the SVGs in brand/packages

`TINKEEPER_SIMULATOR` picks the simulator (default iPhone 18 Pro). Several agents can work on this Mac at once and would replace each other's app there, so make one of your own (`xcrun simctl create`), name it there, and delete it when you are done. For one server test: `cd server && uv run pytest tests/test_barcodes.py -k normalise`.

Debug builds skip signing in with launch arguments: `-examples YES` shows examples that never change, `-local YES` is the same as "Start on this iPhone", `-server <url> -token <token>` uses a token from `just dev-token` (needs `just demo` first). In the simulator, `-photo <file>` stands in for the camera when a new product is scanned.

## Design document

`docs/design.md` is the source of truth; read it before implementing anything. It separates two kinds of statement:

- **Decided**: chosen by the owner. Do not deviate without asking.
- **Proposed**: a suggestion until the owner confirms it. This covers most of the technical design, including the repository layout, the server stack and the login flow.

## Architecture

Monorepo:

- `server/`: Python (FastAPI) with SQLite, in Docker on x86, reachable over Tailscale. One process, apart from the daily import of Open Food Facts, a small Rust program in `server/importer/`. The same folder has the program that makes the product files for it, which GitHub runs every night. What a change does is decided in `rules/`. Memory target 256 MB, hard limit 512 MB. Also serves the web interface as plain HTML with no JavaScript build; only the pages for scanning and for passkeys need a script. On phones it is laid out like the iPhone app and can be installed. Everyone in the household can change stock, products and locations there. The rest of the settings page is only for its administrators, and others do not see it.
- `rules/`: the rules for stock and products, as a Rust library without a database, network or clock. The server uses it through `rules/python/`, which uv builds, the iPhone app through `rules/apps/`, which `just generate` builds. Read `rules/README.md` before changing a rule.
- `ios/`: SwiftUI app generated with XcodeGen, iOS 27 or later.
- `android/`: native Kotlin app with Jetpack Compose, Android 12 or later. The scanner is still missing. Both apps are the main interface and have the same features.
- `api/`: the contract between the server and the apps. **Read `api/README.md` before touching any side of it.**

Ideas that shape the code in several places:

- **Households are isolated from each other.** `household_id` is part of every key of a household table, also of those that refer to it. Functions take it right after `db`, always from the session and never from the request (except in `routes/server.py`, for administrators of the server). Something of another household is "not found", exactly like an id that does not exist. `tests/household_guard.py` fails every test in which the server runs a statement that is not limited to one household; the few that are not, on purpose, say so with `ALL_HOUSEHOLDS`. `tests/test_households.py` has a list of all routes: a new one has to be added there.
- **Deleted products stay in the database**, because lots and events refer to them, but only the history shows them. `in_household` leaves them out, once for each table in a join. A statement that finds them on purpose uses `ever_in_household` and says so with `WITH_DELETED`; the same guard fails the tests for all others. `rules.change` holds the household, so nothing is deleted while something else changes.
- **Two product levels, in separate tables.** A parent product ("Canned tomatoes") holds the minimum, default location and expiry setting, but never a barcode or stock. A child product is a specific thing you can buy. Every child has exactly one parent, and a parent's total is the sum of its children.
- **An item can be opened.** The `left` of a lot is what is still in one of its items, and empty if it is full. Items are counted whole, also those that are opened; amounts only have what is left. Taking a part says how much was taken, never what is left then. See "Taking out a part" in the design document.
- **Package drawings have one source**, the SVGs in `brand/packages/`. Never draw a package in code: change the SVG and run `just drawings`. See "Package drawings" in `brand/README.md`.
- **What changes a household is a command**, in the format of `api/commands.md`, which may only be extended. `rules.change` on the server runs them on the household, which stays in memory (`kept.py`) as long as `households.change` is the same. **So every write to a row of a household has to raise that number**, with `rules.change` or, for what is not a command, `rules.touch`, and store it in the `changed` of the row. This is also how phones find out what is new: `POST /sync` (`sync.py`) sends the rows of all `TABLES` in `rules.py` that changed since, and runs the commands of the phone with `rules.answer`. The iPhone app uses it, see `docs/plans/local-mode.md`. The household guard fails the tests otherwise.
- **Stock changes are events.** Events are relative ("add 2", not "set to 5") and carry an id created on the phone, so resending is harmless and simultaneous changes both count. Undo adds a reversing event and never deletes history. The iPhone app makes all changes on the phone first; see "Connection" in the design document.
- **Product data is merged when read.** Each source is converted to `ProductInfo`, where every field is optional, and the first source with a field wins: local edits, then Open Food Facts. `rules/src/openfoodfacts.rs` converts its records, for the server and the iPhone app. Upstream records belong to a barcode and are never edited; local edits belong to a product and are never sent upstream.
- **The Open Food Facts copy is disposable.** It lives in its own SQLite file (all countries), separate from household data, and can be rebuilt at any time. The server reads it through `offcopy.py`. The Rust program `tinkeeper-offimport` in `server/importer/` fills it, and the server starts it every day. The two share nothing but the file: `copy.rs` has the tables, and its `VERSION` goes up when they change, together with the one in `offcopy.py`, which makes every server import everything again. For development, `TINKEEPER_OPENFOODFACTS_DOWNLOADS` names a folder where the product files are kept, so that this does not download them again. Imports must stream to stay within the memory limit. The API is only asked for what the copy lacks, and is rate limited.
- **Product files come from our own workflow.** `tinkeeper-offpublish`, also in `server/importer/`, makes them from Open Food Facts, and `.github/workflows/products.yml` publishes them on ghcr.io every night. Servers and the iPhone app without a server load them. `api/products.md` is the format, `docs/plans/product-data.md` the reasons. After changing what `convert.rs` makes of a record, raise `CONTENTS` in the publisher and `VERSION` in `copy.rs` and `offcopy.py`.
- **People sign in on the server's pages, not in the apps.** The apps only ever see Tinkeeper sessions, so they do not depend on how somebody signs in. Everyone has passkeys (`passkeys.py`) and joins through a link that works once (`invites.py`).
- **An exported household is a file format of its own** (`api/export.md`, `rules/src/transfer.rs`). When something is added to a household, add it there too, and to `tests/test_transfer.py`. Files that were exported before have to stay readable.
- **Two kinds of administrators.** Both are stored with the user: `is_admin` is about the household, `is_server_admin` about the server. The second only comes from `tinkeeper setup` or `tinkeeper server-admin`, works on the web only, and needs a passkey used in the last 10 minutes (`ServerAdmin` in `auth.py`). No request may let someone else take over such a user, for example with a recovery link.

## Conventions

Server:

- SQLAlchemy Core, no ORM. The only exception is the copy of Open Food Facts, which `offcopy.py` reads with plain `sqlite3`, because its tables belong to the importer. Tables are in `schema.py`. Only SQLite is used and tested, but PostgreSQL may come later: avoid SQLite-only SQL.
- A route that works without a session needs `LIMITED` from `public.py`, and every web form `FROM_THIS_SITE` from `routes/pages.py`. Tests check the first.
- A web form is read into a draft of plain text (`routes/forms.py`), so that it can be shown again with what was typed; `routes/changes.py` is the pattern. Its fields are macros in `templates/fields.html`. FastAPI reads an empty field as missing. What does not exist is always a 404, never a message in the form.
- Templates link style sheets and scripts with `static_file(name)`, so that browsers load them again after a change.
- A page of the web interface says at its top either `tab`, if it is in the tab bar of phones, or `back`, the page above it. `static/phone.css` has the layout for phones, `static/app.js` what only makes it nicer: everything has to work without it. The service worker (`templates/service-worker.js`) must never keep anything of a household or handle a form. Look at changes in both widths, below and above 36rem.
- The rules for scanning on the web are in `routes/scan.py`, not in `static/scan.js`, which only has the camera and sends forms. `static/zxing` is not our code: its README says how to update it.
- Expiry dates are read in the browser, never on the server: `static/dates.js`, and `server/reader/`, a Rust program that becomes WebAssembly. `static/dates` is made by `just reader` and by the Dockerfile, and not committed. Without it, the page for scanning has no button for it. Safari's workers have a small stack, so try changes in WebKit, too.
- Which printed date counts is decided in `rules/src/dates.rs`, for the browser and the iPhone app. Its patterns must do without the tables of Unicode, which would make both larger.
- Every write goes in `with transaction(db):`, and what it depends on is read inside it. Never wait for the network inside one. Several functions that each have one are joined by `with all_or_nothing(db):`.
- Do not rely on SQLite's single writer. `rules.change` first locks the row of the household. Elsewhere, put the condition in the statement (`UPDATE … WHERE …`, then check the row count), and let unique constraints detect repeated ids.
- Route functions stay thin; `stock.py` and `products.py` turn them into commands for the rules, and read the history. Other logic is in `auth.py`, `passkeys.py`, `invites.py` and `admin.py`. Expected failures raise `TinkeeperError`.
- Times come from `clock.now()`. Names are compared by their casefolded `*_key` column, so that it works the same way in every database.
- After changing `schema.py`, run `just migration "<what changed>"` and check the Alembic file it drafts. Migrations run when the server starts, after a backup. Until the first real installation `0001_initial.py` may be replaced instead; keep its revision id.
- `pyright` runs in strict mode. Typer arguments use `Annotated`.
- Something new that writes to a household belongs into `WRITES` in `tests/test_sync.py`, which checks that it reaches the phones. After changing how syncing works, run its random phones for longer: `ROUNDS=100 uv run pytest tests/test_sync.py`.
- Tests that write to the database themselves have to raise the number too, or call `kept.clear()`. `lot_of` in `conftest.py` finds the lots of the demo.
- The tests in `test_offcopy.py` and `test_product_files.py` run the real importer and publisher against a local web server (`upstream.py`). `just check-server` builds it first; before running them alone, run `just importer`.

iOS:

- `ios/Tinkeeper.xcodeproj` and `Info.plist` are generated and not committed. Change `project.yml`.
- The rules are the module `TinkeeperRules`, a target of its own with generated Swift. After changing `rules/`, run `just generate`.
- Strict concurrency with `MainActor` as the default. Models and services are marked `nonisolated`.
- Views get the `TinkeeperAPI` protocol, never a concrete client. Tests use Swift Testing.
- `LocalAPI` is what all pages use, with and without a server. It answers from a database on the phone (`HouseholdFile.swift`, with GRDB), using the rules. Each change is stored as a command as well, in the format of `api/commands.md`.
- **With a server**, `LocalSync.swift` sends the commands and takes over the rows, in one transaction. `Syncing` decides when, and tells the pages. The database keeps the rows of the server apart from those that came out of commands it has not answered; only `takeOver` writes the first kind. `ServerAPI` is only for syncing, new barcodes, receipts and the account. `SyncServer` in the tests is a small server with the real rules; `just test-sync` uses the real one.
- **Without a server** the database is the only copy, see `docs/plans/local-mode.md`. `Connecting` takes such a household to a server: `Connection.swift` has what it keeps in the two databases, and `rules/src/connect.rs` makes the commands. Locations that are missing there are added first (`LocalAPI.add`). If the household there has something in it already, `Merging.swift` and `rules/src/merge.rs` do instead: they compare what is there and send what is missing. The old database stays in use until `finishConnection`, and nothing may delete it before. The app then looks in the product files of the countries that it keeps (`ProductFiles.swift`), and asks Open Food Facts itself for the rest (`OpenFoodFacts.swift`). Tests must give both a transport that never reaches the network.
- The licences of code by others are in `ios/licences.json`, those of the Rust crates are collected by `rules/apps/licences.py`. A new Swift package has to be added by hand.
- What else is kept on the phone is in `Sources/Local`: `PackagePhotos` has pictures of products that are not sorted out, which never leave the phone, and `ReceiptBarcodes` the barcodes scanned for lines of a receipt. A page loads with `PageLoader`.
- Colours and the wide font come from `Design/Theme.swift`.
- **Texts are never written in the code.** Add an entry to `Sources/Texts/Localizable.xcstrings`, in English and German, with a key such as `stock_put_in`, and use the symbol Xcode generates for it: `Text(.stockPutIn)`, or `String(localized: .eventAdded(count: 2, product: name))`. Placeholders are numbered and named, `%1$(count)lld` or `%2$(product)@`. Set `extractionState` to `manual`, or there is no symbol. Write whole sentences, use the German terms in `docs/design.md`, "Texts and languages", and run `just check-texts`.
- Reading labels (`Scanner/ShopLabel.swift`, `LabelName.swift`) and the fronts of packages (`PackageFront.swift`, `PackageText.swift`) was measured on real photos. After changing its rules, measure again: `tools/label-reading/README.md`.
- Receipts (`Receipts/ReceiptReader.swift`, `ReceiptParser.swift`) are measured with the same tool, on photos that a debug build keeps (`ReceiptCollection`). They are private: never commit them, or what was read from them.
- A page that loads shows grey shapes in the places of its content, not a spinner: `skeleton(isLoading:)` in `Design/Skeleton.swift`, on Android `design/Skeleton.kt`. Spinners are for something being sent.
- A new `ErrorCode` of the server needs a text in `APIError.text(for:message:)`.
- Where the design leaves something open, follow the owner's other apps: `~/dev/parton` (networking, keychain, project setup) and `~/dev/obelisk` (iOS 27 look, tabs, small helpers).

Android:

- There are no view models. `AppModel` lives in the application, and the page models are remembered in `MainView`, once per signed-in server.
- Views get the `TinkeeperApi` interface, never a concrete client. Tests are plain JUnit and run without a phone.
- Colours, type and the wide font come from `design/Theme.kt`, dates and numbers from `design/Formats.kt`.
- What the app does and says follows the iPhone app; how it looks and behaves as an Android app follows Material 3. When changing one app, change the other.

## Terminology

Use "parent product", "child product", "lot" and "event" as defined in the design document. Never call a parent product a "group".

## Mockups

`docs/mockups/core-screens.html` is a static page, opened directly in a browser; the PNGs are images of its screens. The chosen direction is A (Shelf). Direction B (Tiles, `b-1-home.png`) was not chosen.

Use the mockups for the look, not for behaviour. Where they differ, `design.md` wins:

- They say "group" instead of "parent product".
- The scanner shows two modes (Add, Use). The design has three: Ask (the default), Put in and Take out.
- "Use one" takes the item that expires first. The design asks which item to take.
