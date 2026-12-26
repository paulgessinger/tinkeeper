# Tinkeeper design

Status: the first version works, and is not in daily use yet. "Decided" was chosen by the owner. "Proposed" is a suggestion until confirmed.

Several households, passkeys and invites are built. The server is not on the public internet yet; the steps are in `plans/households.md`.

## Goal

Know what food is at home. Track individual items, and total them by what they are ("Canned tomatoes") regardless of brand or barcode. Adding and removing items must be fast enough to do every time.

## Decided

- Monorepo, with the iOS and Android apps each in their own subtree.
- Own data model, API and look. No Grocy compatibility.
- The iPhone and Android apps are the main interface, with the same features. Neither is a companion to the other.
- The iPhone app requires iOS 27 and a recent iPhone.
- The Android app is native, written in Kotlin. The apps share data and later the rules for stock, a Rust library that the server and the iPhone app use, but no other code.
- Package drawings have one source for the iPhone app, the Android app and the web, see "Package drawings".
- The web interface is for editing at a desk, and a fallback for people without one of the apps. It is not a third main interface and does not have to do everything they do. On a phone it can be installed and is laid out like the iPhone app, with its tab bar (requested by the owner on 25 December 2026).
- The web interface may read expiry dates with the camera, but only in the browser. The server never does, because it has to stay light with several households (decided by the owner on 25 December 2026). See "Expiry dates" under "Web interface".
- A server holds several households of people we know, each with several people. Nobody sees anything of another household.
- A person belongs to one household, permanently. Accounts are not moved.
- All households share one database, with a `household_id` in every household table.
- Visual direction: Shelf (direction A in `mockups/core-screens.html`).
- Food only.
- Items are taken out by scanning or by tapping.
- Expiry dates are optional. The app asks for one only where that is switched on.
- After a barcode, the scanner also looks for a printed expiry date and sets it on the item just scanned. The next barcode starts the next item. Dates can also be typed.
- An item can remember how much is left in it, so eggs can be taken out one by one (decided on 26 December 2026; before, opened items were not tracked). It still counts as an item until it is gone. Saying how much was taken is always optional. See "Taking out a part".
- Unknown products do not interrupt scanning. They are sorted out at the end of the session.
- When an item is taken out, the app asks which one.
- Every product has exactly one parent product.
- Expiring items are shown on the home screen only. No notifications.
- Without a connection, the app shows the stock as last loaded, and all changes can be made and are kept on the phone until they can be sent. See "Connection".
- Each parent product has a default location, which can be changed per item.
- No shopping list for now.
- Terms follow Grocy: parent products and child products, not groups.
- Product data comes from Open Food Facts, is cached thoroughly, and can be corrected or added to locally.
- The server runs in Docker on an x86 machine and is reachable from the public internet. Memory target 256 MB, never more than 512 MB.
- We shop in Switzerland, Germany and France.
- People sign in with passkeys. Accounts are only created through invite links. There is no open registration.
- Only household administrators can invite people to their household.
- The owner is the server administrator, and signs in with a passkey like everyone else. A link made with a command on the server sets this up. There is no Pocket ID or other OIDC provider.
- A development login is allowed. It is off by default.
- Nobody has administrator rights in the phone apps for now.
- Everyone in the household can change stock and products in the web interface, as in the apps.
- Everyone in the household can add, rename and delete locations, in the app and on the web (decided by the owner on 25 December 2026; before, only household administrators could, on the web). A location that was never used can be deleted, a rename can be changed back, so locations need no more protection than products. The name of the household, invites, members, roles and sessions stay with its administrators, on the web only.
- Everyone in the household can export all of it as one file, on the web. Its administrators can import such a file, only into an empty household, where its history comes back as well (decided by the owner on 25 December 2026). See "Export and import".
- The server is written in Python.
- Where this document leaves an iOS question open, follow the owner's other apps, Parton and Obelisk.

## Terms

- **Household**: the people who share one stock, and everything that belongs to it.
- **Parent product**: what something is, such as "Canned tomatoes". It holds the minimum count, the default location and whether to ask for an expiry date, a weight or the amount that is taken out. It never has a barcode or stock of its own; its total is the sum of its child products.
- **Child product**: one specific thing you can buy, such as "Mutti Peeled tomatoes 400 g". It has a brand, name, size, photo and one or more barcodes. "Product" on its own means a child product.
- **Lot**: a number of identical items. Product, count, location, optional expiry date, optional weight of one item, and what is left in it if something was taken out.
- **Event**: a change to stock (add, use, discard, move, new expiry date, new weight, what is left, correct), with who and when.

Parent and child products are separate tables, unlike in Grocy, where both are rows in one table and a parent can also hold stock itself.

### Parent products in practice (proposed)

**Rule for choosing a parent:** put two products under the same parent only if you would accept one in place of the other. Lactose-free milk is its own parent if ordinary milk is no substitute, because otherwise ordinary milk would hide that it has run out.

**Shown as such:** nobody knows the term beforehand. Pages say whose parent product something is ("Parent product of 2 products", "Part of Olive oil"), and a button next to it explains the term with an example.

- "Part of Olive oil" leads to the parent's page, in the scan list and in the history. From the scanner it opens over the camera, and the list is up to date again when it closes.
- At the top of the home screen are the search and the ways to put something in without scanning: "Read a receipt" and the +. Sorting is in the row of the filters.
- Rows on the home screen stand for parent products. With more than one product they say so ("Pantry, 2 products"), also counting those that are not at home now.

A product can be moved to another parent product, or to a new one, in the form for editing it. Its stock and history move with it. A new one takes over the usual place and the expiry setting, but not the minimum.

For a one-off product, the parent starts as a copy: the app creates one with the product's name. These cases need more than a copy:

| Case | Handling |
|---|---|
| The copied name is too specific once a second brand arrives ("Nutella") | When a second product joins, the app offers to rename the parent ("Hazelnut spread") |
| The same parent exists twice under different names | Parents can be merged, see below. Parent names are unique within a household, ignoring case, so an exact repeat leads to the existing one |
| Unknown products are scanned but not sorted out yet | They wait in an inbox on the server, with count, location and date, and are not part of the stock. Home shows how many are waiting |
| Food without a barcode or brand (homemade jam, bread, loose apples) | A product may have no brand and no barcode. It is shown with its parent's name. See "Adding without a barcode" |
| A multipack has its own barcode (6 x 1 l milk) | Each barcode stores how many items one scan stands for, normally 1 |
| Different sizes under one parent (400 g and 800 g tins) | The total counts items. Where all sizes are known, the parent also shows the total amount ("7, 3.6 kg"). The minimum can be set either way, see below |
| One-off parents pile up after the item is used | Parents with no stock and no minimum are hidden on Home but still found by search |
| A question wider than one parent ("how much pasta?") | Not supported. There are only two levels (decided). Tags are put off |

### Minimum stock (proposed)

Each parent product has at most one minimum, either as a number of items ("4 items", the default) or as an amount ("2 kg", "3 l"). It is stored as a number and a unit.

With an amount, only products with a known size of the same kind (weight or volume) can be counted. When one is added without a size, the app asks for it. Items that cannot be counted are left out of the comparison, and the parent's page says so.

Missing items are drawn as outlines. For an amount, that is as many of the last product as it takes to reach the minimum.

A minimum can also be a number of pieces ("12 pieces"), see below.

### Adding without a barcode (decided)

For loose food, and for what carries a shop's own barcode. It searches before it creates anything, so it also works for buying the same again:

- A field for the name lists the parent products that match. Choosing one opens the form for putting it in, with its products.
- "New product: Cherries" below them opens the form for a new product without a barcode, with that name for its parent product. It is always offered, unless a parent product has exactly this name.
- It opens from the + on the home screen, from a button in the scanner, from "Add by hand" after scanning a shop's own barcode, and from the search on the home screen, which offers the new product when it finds nothing with exactly this name.
- On a parent product's page, the + also offers "New product…": by scanning it, or without a barcode, with the parent product already chosen. That is also what the + does while there is no product yet.

### Weight of single items (decided)

What is weighed in the shop has another weight every time, so the weight belongs to the item and not to the product: bags of cherries with 500 g and 480 g are two lots of one product.

- A setting of the parent product, "Ask for weight", next to the one for expiry dates, shows a field for the weight when something is put in. It is not shown for products that have a size, whose items are all the same.
- The weight can always be left empty. The item then counts as an item, but not towards a minimum in grams, and the page says so like for products without a size.
- Weights are whole grams. Volumes are not measured this way.
- The weight is shown wherever the item is: on the parent's page, in the list for choosing which one to take, and in the history. It stays the same when a part is taken out: "280 g of 480 g left".
- "Change weight…" in the menu next to an item corrects it. If only a part of it is gone, "Change what's left…" is the right one. It works like a new expiry date and can be undone. A weight can also be added or removed.
- If the parent product asks for weights, the scanner puts things in without one, like without a date, and offers to add it in the line of the scan. Each scan gets a line of its own, because each item has its own weight.

### Pieces in a package (decided)

"Always 12 eggs", whether that is one box of 12, two of 6, or two of 6 and one with 2 left. Pieces are a third kind of size, next to weight and volume: a box of eggs holds "6 pieces".

- They follow the rules for amounts, also in the minimum. Products without a known number are left out, and the page says so.
- A box that was opened counts with the pieces that are left in it, see "Taking out a part".
- The unit has no name of its own, it is always "pieces" ("Stück").
- Open Food Facts rarely has the number. It is used if the quantity says it clearly ("10 Stück", "6 eggs") and there is no weight or volume. "1 Stück" is not a size, as it is often something that is weighed.

### Taking out a part (decided)

Two eggs out of a box, 200 g out of a bag of cherries, half a kilo of flour: one rule for all of them. **An item stays the unit, and it can remember how much is left in it.**

- **What it holds**: a full item holds its own weight if it was weighed, otherwise the size of its product. What is left is a whole number of pieces, grams or millilitres, in the same unit. Empty means full.
- **Taking a part** says how much was taken, never what is left then, so that two people at once both count. At 0 the item is gone.
- **Two numbers**: items count packages, also those that are opened. Amounts are what is really there. Two boxes of 6 with 2 eggs taken out are 2 items and 10 pieces: a minimum of 2 items is met, and one of 12 pieces is not.
- **It is optional.** The whole item can always be taken out, and nobody has to keep track of the flour.
- **"Ask how much is taken out"** is a setting of the parent product, next to "Ask for weight". With it, everything that takes one item out asks how much: 1 is filled in for pieces, and the whole package is one tap away. Without it, one tap takes the item, and "Take some out…" is in its menu. It is on for a new parent product whose first product has a size in pieces, and can be switched off there. The last piece is taken without asking.
- **It is shown** wherever the item is ("4 of 6 pieces left"), with "1 opened" in the line below the name on the home screen. When asked which item to take, opened ones come first among those with the same date.
- **Discarding** works the same way: two broken eggs.
- **"Change what's left…"** in the menu says what somebody has counted, for when nobody wrote down what was taken. It can also make an item full again.
- **Something that is opened already** can be put in as such.
- **Scanning** asks as well, once for each scan, and each gets a line of its own. A barcode that stands for several items (a pack of 6 cans) takes out whole items and does not ask.
- **Without a known size** there are no parts, until somebody adds the size or says what is left. Eggs often have only a weight in Open Food Facts, so the form asks for their number in pieces if the shape is a tray.

| | |
|---|---|
| 2 boxes of 6 eggs, 2 are taken | 2 items, 10 pieces |
| A bag of cherries with 480 g, 200 g are taken | 1 item, 280 g. It is still the bag that had 480 g |
| 1 kg of flour, 250 g are taken | 1 item, 750 g |
| 6 cans in one pack | 6 items, as before |
| Eggs without a box | Items of 1 piece each |

What it does not do:

- A part cannot be moved, such as half a loaf to the freezer. Take it out, and put it in as opened there.
- It is one package at a time. Eight eggs out of two boxes are taken in two steps.
- If two phones without a connection each open one of two full boxes, two boxes are open afterwards, although it was perhaps the same one. The number of eggs is right.

### Amounts on the home screen (decided)

The large number always counts items, as the drawings do. If the parent product asks for weights or amounts, the sizes are pieces, or something is opened, the line below the name also shows the total ("Fridge, 980 g", "Pantry, 10 pieces, 1 opened"), as long as it is known for all items.

### List of all products, and deleting (decided)

"Products" in the settings of the app lists all parent products with their products below them, also those that the home screen hides, with a search. The filter "Unused" shows parent products with nothing at home and no minimum. A row leads to the parent product's page.

- A parent product or a single product can be deleted: by swiping in the list, from the menu on the parent product's page, and in the list also several at once, with "Select all". Everyone in the household can do it. Nothing is deleted automatically.
- Only if nothing of it is at home. Otherwise the app says that the items have to be taken out first. A minimum is no obstacle.
- Deleting a parent product also deletes its products. Their barcodes are free again, so scanning one starts over as with an unknown product. The name of a parent product can be used again too.
- A parent product stays when its last product is deleted.
- The history keeps the changes and the names, but they no longer lead to a page if the parent product is gone. Changes of deleted products cannot be undone.
- The app asks first, as it cannot be undone. If somebody has added a product to the parent product since, nothing is deleted and the app says so.

Proposed details, as built in the iPhone app:

- Selecting a parent product includes its products. Selecting all its products does not include the parent product.
- What is still at home cannot be selected, and the page says why. "Select all" and the selection only cover what the search and the filter show, so nothing hidden is deleted.
- If some of several cannot be deleted, the others are. The app names what stayed and why, and keeps it selected.
- If the answer of the server is lost, the app tries once more and then stops, and says that the item may have been deleted already.
- In the scan list, a line of a deleted product says so and leads nowhere.

### Merging parent products (proposed)

"Merge into another…" on a parent's page moves all its products, with their stock and history, to another parent, and removes the first one. The other parent keeps its name, default location and expiry setting. It takes over the minimum only if it has none.

A product without a name of its own is shown with its parent's name. Such a product gets the old parent's name as a local edit, so that it is still recognisable. Merging is not an event and cannot be undone, so the app asks first.

## Households (proposed)

- Locations, parent and child products, barcode assignments, local edits, lots, events and the inbox belong to a household. Open Food Facts records and pictures belong to a barcode and are shared by the whole server.
- Asking for a record or a picture looks it up if necessary, so the answer does not tell whether another household knows the product. What is left: an answer can be faster, or come although the API is unavailable. That is accepted.
- Keys of household tables start with the household, and so do the foreign keys between them. The database itself refuses a link between two households. An id or name used in another household neither clashes nor reveals that it exists.
- The household always comes from the session, never from the request. Something of another household is "not found".
- Tests refuse every query on a household table that does not name the household, and call every route that takes an id with one from another household.
- A new household starts with the locations Pantry, Cellar, Freezer and Fridge.

### Roles

| Role | How | Can do |
|---|---|---|
| Member | Joined through an invite | Everything in the app, stock, products and locations on the web, own passkeys and sessions |
| Household administrator | Stored with the user. The first person in a household is one | Also: name of the household, invites, members, their roles and sessions, importing a file, on the web |
| Server administrator | Stored with the user. Whoever uses the setup link is the first one. Others only with a command on the server | Also: create and delete households, recovery links for anyone, state of the Open Food Facts data |

- Server administrator rights only work on the web, and only for 10 minutes after using a passkey. After that the server page asks for it again, and a new session replaces the old one, so a stolen session is not enough.
- Whoever becomes a server administrator later loses all passkeys and gets a link for a new one, because an administrator of their household could have one of the old ones.
- Nobody can take over a server administrator: other administrators can neither make a recovery link for them nor remove them or delete their household. All of that needs a command on the server.
- App sessions never have administrator rights of either kind.
- The web interface shows server administrators no stock of other households. Whoever runs the server can still read the database, and people should be told so.
- The last administrator of a household cannot be removed. Someone who is removed loses all access, but their name stays in the history.

### Export and import

Decided by the owner on 25 December 2026: who may do it, that it is on the web first, that a household has to be empty to import, and that the history comes back. The rest is proposed. `../api/export.md` describes the file.

- One JSON file has everything in the household, but nothing about who may sign in. It is made to be read by other programs: locations go by their names, and the stock is with its product.
- It is for keeping a copy, for moving to another server, and for using the data elsewhere. It does not replace the backups of the server.
- Importing is refused if there are products or scans that wait. It cannot be undone, except by deleting the products.
- While it is sent or read, the file is in the data folder, without a name, as `/tmp` takes memory in the container. The history is written in parts. With 40,000 changes the server took 234 MB at most, measured on a Mac.
- People in the file never get access. Those who are not members are only names in the history.
- The iPhone app cannot do it yet. The format is part of the rules, so that it can write and read the same files. That matters most for a household without a server, where the phone has the only copy.

## Layout (proposed)

    server/   Python server, SQLite, Dockerfile, simple web pages, and the import in Rust
    rules/    the rules for stock and products in Rust, for the server and later the apps
    ios/      SwiftUI app, generated with XcodeGen
    android/  Kotlin app with Jetpack Compose
    api/      API description generated from the server, and example responses
    brand/    icon, web icons and package drawings
    docs/     design notes, plans and mockups

FastAPI with Pydantic, and SQLite through SQLAlchemy Core, without its ORM. Alembic handles changes to the database layout: they are applied when the server starts, after a backup, and a server refuses a database made by a newer version. PostgreSQL is not supported, but may be later, so nothing should depend on SQLite where it can be avoided. Web pages are Jinja templates. The server runs as a single process to keep memory low; the Open Food Facts import is a small Rust program of its own, which runs as a separate process and ends when it is done.

A minimal test server used about 80 MB of memory in Python (FastAPI) and about 5 MB in Rust, measured on a Mac after 300 requests. Python was chosen for the server because it fits the 256 MB target, is quicker to change, and generates the API description from the code. Measurements of the real server with an import are below, under "Local copy of Open Food Facts".

## Product data (proposed)

Every source delivers the same normalised record, `ProductInfo`, in which every field is optional:

    name, brand, size (number and unit), categories, package shape, picture

- **Sources** are ranked: local edits, then the Open Food Facts record. Another database would be one more source, with code to convert its data to `ProductInfo`. **Decided** on 25 December 2026: only one of the databases is used for a product, the first that knows its barcode. They are not merged field by field.
- **Merging** happens per field when a product is read: the first source that has the field wins, so local edits go on top of the record. A source can also state that a field is deliberately empty, so a wrong upstream value can be removed without replacing it.
- **Lookups with the API** are limited to 15 a minute for the whole server, and one household gets at most 10 of them.
- **Open Food Facts is credited**, with its licence, at the bottom of the web pages and in the settings of the apps.
- **Open Food Facts records** are stored with their original values and never edited, so they can be converted again if `ProductInfo` changes.
- **Local edits** therefore survive every refresh, and any field can be reset. In the forms, a field that differs from Open Food Facts shows its value below, with a button to use it. A product missing upstream simply has a local record only. They belong to one household, and are never sent to Open Food Facts.
- **Adding a missing product to Open Food Facts** (requested by the owner) happens in the app of Open Food Facts. "Add to Open Food Facts" is offered in the form for an unknown product, below its fields and with what is typed so far, and in the form for a product whose first barcode is not known there. It shows name, brand, size and barcode to copy, and opens `https://world.openfoodfacts.org/product/<barcode>`, which their app takes over and offers to add the product. It cannot be given any values. If it is not installed, there is a link to the App Store. Before its introduction was gone through once, it ignores the barcode, which the page says. The daily update of the copy brings the product back. If this turns out to be too much typing, the next step is signing in to Open Food Facts in Tinkeeper, with the login kept on the phone.

`ProductInfo` is our own structure, not a copy of the Open Food Facts one, which has many overlapping, language-specific and free-text fields.

Source records belong to a barcode; local edits belong to a product, because one product can have several barcodes. A product uses the source records of its first barcode.

Parent product, minimum count, default location and stock are not product information and are not part of `ProductInfo`.

### Local copy of Open Food Facts

The server keeps its own copy of all products worldwide, in a separate SQLite file that can be rebuilt at any time and needs no backup. There is no country filter: it would save little, and would miss products bought elsewhere or not marked with a country.

It is filled from **product files** that a workflow of this repository makes from Open Food Facts every night and publishes on ghcr.io (decided on 25 December 2026). `plans/product-data.md` has the reasons, the decisions and the measurements, `../api/products.md` the format. They have only what `ProductInfo` needs, with the names in all languages. Nutrition and others can be added to them later.

Measured on 26 December 2026: 0.90 GB for 4.7 million products, without pictures. Records that Open Food Facts marks as something other than food are left out.

**The import is a program of its own, in Rust** (`server/importer`; decided on 23 December 2026). It needs nothing from the server, only the files, and is much faster and smaller than the same import in Python was. In Docker on a Mac (arm64), with the limit of 512 MB and the files served from the same machine, the first import took 24 s and 17 MB of memory.

With page cache, the container uses everything up to its limit, but gives it back when it is needed.

- **Records in use** are also kept in the main database, shared by all households, so that the stock keeps its names and sizes while the copy is missing or being rebuilt. They are refreshed from the copy after each update. The copy has fewer fields than the API, so what only the API said is kept. Local edits still take priority.
- **First import**: starts by itself when the server first runs, in the background. It loads about 80 MB. Until it finishes, lookups go to the API. If the connection breaks, the download goes on where it stopped. The indexes are built at the end, because keeping them up to date takes most of the time, so a copy is not used before its first import is complete. A repeated full import updates the existing file in batches: it does not need space for a second copy, and the server can read it meanwhile. For development, the files can be kept in a folder that several servers share (`TINKEEPER_OPENFOODFACTS_DOWNLOADS`).
- **Names**: the one in the main language of the package. The copy has it, so the API is not asked for it any more.
- **Updates**: only the differences since the version that the copy has. After more than 90 days it loads everything again.
- **Without the product files**: if they are more than three days old, the importer goes on with the daily changes of Open Food Facts itself. If they cannot be loaded five times in a row, it does without them, and reads the complete export (14 GB, as a stream) if the copy is empty or older than the changes that Open Food Facts keeps, about two weeks.
- **Running it**: the server starts an update every day, as a separate process. Only one runs at a time. After a failure it tries again after 10 minutes, then with growing delays up to a day. `TINKEEPER_OPENFOODFACTS_COPY=false` switches the copy off; `just serve` does that.
- **Barcodes not in the copy**: also asked for from the API and stored with the records in use. The copy gets them with the next changes. "Not found" is remembered and tried again after 7 days. Errors and rate limiting are not remembered as "not found" and are retried with increasing delays.
- **Control**: the web interface shows server administrators the state of the copy and has a button to import or update it now. Nothing has to be done there for normal use.
- **Not in the Docker image**: it would be out of date at once and make the image larger.
- **Pictures**: fetched when a product is first used, in the small size, and stored on the server.

The API allows 15 product lookups per minute per IP address, which all households share. One household gets at most 10 of them. Until there is a copy, products over the limit wait in the inbox. One search request can also ask for several barcodes at once (tried with three), but search is limited to 10 requests per minute and sometimes refused anonymous requests.

**The iPhone app without a server** can keep the products of some countries in the same way, about 9 MB to load and 50 MB on the phone for Germany. It looks there first, and asks the API only for what it does not find.

The web pages and the apps credit Open Food Facts and name its licence (ODbL). So do the product files.

### What Open Food Facts is told about us

Decided by the owner on 25 December 2026. Open Food Facts asks for a `User-Agent` of the form `AppName/Version (ContactEmail)` in every request to its API. An email address in the app would be sent by every phone, and anyone could read it there. So the servers and the iPhone app send a link to the project instead, as Grocy does: `Tinkeeper/<version> (https://github.com/paulgessinger/tinkeeper)`, and `Tinkeeper-iOS` as the name of the app. This changes if Open Food Facts objects.

- Whoever runs a server can give an email address with `TINKEEPER_OPENFOODFACTS_CONTACT`. It is sent in place of the link. For a short time before, the server did not ask the API without it.
- A value that is not an email address, or that could break the header, is refused when the server starts. The address is not written to the log.

Proposed: the same is sent when pictures and the exports are downloaded. The import gets the address in its environment and not on the command line, where other users of the machine could see it.

### When the lookup finds nothing

Requested by the owner, and only in the iPhone app. The details are proposed:

- **Filling in**: an unknown product waits in the scan list as "New, not filled in yet". "Fill in now" opens its form and goes back to the list afterwards. At the end, the button that is otherwise called "Done" says "Fill in 3 new" and goes through the forms one by one. Closing the scanner leaves them waiting.
- **Photo**: so that it is clear afterwards what is what, the camera keeps a picture of each unknown product, without a button. It shows in the scan list, in the form and in the list of what waits. Any picture is better than none, and one that looks more like the front of a package replaces it: few words in large print, and none that only stand on the back. The app does not ask for the front, as it is only for reference.
- What the camera sees more than 8 seconds after the barcode is not used, as it is likely the next product. A front seen less than 1.5 seconds before the next barcode belongs to that product. Scanning the product again takes a new photo, but only a front replaces a front. If it was removed from the list before, it starts without a photo. Tapping the photo offers to take another, without a time limit.
- **The photo stays on the phone.** Others in the household do not see it. It is deleted when the product was filled in or discarded, or after a week.
- **Filling in from a photo** (requested by the owner): the photo from scanning is only for reference and is not read, as it often shows the wrong side. "Fill in from a photo" in the form opens the camera. Name, brand and size are read from that photo, which replaces the other one, and fill the fields that are empty. For the others, what it says is offered below. Another photo corrects what the one before filled in, but nothing that was typed. The language model of the phone looks at the picture, and the recognized text corrects its spelling. Without Apple Intelligence there are only the size and the brands of the household. The server does no image recognition. The parent product is not suggested yet.
- It was tried on front photos of 230 random products from Germany, Switzerland and France, see `tools/label-reading`. It has not been tried with the camera yet.

### Special barcodes

Shop-internal barcodes (such as weighed produce) are not globally unique and can contain a price or weight. The app says so and offers to add the item by hand, see "Adding without a barcode". They are never looked up or remembered. Only a receipt uses what Open Food Facts has under them, without the barcode, see "Receipts". The iPhone app reads the label for that form, see "Labels of weighed food".

Barcodes of eight digits starting with 2 are treated like all others, although they are meant for use within one shop: Lidl, Aldi, Penny and other chains print them on their own brands, and Open Food Facts knows about 70,000 of them. Two chains can use the same one for different products.

## Stock (proposed)

- The scanner has three modes, always visible and switched with one tap:
  - **Ask** (the default): each known product shows two large choices, Put in and Take out.
  - **Put in**: for putting away shopping. Every scan is put in without asking.
  - **Take out**: for cooking. Every scan is taken out without asking for the direction.
- The mode stays until it is changed or the scanner is closed. It then goes back to Ask, so that a forgotten mode does not cause wrong entries later.
- Taking out asks which item it is, in every mode, with a list by expiry date and location and the earliest date at the top. If there is only one, or all are identical, there is nothing to choose. If the parent product asks for amounts, it then asks how much of it.
- Items are moved to another location, or get another expiry date, weight or amount that is left, from the menu next to them on the parent product's page.
- Items can also be taken out without scanning, from the parent product's page. It asks which one in the same way, across all its products.
- Swiping a row to the left offers Take out and Discard, on the home screen and for each lot on the parent product's page. Both are for one item, and ask which one if there is a choice, and how much of it if the parent product wants that. Swiping far takes it out. On the home screen, swiping to the right opens the form for putting one in.
- Items under "Use soon" stand side by side, so holding one opens a menu with the same choices.
- In the scan list, swiping takes back what the row did: it discards what was put in, and puts back what was taken out. Counting down to 0 does the same. The row then leaves the list, and Undo brings it back. In the inbox it discards the product, after asking, because that cannot be undone.
- New and existing products are edited with the same fields in the same order, and so are parent products. In the form for a new product, the name is the title at the top, which can be typed over. The package shape is chosen from the drawings, not from a list of names.
- Scanning out something that is not in stock changes nothing and says so.
- Every change can be undone. Undo adds a reversing event and keeps the history.

Rules for lots and events:

- A lot is unique by product, location, expiry date, weight and what is left in one item. Adding more of the same increases its count. An empty lot is kept, so that history and undo can refer to it, but it is not shown.
- An event that would take more than the lot holds is rejected as a whole.
- Taking a part moves one item into the lot with what is left then, or takes it away if that is nothing. The event says how much was taken. Undoing it puts that much back, as long as nothing else has happened to that item.
- Sending an event again returns the event first stored, with the current counts. The same id with different content is an error.
- An event can be undone once. An undo cannot itself be undone. Undoing the "add" of an item sorted out from the inbox puts it back there. Undoing an "add" is refused if some of those items are already gone.
- A move is one event that takes items from one lot and puts them into the lot of the same product and date at the other location. It can be some or all of them, and does not change any total. Undoing it is refused if some of the moved items are already gone.
- Changing the expiry date works like a move, into the lot with the other date at the same location. A date can also be added or removed. The same goes for the weight and for what is left.
- Changing the location or date of an item just scanned is an undo followed by a new "add".

### Expiry dates while scanning

Decided: the order is barcode, date, next barcode, with no tap in between. The details are proposed:

- A day with one digit is not used if a letter is right in front of it, or if only the month has a zero: in "E6.01.27" and "6.01.27", the first digit was most likely not read, or not right.
- The date goes to the last scan, whether the product is known or not, and whether or not its parent product asks for dates. If that line counts several items, all of them get it. The same product with another date becomes a line of its own.
- It is set without asking, shown over the camera for a moment, and can be undone. Only the first date after a barcode counts, so that nothing else on the package can replace it.
- Because a wrong date is worse than none, it is only used if two readings in a row agree and it is at most ten years ahead. A date that has passed is offered in a button over the camera and only used when tapped, as it can also be the production date. If several dates are visible, one has to be marked, for example with "MHD" or "best before".
- "03/2027" means the last day of March. A date without a year, such as "05.01.", is used if it is at most 180 days ahead.
- In Ask mode the date can be read before choosing Put in. Taking out does not use dates.
- **Typing**: tapping the date of an item opens a number field, where `120327`, `12032027`, `0327` and `032027` all work, above a calendar.
- Unknown products keep the date in the inbox. Items of one product with different dates keep their own when they are sorted out together, unless a date is chosen there for all.
- The text is recognized on the phone. No picture is sent, and only those of unknown products are kept, see "When the lookup finds nothing".

### Labels of weighed food

Decided: after a shop's own barcode, the camera reads the weight and the expiry date from the label and fills them into the form for adding it by hand. The name is only a suggestion. The details are proposed:

- Nothing goes into the stock by itself. Weight and date are shown over the camera and in the line of the scan, and can be changed in the form.
- **Weight**: only used if something else on the label agrees: weight × price per kilo = price, or the weight or price in the barcode. Two readings also have to agree. Otherwise the field stays empty.
- **Expiry date**: the latest one on the label, as the others say when it was packed and until when it may be sold. If only today's date can be read, it is taken for the day of packing and not used. A later date replaces the first one as long as the label is still being read.
- **Name**: the language model of the phone picks it from the recognized text, on phones with Apple Intelligence. It appears in the search as "On the label: …", and tapping it looks for it. A name that is not in the text is dropped, as the model also makes them up.
- Labels stick on packages in all directions, so the picture is also read turned, until something is found.
- A weight that was read is shown in the form even if the parent product does not ask for weights, except for products with a size. For a new parent product, "Ask for weight" is then switched on.
- Taking out reads no labels.
- It was tried on photos of 201 labels from Switzerland, Germany, France, Austria and Greece, see `tools/label-reading`. The weight was found on 81 %, on 88 % with turned pictures, and never wrong. On the pictures that were not tiny, the date was right on 90 % and wrong on 4 %, and the name usable on 75 %. It has not been tried with the camera yet.

### Connection

Decided: without a connection the app shows what it had last, and all changes can be made. They are sent later. What is clear by then is resolved without asking, and only the rest is listed. The details are proposed, and only the iPhone app does this so far:

- **The household is on the phone**, in a database of its own, and all pages read it from there, with and without a connection. So they open at once, and the rules (`rules/`) work out the stock on the phone as the server does. `plans/local-mode.md` describes it, and "Syncing" in `../api/README.md` the requests.
- **When it syncs**: after each change, when the app is opened, every 30 seconds while it is in front, when the connection is back, and by pulling down.
- **A line at the top** says when there is no connection, from when the data is, and how many changes are not sent yet. It also says if the server is too old for the app, or for a change.
- **Changes that did not work** because somebody else was faster are on the home screen, "1 change did not work". Nothing of such a change was done. The list says what it was and why, and offers what is still possible: "Choose another one" for an item that is gone, "Sort again" for something put into a product or a location that was deleted, and "Forget it". "Forget all" asks first. `plans/local-mode.md`, "Changes that overlap", says which changes end up there.
- **New barcodes** need a connection. Without one, the scan goes to the inbox, and the app asks for the name as soon as it can.
- **Receipts** also need one, as only the server matches them. Without it, "Read a receipt" is not offered.
- **Scans** are changes like all others. Only a question that is not answered yet, such as which item to take, is lost when the scanner is closed, after a warning.
- **The first time**, everything has to arrive before anything is shown. After an update of the app everything is loaded again, as the new version may know more, and the old data stays until then.
- **Signing out** deletes all of it, after trying to send what is waiting, and asking if that did not work. If the session ends by itself it stays, until somebody else signs in.

**A household from before the server** (proposed, iPhone only): whoever has started without a server can connect to one later, with "Connect to a server" in the settings or the link for new members. If the household on the server is still empty, it comes along with its whole history. Otherwise what is there now is added to it, see below. `plans/local-mode.md`, "Connecting a server", has the details.

1. The person signs in as always.
2. A list shows each location in use on the iPhone, with the one of the same name on the server chosen already. Several can become the same. For one that is missing there, the list has "Add …" with its name, above the others. It is added on the server when the person goes on, or, if there is something in the household already, once they have seen what will happen.
3. The app sends everything and says how far it is. This can be closed, and goes on later where it was. The home screen and the settings say that it is not finished.
4. **Until the server has confirmed everything, the household on the iPhone stays complete and in use.** What is changed meanwhile is sent as well. "Do not connect" stops it at any point: everything stays on the iPhone, and what the server has got already stays there too.
5. Then the app uses the server, and the household on the iPhone is deleted.

**If the server does not have everything**, nothing is deleted. The app lists what the server has refused, and products of which it has another number. The person can stop ("Do not connect"), or finish without it after a question. If a matched location is deleted on the server before anything is there, it is matched again.

**If the household on the server has something in it already**, the app asks once the locations are matched, before it sends anything:

- **"Is it the same food?"** (decided by the owner that it asks), only if there are products that both know. "Yes, the same food": their numbers on the server stay. "No, other food": the numbers are added up. Products that the household does not know are added with either answer.
- **What will happen** is shown for the answer: how many products are new and how many are known, how many items the household has afterwards, and each product with its number before and after. If something changes there in between, it is shown again.
- **The history stays behind**, and the page says so. The household's names, minimums and settings win for everything it knows.
- The answer can be changed until "Connect" is tapped. After "Do not connect", it can be another one the next time. What has arrived already is recognised, so nothing counts twice.
- **"Please check the number"**: if some of a product had arrived, and it was changed both on the iPhone and on the server since, nobody can say how many there are. The number on the server stays, and the app lists the product.

Two things make this safe:

- Each change has an id created on the phone, so sending it twice does not count it twice.
- Changes of stock say "add 2" rather than "set to 5", so changes made by two people at once both count.

The history shows when a change was made, and is sorted by it, not by when it arrived.

### API versions

There will be two apps, and people do not update at the same time. Changes within `/api/v1` therefore have to work with apps that are already installed: new fields are optional, and nothing is removed or renamed.

New values of a field that exists, such as another type of event, are only a problem for the Android app, which then refuses the whole answer. The iPhone app gets the stock as rows and works out the rest itself, so another type of event only leaves a line in the history that it cannot describe. Before others are invited, Android has to skip what it does not know, too.

The iPhone app needs a server with `POST /api/v1/sync`. With an older one it says that the server has to be updated. A server that does not understand a change of a newer app leaves it on the phone, which says the same.

## Receipts (proposed)

A photo of a receipt becomes a list of what was bought, to go through one line at a time. It is for putting away shopping without scanning every item, and for checking that nothing was forgotten.

Decided by the owner on 23 December 2026:

- No outside service. The text is recognized on the phone; matching is done by the server, without any model.
- The server keeps what was read from a receipt, not the picture, so that someone else in the household can finish it.
- Prices are kept.
- The iPhone app comes first.

### Reading

- The phone recognizes the text with `RecognizeDocumentsRequest`, which keeps rows and columns, so the price column can be told apart from the names.
- A parser per chain (REWE, Lidl, Aldi, Edeka, Migros, Coop, Carrefour…) and a general fallback turn it into the shop, date and time, the receipt number, the lines and the total. A line is an item when it ends in a price and a tax letter (`6,39 A`). Lines for deposit, bags, discounts and payment are left out; a discount is taken off the line above it.
- Counts come from lines such as `2 Stk x 1,29`. A deposit line is a hint as well: `PFAND 0,48` after a drink is most likely six bottles at 0,08. The phone tries 0,25 (one-way), 0,15 (returnable plastic) and 0,08 (returnable glass), in this order, and takes the first that divides the deposit; the count can be changed.
- Weighed food has a line such as `1,236 kg x 1,99 EUR/kg` above its price. That is one item with its own weight, see "Weight of single items". The weight is only used if weight × price per kilo = price, the same check as for labels of weighed food, and is rounded to whole grams (1236 g). It is shown even if the parent product does not ask for weights, except for products with a size. For a new parent product, "Ask for weight" is then switched on.
- If the lines do not add up to the total, the list says so, as a line was probably missed.
- The same receipt again (same shop, date, time and receipt number) opens the one already read.

### Matching

Each line is matched in this order, and the first that finds something wins:

1. **Remembered links**: chain and line text, after folding, lead to a child product. They belong to the household and are made whenever a line is confirmed or corrected. After a few receipts most lines should be found here.
2. **The household's own products**, by brand and name. There are only a few hundred, so this is done in memory, like the search for parent products, and needs no SQL of SQLite's own.
3. **Open Food Facts**, with a full-text index (FTS5) in the copy's own file. SQLite's own SQL is acceptable there, as the copy can be rebuilt at any time, and `offcopy.py` already reads it with plain `sqlite3`. Choosing a suggestion brings its barcode, picture and size, as if it had been scanned.

The index belongs to the importer (`server/importer`), like the copy's other tables: `copy.rs` gets the table, and its `VERSION` goes up, so every server imports everything again once. The product files are the same for that, and do not change. A first import builds the index at the end, like the index of the barcodes; after that, triggers keep it up to date. Measured on 24 December 2026 on a Mac (arm64, not in Docker), with the export of that day (4.8 million products) served from the same machine:

| | Without the index | With it |
|---|---|---|
| First import | 31 s | 40 s |
| Two days of changes | 0.8 s | 1.0 s |
| Most memory of the import | 19 MB | 23 MB |
| File | 1.78 GB | 1.96 GB, of which 178 MB is the index |

A search takes 1 to 60 ms, a single common word ("BIO") about 0.1 s. Words of one letter are left out, as they match much of the copy, and products without a name are skipped. Brand and name count the same: weighing the brand more put cheese from "Heinrichsthaler Milchwerke" before milk.

The countries where a product is sold would add about 60 MB; 37 % of the products are sold in Germany, Switzerland, France or Austria. They would help to put those first, not to leave others out. Not kept until real receipts show that the order needs it.

Receipts shorten words anywhere and write umlauts out, so both the line and the names are folded the same way (ö → oe, ä → ae, ü → ue, ß → ss, case) and every word of the line is matched as the start of a word. A test on the copy's German barcodes found "REWE Bio passierte Tomaten" from `REWE BIO TOM.PASS.`, but not Barilla's spaghetti, whose barcodes are Italian: filtering the copy by barcode country is wrong. It would need the countries where a product is sold, which the copy does not keep yet.

A receipt rarely says which size or variety it was, so Open Food Facts gives a short list to choose from, not an answer. Products with a shop-internal barcode are suggested too: name, brand, shape and size fill in the new product, but the barcode is left out. The suggestion and the button say so ("Put in 1 without a barcode"). They come after the others, but first for a line with a weight, whose size is then left out as well. Each name is listed once, as there is an entry for every weight somebody scanned.

### Confidence

Each line shows one of four levels, not a percentage, as the scores of a full-text search are not probabilities:

| Level | When | Default |
|---|---|---|
| Sure | A remembered link | Ticked |
| Likely | Exactly one strong match among the household's products | Ticked, marked |
| Guess | Several candidates, or only Open Food Facts | Not ticked |
| Unknown | Nothing found | Not ticked |

Weighed food without a remembered link is a Guess if Open Food Facts has something by that name, and Unknown otherwise. Once put in, its text on the receipt is what identifies it.

### The list

Mockups: screens 7 and 8 in `mockups/core-screens.html` (section "Receipts"), also as `mockups/7-receipt.png` and `mockups/8-receipt-line.png`.

- The top shows the shop, place, date and time, and whether the lines add up to the total.
- The list has two parts: "To look at" (Guess and Unknown, not ticked, each with a Look button) and "Ready to put in" (Sure and Likely, ticked, each with the count to change).
- Each row shows the receipt text, small and in a fixed-width font, with the level next to it, above the product with its drawing, name and size. Under the name are the parent product, the location and the price. Counting down to 0 or swiping removes a line, as in the scan list.
- One button puts in everything ticked at once, "Put in 7 lines", and then opens the rest.
- The rest are shown one at a time (screen 8):
  - At the top, the line as it was printed, with the deposit line under it if there is one, so that the count can be checked.
  - The best three candidates, each saying where it comes from: "Yours" with its parent product and stock, or "Open Food Facts, new for you". One is chosen with a tap. Each shows its package, its shape guessed from the categories as for a scan; only "Not found" has the empty dashed outline.
  - A search field, already filled in with the line.
  - For a candidate from Open Food Facts, the parent product it goes into, suggested as when sorting out a scan and changed with a tap. A new one is offered with the name of the product, until another is typed. Choosing the candidate and "Put in 6" is then enough: the line does not go through sorting out.
  - The count, with where it came from ("6 bottles, from the deposit of 0,48 €") and the price per item; the location, from the parent product's default.
  - **Scan the package**, "Not food" and "Later". Scanning settles the line for certain and brings the barcode: one of the household's products is put in at once, a code that is new for the household becomes the chosen candidate, as one from Open Food Facts. "Later" leaves the line open on the receipt.
  - A line that is not found, and food that has no barcode, use "Adding without a barcode": the name field is filled in with the line, written normally (`BANANE CHIQUITA` becomes "Banane Chiquita") to be corrected, and lists the parent products that match, with "New product: …" below them. The form gets the count, price and weight from the line, and its "add" carries the line, so that the server marks it in the same transaction.
- The choice is remembered for this chain, so that the line is Sure next time.
- **Scan the packages**, above the lines while some are open, opens the scanner for this receipt. For a large shop this is probably the fastest way: the receipt then mostly makes sure nothing is missing. This scanner only puts in, and needs a connection; without one the button is off and says why.
  - A scan ticks off the best open line for its product (Sure before Likely before Guess, then the order on the receipt), puts in the line's count with its price, and remembers the link. The line's count, as it may have been changed in the list, wins over the items per scan of the product. A line with a weight brings it, for a product that is weighed.
  - A further scan of a product whose line is done ticks off another open line with the same text, as shops print a product bought twice on two lines. A different line is not ticked by it, even a weaker one. Once none is left, the scan adds nothing by itself: it says "6 put in already, from the receipt" and has a button that puts in one item without a line. This counts lines put in before the scanner opened too. Further scans share that row.
  - A scan that matches no open line asks "Which line of the receipt is it?" with the open lines and "Not on the receipt". Nothing goes into the stock before it is answered, and the camera goes on meanwhile: further scans of the product are collected in the question. Choosing a line ticks it off and remembers the link. "Not on the receipt" counts the scans as usual, and so it is for that product until the scanner closes.
  - A barcode that is new for the household gets a line too: by itself if a candidate of an open line from Open Food Facts has that code, otherwise with the same question. The line then has it as its chosen candidate, as "Scan the package" on its page does, and waits among the lines to look at, where it is sorted out with its parent product. It does not go to the inbox, so that it cannot be put in twice. A further scan of that barcode goes to another open line with the same text, or joins its row. "Not on the receipt" sends it to the inbox as in the scanner, and so it is for that barcode until the scanner closes.
  - The barcodes given to lines are kept on the phone for each receipt, so that closing the receipt and going on from "Not finished" loses none, and the scanner opened again knows them. One is dropped once its line is put in, or once another line with the same package gave it a product: the line is then matched to that product. Such a line is named by its text, says "Scanned, new for you" without a level, and its page asks for the parent product.
  - Removing a row, or discarding it, undoes all its events and opens its line again. Undoing that ticks the line off again if it is still open. Only a line the server says was done elsewhere stays done. Its row is not stored and says that somebody put the line in already; sent again, it goes to another open line with the same text, or is put in as not on the receipt.
- Each line put in is one "add" event, with an id from the phone, at the parent's default location, and can be undone. A parent product named on a line's page is only created when the line is put in, with the location it is put in as its default. Receipts have no expiry dates; they can be added in the list afterwards, by typing or with the camera.
- An unfinished receipt stays open on the server until every line is done.

### Prices

A price belongs to the "add" event, not to the lot: a lot is unique by product, location and date, so two purchases at different prices often end up in the same lot. The event stores the price per item (the line's amount divided by its count) and the currency, and refers to the receipt line it came from. A lot's price, where one is wanted, is worked out from its "add" events. Items put in by scanning have no price. What prices are shown, and where, is still open.

### Storage

Three tables, with `household_id` in every key, like all household tables:

- **receipts**: id from the phone, chain, date, time, receipt number, currency, total, who read it and when. Chain, date, time and number together are its `same_key`, unique in the household and only set if all four are known, so that the same receipt opens the one already read. A receipt is open while one of its item lines is.
- **receipt_lines**: receipt, id from the phone, position, kind (`item`, `deposit`, `bag`), text, amount, count, whether the count came from the deposit, unit price, grams, deposit, discount, `not_food`, and `event_id`, the "add" it was put in with. The add refers back to the line with `receipt_line_id` and marks it in the same transaction; undoing the add empties `event_id`, which opens the line again. "Later" leaves a line as it is and needs no state of its own.
- **receipt_links**: `receipts.link_key` of chain and line, which keeps the digits, to a child product. Made or replaced whenever a line is put in. A link to a deleted product is ignored.

The "add" event gets a price per item, a currency and the receipt line, as said under "Prices".

### Routes

The JSON is in `api/README.md`, "Receipts". Every request that creates something has an id from the phone, as elsewhere.

- `POST /api/v1/receipts`: what the phone read. The server matches the lines and answers with the receipt and, for each item line, its level and up to three candidates. Sending it again, or the same receipt with another id, returns the one already stored, with `already_read`.
- `GET /api/v1/receipts`: the open receipts of the household, newest first, for the home screen.
- `GET /api/v1/receipts/{id}`: one receipt as it is now, matched again for the lines that are still open.
- `POST /api/v1/receipts/{id}/put-in`: one or more lines, each with an event id, the product, location, count and weight. Each becomes one "add" event with the price, and a remembered link. For a product the household does not have yet, the line also has its barcode and parent product, and the server creates it with that product id in the same transaction, from the copy of Open Food Facts. This is the only way for such a candidate.
- An "add" event may carry `receipt_line_id` and the price, as adding without a barcode does; it marks the line in the same transaction. A line that is done already refuses it with `line_done`, and the add is not made.
- `POST /api/v1/receipts/{id}/lines/{line_id}/not-food` and `DELETE` of the same: "Not food", and back.
- Undoing the "add" of a line opens the line again.

### In the iPhone app

- The way in is the button with a receipt at the top of the home screen, next to the + for adding without a barcode. Its first page lists up to three receipts that are not finished, from `GET /api/v1/receipts`, to go on with one of them without another photo. It only shows when the server answers `GET /api/v1/receipts`, so an older server hides it. Debug builds always show it, to copy the recognized rows.
- The photo comes from the document camera (VisionKit), which finds the edges of the paper and straightens it, or from the photo library.
- A debug build shows the rows that were recognized and can copy them, to collect the layouts of other chains. Only text is copied, never the picture.
- A debug build can also keep the photos on the phone, with what was read, how the lines were matched and what was chosen for them, to improve reading and matching with real receipts. This is off until it is turned on in the settings, under "Debug". The photos leave the phone only when they are shared by hand, are not backed up, and stay until they are deleted there. `tools/label-reading/README.md`, "Receipts", says how to measure with them.
- **Without a server** (`plans/local-mode.md`) receipts are left out at first: matching needs the copy of Open Food Facts on the server. Matching against the household's own products alone could work on the phone later.

## Login (proposed)

The app opens the server's login page in the system browser and receives a one-time code that it exchanges for a Tinkeeper session. The exchange is bound to the app instance that started it (PKCE). The apps only ever see Tinkeeper sessions, so they do not depend on how somebody signs in.

The login page has a button for passkeys and nothing else.

### Passkeys

- They are created and used on the server's pages, not by the apps. This works for a server at any address, and the same way on iPhone and Android.
- A user can have several. A passkey in iCloud Keychain does not reach an Android phone.
- User verification (Face ID or similar) is required and checked by the server.
- Challenges are signed by the server and expire after 10 minutes, so handing them out takes no memory. Only the used ones are remembered, because each works once.
- Whatever decides who has access needs a passkey used in the last 10 minutes: adding or removing passkeys, links, roles and removing members. A stolen session alone is then not enough to get in for good or to lock people out. One that is stolen within these minutes is.
- A session on the web lasts 30 days after signing in, however much it is used (decided by the owner on 24 December 2026, before it was 12 hours). With 12 hours, somebody who has the pages on their phone signs in every day. A longer session does not decide who has access, because of the rule above. Whoever steals one can read and change the stock and the products for that long. With one of an administrator they can also change locations and the name of the household, end sessions and withdraw links. It is not extended while it is used, so a stolen one ends as well, and reading a page writes nothing. Whoever loses a phone can end its session on the account page, or an administrator can end all of them. The sessions of the apps stay at one year.
- They are bound to the server's domain and do not survive a change of it. The domain has to be final before anyone is invited.
- The public address is a setting. Passkeys, invite links and secure cookies use it, not what the request says.

### Invites and recovery

| Link | Created by | Result |
|---|---|---|
| Setup | Only a command on the server, while it has no administrator | A household, and its first administrator, who is also the one of the server |
| New household | Server administrator | A household and its first administrator, who gives it its name |
| Join | Household administrator | A member of that household |
| Recovery | Household administrator for their members, server administrator for anyone, but neither for a server administrator | One more passkey for an existing user |

- A link works once, for 7 days, or 24 hours for setup and recovery. Opening it does not use it up, only creating the passkey does.
- Its token is behind the `#`, so that it is not in server logs or link previews. Only a hash is stored.
- A command on the server creates the same links, so nobody can be locked out for good.
- The first visitor of an empty server gets nothing without the setup link.
- A passkey made with a recovery link says who made the link, on the account page of its user. An administrator could use the link themselves, and this is how the member can notice.
- There is no email and there are no passwords.

### Development login

A page on the server that asks for a name, a household and the roles. Everything after it (one-time code, exchange, sessions) is the real flow. It must be switched on by a setting, and the server refuses to start if it is combined with a public HTTPS address. Rights on the server that were given this way end when it is switched off.

## Web interface (proposed)

Decided by the owner on 24 December 2026: everyone in the household can edit there, and it is a fallback, not a third main interface.

- **Everyone**: login, the stock with search, a page for each parent product, the history, and an account page for the own name, passkeys and sessions. Also:
  - **Stock**: putting in, taking out, also a part, throwing away, moving, changing the date, the weight or what is left, correcting the count, and undoing, from the page that shows it and from the history.
  - **Products**: a table of all of them, with a search and the filter "Unused". Creating, editing, merging and deleting, also several at once. Barcodes can be added, which looks them up, and removed.
  - **Put in**: one field for a name or a barcode. A barcode scanner that types works with it. It searches before it creates anything, as in "Adding without a barcode".
  - **Inbox**: sorting out what was scanned and is not known. All scans of a barcode are one entry, as in the app: they become the same product in the same place, and keep the expiry dates they were scanned with unless one is chosen for all. What is scanned after the page was opened waits for the next time.
  - **Scan**: reading barcodes with the camera, see below.
  - **Locations**: adding, renaming and deleting, on the settings page. Only one that was never used can be deleted, and not the last one.
- **Export**: everything in the household as one file, on the settings page, see "Export and import".
- **Household administrators**: name of the household, members, invites and importing a file. These are on the settings page as well, but others do not see them there.
- **Server administrators**: households, recovery links, state of the Open Food Facts copy and the button to update it.

Plain HTML from the server, no JavaScript build. Only the page for scanning and those that use passkeys need a script. Everything else works without one; the small one in all pages is mostly for phones, see below.

- Every form that changes the stock carries the id of its event, made with the page. Sending it twice, for example with a double click, counts once. Going back and sending it with something else in it is refused, and says so.
- The corrected count is sent with the count that the page showed, so that the event stays relative and other changes made meanwhile are not lost.
- A form with a mistake is shown again as it was typed, with what to correct. Everything in a form is stored, or nothing.
- A form for editing only changes what was changed in it, compared with what it started with. What others changed since stays, and all other fields keep following Open Food Facts.
- The package drawings are in one file, which browsers keep until it changes. With the drawings inside, the form for a product was 570 kB. Now it is 150 kB, and the drawings are 130 kB once.
- Only files that are the same for everyone are compressed, not the pages. A page can show what is in its address next to what the household has. Another site could open it with its own guesses, and somebody who listens could tell from the compressed size which of them are right (BREACH). Compressing the pages would need protection against that, and they are small enough without.
- What cannot be undone (deleting, merging, discarding a scan) or can change a product's name (removing a barcode) has a page of its own that asks first.

### On a phone

Windows up to 36rem wide get the layout of the iPhone app, in the browser and from the home screen. It is the same HTML with another style sheet (`phone.css`).

- **Tabs** at the bottom: Stock, History and Settings, with the scan button next to them. All other pages have a button to go back instead, as in the app. The table of products, the account and the server page are reached from the settings, and signing out is there, too.
- **A parent product** has "Take out" and a plus at the bottom. Which one is only asked if there is a choice, in a sheet. Editing, merging and deleting are in the menu at the top.
- Sheets and menus are popovers and the search opens when it has the focus, so none of this needs a script.
- **Back** leads to the page that somebody came from, where it was scrolled to and with its filter, and leaves out the forms in between. Browsers without the Navigation API, or without a script, open the page above instead.
- Opened from the home screen, there is no button to load a page again. So the stock, a parent product, the history, the inbox and the settings load again when somebody comes back to them after a minute.
- **Without a connection** there is a page that says so and tries again by itself. A service worker keeps this page and the style sheets, and nothing about the household: no stock without a connection, unlike in the apps, but also nothing left on the phone after signing out. It never touches forms, because the server could then not tell those of other sites apart.
- iPhones keep the cookies of the home screen apart from those of Safari, so one signs in there once more.

### Scanning

One page, with the modes of the app: Ask, Put in and Take out. It works as described under "Stock", with these details:

- The camera starts when the page opens, and stops when it is hidden. If it may not be used, if there is none, or if the address does not start with https, the page says what to do. A barcode can always be typed, also without a script.
- Each scan gets a row with what became of it, newest first. The questions are in the row, so that scanning can go on: put in or take out, and which item. An answer to "Ask" does not change the mode.
- What was put in goes where it is usually kept. If the parent product asks for expiry dates, the row has a field for it. Unknown products go to the inbox. A shop's own barcode only leads to the search by name.
- If a barcode stands for more items than there are of the chosen one, the rest gets a row of its own.
- The server makes the rows and decides everything about them. The script sends the same form that also works by hand, and shows the answer.
- Each scan has an id from the browser. What is stored for it gets the same id, and what follows from it (undoing, a date, the rest of a pack) gets one that is derived from it. So everything can be sent again without counting twice.
- If the server does not answer, the row says so and can be sent again, which also happens by itself when the connection is back. Only the open page keeps these scans, so it asks before it is closed.
- Only this page may run WebAssembly and send something from a script (`wasm-unsafe-eval` and `connect-src 'self'` in its content security policy). The pictures never leave the device.

Safari has no detector for barcodes that is switched on, so the page has one in WebAssembly, from this server: **ZXing-C++**, as zxing-wasm. It is 1 MB, which browsers keep, and is described in `server/src/tinkeeper/static/zxing/README.md`. It was compared with ZBar on simulated clips of a second, 15 pictures each, moving and coming into focus. They were made from photos of Open Food Facts, 178 for choosing the settings and 146 others for checking them:

| | Read in two pictures, of 178 | Of 146 | Time for a picture, on a Mac |
| --- | --- | --- | --- |
| ZXing, as it is used | 140 | 102 | 9 ms |
| ZBar | 63 | 50 | 25 ms |

- On single photos that are sharp, ZBar is slightly better: 153 instead of 146 right, of 1158, most of which show no barcode.
- A code only counts after it was read twice. While one is in view, another one needs four readings, and only the first code found in a picture is used. Without the last two rules, 5 of the 146 clips also gave a wrong code, with them 1. They were made after seeing these, so new photos may give more. 300 clips without a barcode gave none.
- UPC-E, the short form on some American packages, is not read by the camera, because most wrong readings were of this kind. It can be typed.
- The same code counts again after it was out of view for 1.5 seconds.

It was tried in Chromium with a recorded picture as the camera, and in WebKit with a drawn one. It has **not been tried with the camera of a phone**.

Next, only if it is missed: scanning without a connection. Reading the labels of weighed food stays in the iPhone app.

### Expiry dates

Decided by the owner on 25 December 2026: they are read in the browser and never on the server. The details are proposed.

- **Read dates** is a button over the camera of the page for scanning. When it is pressed for the first time, the browser downloads about 7 MB, and keeps them. The page remembers the choice on this device. Without the button, nothing of it is loaded. The pictures never leave the device.
- After something is put in, whether the product is known or not, a frame shows where to hold the date, and the picture is twice as large. In Ask mode this starts with the answer "Put in". The next barcode ends it, and so does "No date".
- **Somebody confirms each date**, unlike in the app: it is shown over the camera, with "Save date" and "Another date". If it has passed, the page says so. A date that was refused is not suggested again for this item. What is not confirmed before the next barcode is dropped.
- A date is stored as if it was typed: what was put in is undone and put in again with it. This also works for what waits in the inbox. It can be corrected in the row.
- **What reads it**: two small models of PaddleOCR (PP-OCRv5 mobile) and a program in Rust, as WebAssembly, in `server/reader/`. Its README has the measurements. Tesseract was tried first and read 29 % of the dates on 665 photos, and 58 % when it only got the date. The models read 85 %, about as many as the text recognition of the iPhone, with fewer wrong ones.
- **The same rules as in the iPhone app** decide which date counts, see "Expiry dates while scanning". They are in `rules/src/dates.rs`. Here, the model also has to be certain of each digit.
- The Docker image makes the files for the browser itself. For development, `just reader` does. If they are missing, there is no button.

The photos were mostly of Korean packages. On an iPhone, 5 of the first 6 dates were right, on a page for trying it that is gone now. For the wrong one, two rules were added: a day without its first digit is not used, and neither is a date with a digit that the model is not certain of. The page for scanning was only tried with a drawn camera, in WebKit and Chrome. **It still has to be tried on a phone, with 30 to 50 packages from home.** Most dates should be read within a few seconds, and almost none wrong.

## Hosting (proposed)

- An HTTPS proxy is in front, and the server cannot be reached around it.
- Signing in, invites and the code exchange are limited to 30 attempts a minute for one address.
- Requests are limited to 32 kB (128 kB for the forms that delete several products, 20 MB for importing a file, which is only read once it is known that an administrator sends it), 15 seconds (2 minutes for the file), and 100 at the same time, because the memory is limited. One customer can have 10 unfinished ones.
- Requests for other host names are refused, and the server does not describe its API.
- The server should not be able to reach the home network or the tailnet, so that a break-in does not spread.
- The database is backed up every night to another machine. Restoring is tried before anyone is invited.
- Deleting a household removes all its data. Backups expire after 14 days.
- The Docker image runs as a normal user, with a read-only file system and one volume.

## Package drawings (proposed)

The Shelf look needs a shape for each product. About forty shapes cover most food, from tins, jars, bottles and boxes to fresh produce, fridge packs and drinks; `PackageShape` in `server/src/tinkeeper/models.py` lists them, plus a plain fallback. The shape is guessed from Open Food Facts packaging and category data and can be changed.

The colour comes from the product picture. Until then it is picked from a fixed palette by the product's id.

**Choosing the colour** (requested by the owner): a button on the line of the shape, which needs a shape first, opens the drawing in each palette of it, after "Auto", which leaves it to the id. The choice (`look`) is a local edit that names the drawing and the palette, because a box can be tall or flat and the two share some palettes. It is dropped when the shape changes to one that does not have it. On the web, the colours are in a line below the chosen shape. The Android app draws it but cannot change it yet.

### One source (decided)

The web and the iPhone app draw from it. Details are in `brand/README.md`.

- **Source**: the SVGs in `brand/packages/`, one for each shape and one for its outline when it is missing. They are the only reference for how a package looks. Colours stand for roles, such as body, label or detail.
- **Script**: turns them into one `packages.json` with sizes, paths, roles and palettes. It only writes a few basic path commands, so that a short parser is enough.
- **Apps**: each has one small function that draws the paths in the colours of the product. Any colour works, also in dark mode, and a new shape needs no code. Missing items are drawn as dashed outlines from the same file.
- **Web**: draws the same paths as SVG.

No SVG library, and no code shared between the apps. Picking the shape and colour for a product is written on each platform.

Still proposed: rules that have to give the same result everywhere (picking a drawing, expiry dates, barcodes, server addresses, sizes, wording of changes) get shared test cases as JSON in `api/`, which the tests of each platform run.

## Texts and languages (proposed)

The iPhone app is in English and German. English is the language of development and is shown for every other language. The app follows the language of the phone, which can also be set for this app alone in the system settings.

### One catalog

Decided by the owner: Xcode string catalogs, typed access from generated code, no string extraction, and a way to share the texts with Android later.

- **`ios/Tinkeeper/Sources/Texts/Localizable.xcstrings`** has all texts, `InfoPlist.xcstrings` the two permission texts.
- **Xcode's own symbols** are used, not xcstrings-tool. The key `stock_put_in` becomes `.stockPutIn`, and a text with placeholders becomes a function with named, typed arguments. This needs no dependency, and the symbols also work outside the main actor. xcstrings-tool would do the same with a build plugin, which would have to keep up with each Xcode version.
- **Whole sentences**, with placeholders and plurals. Facts may be listed with commas ("Pantry, keep 2") and whole sentences may follow each other, but no sentence is put together from pieces.
- **`just check-texts`** finds texts in the code that are not in the catalog, keys that nothing uses, missing translations and anything that Android could not have as well. `just test-ios` runs it first. It does not notice a single lower-case word outside of a view.
- **Tests** run in English, whatever the language of the simulator.

### Sharing with Android

The catalog stays the source. `python3 ios/texts.py android <res>` writes `values/texts.xml` and `values-de/texts.xml` from it. This is a proof that it works; the Android app does not use it yet. When it does, the files are generated and committed like the package drawings, and texts that only Android has stay in its own `strings.xml`.

For this to work, the catalog only uses what both have. The check makes sure of it:

| In the catalog | On Android |
|---|---|
| Key `event_added`: lower case with underscores, starting with the area of the app | `R.string.event_added` |
| `%1$(count)lld`, `%2$(product)@`: always numbered and named, only whole numbers and text. Dates, sizes and other numbers are formatted before | `%1$d`, `%2$s` |
| Plurals with `one` and `other`, for one number in a text, which comes first | `<plurals>` |

Not used: a text for zero, texts by device, several plurals in one text.

### Messages of the server

The server only knows English. Its refusals have a code (`ErrorCode`), and the app has its own text for each. The check finds codes without one. The few that say nothing useful without the details of the server, such as `invalid_request`, are shown as "This was refused: …" with its English message.

The web interface, including the page for signing in, stays English. A translation would need the texts of its templates in a catalog for Python, the language from the `Accept-Language` header, and texts by code for its errors. The names of the first locations (Pantry, Cellar, …) belong to the household and can be changed on the settings page.

### German terms

Short and plain like the English texts, and "du". ß is used, as in Germany. Terms marked as decided were chosen by the owner, as were the names of the package shapes.

| English | German | Note |
|---|---|---|
| Parent product | Produkttyp | "Neuer Produkttyp". Decided |
| (Child) product | Produkt | |
| Part of … | Gehört zu … | |
| Item | Artikel | |
| Piece (in a package) | Stück | Also as the unit of a minimum |
| What is left (in a package) | Restmenge | "noch 4 von 6 Stück" |
| Opened | Angebrochen | |
| Stock | Vorrat | Not "Bestand", which sounds like a warehouse. Decided |
| At home | Zu Hause | |
| Put in | Einräumen | |
| Take out, use | Entnehmen | One word for both. Decided |
| Discard (stock) | Wegwerfen | Decided |
| Discard (a scan) | Verwerfen | Nothing is thrown away here. Decided |
| Delete (for good) | Löschen | Only for products and parent products, which are gone afterwards |
| Move | Verschieben | |
| Correct | Korrigieren | |
| Location | Ort | |
| Expiry date | Ablaufdatum | In sentences "haltbar bis" |
| Minimum, keep 4 | Mindestmenge, mindestens 4 | |
| Low | Knapp | |
| Inbox, sort out | Eingang, zuordnen | |
| Merge | Zusammenführen | |
| Undo | Rückgängig | |
| History | Verlauf | |
| Shape | Form | |

## Next steps

### In progress

- **Several households on a public server**, with passkeys and invites: `plans/households.md`.
- **Weights, pieces and adding without a barcode**, on the server and in the iPhone app.
- **Taking out a part** is built on the server, on the web and in the iPhone app, and has to be tried in daily use.
- **Reading the labels of weighed food** in the iPhone app is built, and has to be tried in shops.
- **Reading expiry dates in the browser** is built, and has to be tried on a phone. See "Expiry dates" under "Web interface".
- **The list of all products, and deleting**: the server and the iPhone app are done, the Android app is missing.
- **Changing locations in the Android app**, for everyone as on the iPhone: a page in the settings to add, rename and delete them.
- **Working without a connection in the Android app**, with the rules and syncing as on the iPhone. See "Connection".
- **Scanning in the Android app**, with sorting out unknown products and reading expiry dates. The swipes to discard, changing the expiry date, moving a product to another parent product, the explanation of parent products, the values of Open Food Facts below edited fields, the menu under "Use soon", the shared fields for editing, adding without a barcode, weights and pieces, taking out a part, reading labels, the list of all products, deleting, choosing the colour of a package, photos of unknown products and adding products to Open Food Facts are also only in the iPhone app so far. Without the new values in its models, `set_weight`, `set_left` and `pieces`, it cannot read a history or stock that has them. On hold by the owner.
- **Product files** made from Open Food Facts every night: built for the server and the iPhone app, and published since 26 December 2026. They have to be tried on a real iPhone. See `plans/product-data.md`.

### Requested

- **Putting in shopping from a receipt**, on the iPhone first: see "Receipts".
- **Using the app without a server**: works in the iPhone app, and it can be connected to a server later, also to a household that has something in it already. Going back to the iPhone alone, with the data, is put off.
- **Export and import**: done on the web. In the iPhone app it is missing, see "Export and import".

### Put off

By the owner on 22 December 2026, in no particular order:

- **Deployment** to the home server. Until then the server runs on a Mac, reachable over Tailscale.
- **Suggesting the parent product** from the photo of a product that the lookup does not find.
- **Package colours from the product picture.** The drawings use fixed colours.

### Other ideas

Described above or worth doing, but not built:

- The Android app and the web interface in German.
- Offering to rename a parent when a second product joins it.
- Trying the app with VoiceOver and with Reduce Motion.
