# Plan: using the app without a server, and syncing

Status: proposed on 24 December 2026. The rules and the format of the commands are built (`../../rules/README.md`, `../../api/commands.md`), and the server uses them (step 1). The iPhone app uses them without a server (step 2) and with one, which can also be connected later (step 4). Only Android is missing (step 5). The owner asked for a mode without a server, with SQLite on the phone, and for a way to sync several phones that are used at the same time. Android gets it too. Everything else here is a suggestion, unless it says who decided it. `../design.md` wins until this is confirmed.

## Goal

- Install the app and start, without a server or an account.
- Connect a server later and keep what is there.
- With a server, make all changes without a connection, not only scans.
- One way of working for all of this, not one for each case.

## The idea

The app always works on its own database. A server is something that this database syncs with. **An app without a server is an app that has never been online**: every change goes into the database and into a queue, and the queue is just never sent.

    Views ── TinkeeperAPI ── LocalAPI ── SQLite (GRDB)
                                │          │ queue of commands   ▲ changed rows
                                │          ▼                     │
                              rules      POST /api/v1/sync ── server ── the same rules
                              (Rust)                                    (Rust)

The views already get everything from the `TinkeeperAPI` protocol, so a `LocalAPI` that answers from the database can take the place of `ServerAPI`, and most pages stay as they are.

The server stays in charge. It decides the order of all changes and whether a late one is still possible. No CRDTs and no syncing between phones: there is always one server, and changes of stock are relative already.

## On the phone

Three things in one SQLite file:

| | Content | Without a server |
|---|---|---|
| Confirmed | The rows as the server last sent them. Nothing else writes here | Empty |
| Queue | Commands that the server has not answered, in order, each with its id and time | All commands since the start |
| Shown | What the pages read | Changed directly by each command |

After each sync, in one transaction: write the new confirmed rows, remove the answered commands, make the shown tables a copy of the confirmed ones, and run the rest of the queue on them again. Copying everything sounds wasteful but is simple and cannot drift. Measured with SQLite on a Mac: about 10 ms for 300 parent products, 600 products and 5,000 lots, about 30 ms with 10,000 events as well. It has to be measured again on a phone. In the simulator, with 300 products, 4,800 lots and as many events: 18 ms to open it, 4 ms for each change, 140 ms for the list of all products.

`OfflineCopy` goes away. So does `ScanStore`, as scans are commands like all other changes. `PackagePhotos` stays as it is: the photos of unknown products never leave the phone, so they are not part of syncing.

## The rules in Rust

Without a server, the phone has to do what `stock.py` and `products.py` do (about 1,700 lines with their queries). With Android the rules would exist three times. So the rules, and only the rules, become a Rust library in `rules/`, for the server and both apps. This changes the decided point "the apps share data, not code".

It has no database, no network and no clock. Rows and a command go in, changed rows or a refusal come out:

| In Rust | Native on each platform |
|---|---|
| What a command does and when it is refused: lots, undo, deleting, merging | The database: SQLAlchemy and Alembic on the server, GRDB on the iPhone, Room on Android |
| Running the queue again on the confirmed rows | Finding the rows, writing the changed ones, transactions |
| Totals, minimums, what is missing, "use soon": from rows to the JSON of the API | Sending and receiving, signing in, asking Open Food Facts |
| Matching when two households are merged | Views, camera, texts |
| Barcodes, and converting Open Food Facts records | |

- **On the phone**, the household is small enough to be kept in memory by the rules. The app loads it when it starts and saves the rows that each command changes. The tables only need an id, the kind and the row as JSON, so there is little to keep the same on both apps.
- **On the server**, the household stays in memory too, together with its number (see "Syncing"). Each transaction starts by raising that number, which keeps two commands of a household apart, in place of the conditions in the statements of today. If the number is not the one in memory, the rows are loaded again. Of the history, only the events that a command is about are read: `household.rs` says which. How long this takes is below.
- The household guard, the schema, the migrations and the way to PostgreSQL stay as they are.
- `Models.swift`, `Models.kt` and `models.py` stay too, as the JSON is the same.
- **Which colours a shape has** is needed by the rules, because a chosen `look` is dropped when the shape does not have it. `just drawings` writes a short list of the names to `rules/src/drawings.rs`, without the drawings.

Measured on 24 December 2026 on a Mac (arm64), with 300 parent products, 600 products, 5,000 lots, of which 1,000 are not empty, and 10,000 events. Medians, without HTTP:

| | Queries and rules in Python | Rules in Rust |
|---|---|---|
| Loading the household, after a start or a change by another process | – | 60 ms |
| The stock | 40 ms | 2.3 ms |
| All products | 37 ms | 10 ms |
| The page of a parent product | 2.6 ms | 4.3 ms |
| Searching | 47 ms | 1.4 ms |
| Taking one out | 4.1 ms | 5.3 ms |
| Memory of the server in Docker, after 100 requests, 8 at a time | 180 MB | 195 MB |
| Docker image, compressed | 75.4 MB | 76.5 MB |

Each further household of this size takes about 2 MB while it is in memory, and at most 20 are. Real ones are much smaller. The image has not been built for x86.

*Not chosen:*

- *The database and syncing in Rust as well.* There would be even less to write for each platform, but the server would have to be split into two databases, PostgreSQL would be out, and SQLite would have to be built for every target.
- *The rules in Python, Swift and Kotlin* with shared test cases. The simplest to build, but every change of a rule would have to be made and debugged three times.

### What it takes to build

Tried on 24 December 2026 with a small library of two commands, and UniFFI 0.33 for the bindings. It also contained SQLite (rusqlite 0.44), which the rules do not need. Without it, the sizes should be much smaller, and the browser should not need Clang; this was not tried:

| | Result | What it needs |
|---|---|---|
| iPhone | Built for the device and the simulator and linked in Swift 6 mode. The same Swift code was run on the Mac. About 2 MB in the app | Rust from rustup, as the one from Homebrew has no iPhone targets. A `just` recipe that makes an XCFramework before the project is generated. The generated Swift does not compile in the app itself, where everything is `MainActor`, but does as a module of its own |
| Server | Works from Python, 20 µs for a command in memory | One more step in the Docker image, which has a Rust stage already |
| Browser | Built and run in Node, 700 kB compressed | A thin wrapper with `wasm-bindgen`, and Clang from LLVM. Keeping data in the browser was not tried. The web pages are forms from the server and do not need any of this now |
| Android | Kotlin was generated, but **nothing was built**, as there is no Android SDK on that Mac | The NDK, `cargo-ndk`, a Gradle task, and the JNA library |

A clean build took about 40 seconds for each iPhone target. Somebody who only changes views does not have to build the rules again.

## Commands

A command is one change that somebody made: the events of today, and also creating, editing, deleting and merging, adding and removing a barcode, and the inbox. `../../api/commands.md` has the format. Compared to today's requests:

- **Every command has an id.** Today only events and new things do. Without one, an edit sent twice could overwrite what somebody else changed in between.
- **Edits contain only the fields that were changed.** `ParentUpdate` sends all of them, so changing the minimum would undo somebody else's new name.
- **A lot is named by product, location, expiry date and weight**, which is what makes it unique, and not by its id. Today the server picks that id at random, so a phone without a connection cannot know it.
- **They say when they were made.** The server stores this next to the time of arrival, but never later than that. The history shows and sorts by it.
- **They say what the phone knew**: the number of the household when the command was made (`seen`). With it and the id of the phone, the server can tell whether somebody took an item from the pantry although they knew that it was in the cellar, or because they did not know.
- **"Add" has room for receipts**: a price for one item with its currency, and the line of the receipt. They belong to the event, because purchases at different prices can end up in one lot.
- **One form can be several commands**, such as a new parent product, a new product and putting two in. On the server they are done in one transaction, or none of them. Phones send them one by one.

A phone can hold commands for years before it connects a server. From the first release on, the server has to understand every command that any version of the app has written.

## Syncing

One request does both directions: `POST /api/v1/sync` with the last known position and the next commands. The answer has a result for each command, the rows that changed since that position, and the new position.

- **Position**: each household has a number that goes up with every transaction that changes something. Every changed row gets it. "What changed since 812" is then one query per table. Raising the number is the first statement of the transaction, so it also puts the changes of a household in order with PostgreSQL.
- **Rows, not derived values**: locations, parent products, products (with barcodes and local edits), the Open Food Facts records of the barcodes in the products and the inbox, lots, events, inbox, and names of members. The phone works out totals and minimums itself.
- **What is gone is sent too**: a row says that it was deleted. Merged parent products and deleted locations leave a line in `gone`, see "Data model".
- **Sending again**: the server remembers the ids and results of all commands, also of those it refused. If an answer is lost, the phone sends the same again and gets the same results. Web forms are different: a refusal is shown at once and not stored, so that the corrected form can use the same ids.
- **Each command is a transaction of its own**, in order. One that is refused does not stop the others. One that the server does not *understand*, down to a single field, does: the app keeps the queue and says that the server needs an update.
- **Large amounts** come in parts, because a request may have 32 kB. The shown tables only change after the last part, so nobody sees half of it. Rows are sent in the order in which they changed last, at most 1,000 at a time. What changes meanwhile comes at the end, so after the last part the phone has everything as it is at that moment.
- **Limits**: 100 commands in a request. After 5 seconds the server answers what it has done, and the phone sends the rest again. One phone can only have one request at a time.
- **A restored backup**: the position also contains the id of the last change. If the server does not know that one, the phone loads everything again.
- **When**: after each change, when the app is opened, when the connection is back, by pulling down, and every 30 seconds while the app is in front.

Measured in Docker on the Mac, over HTTP on the same machine, with the household from above (300 parent products, 600 products, 5,000 lots, 10,000 events):

| | |
|---|---|
| Everything | 16 parts, 5.7 MB, 0.6 s together, the slowest part 90 ms |
| Nothing new | 2.4 ms |
| One command | 10 ms |
| 100 commands | 0.4 s |
| 2,000 commands | 11 s. Another phone that synced meanwhile mostly waited 0.1 s, at most 3.2 s |
| Memory | 95 MB after the start, at most 184 MB, also with two phones loading everything and 6 asking for the stock at once |

This also solves most of "API versions" in the design. A new type of event does not break an older app: the lots still arrive with the right counts, and only the line in the history cannot be described.

### Data model

What is stored about food stays as it is: parent products, products, lots, events with their changes, the inbox. All ids are made by the phone already, except those of lots. What is new on the server:

| | Change | Why |
|---|---|---|
| `households` | `change`, the number that goes up | The position for syncing |
| `locations`, `parents`, `products`, `lots`, `events`, `inbox`, `users` | `changed`, the number when the row last changed, with an index by household | "What changed since 812" |
| `products` | Also gets a new number when its barcodes or local edits change | They are sent as one row |
| Open Food Facts records | A new one changes the number of the products and inbox items with the barcode | They are rows of their own, as the inbox needs them too |
| `commands`, new | Id, user, content, result, when made and when arrived | Sending any command again. Takes over `request` from `events`, whose ids are those of their commands |
| `positions`, new | A random id for each number | To notice that a backup was restored |
| `gone`, new | Kind, id, and optionally what it became | Duplicates and merged parent products became another one, deleted locations nothing. Deleted products keep `deleted_at` as today |
| `lots` | The id is computed from product, location, date and weight | All phones and the server get the same id for the same lot, also without a connection. None of the four ever changes in a lot |
| `events` | `made_at` next to `created_at`. The history is sorted and paged by it | Changes can arrive days later |
| `events` | `device_id` | To tell what a phone knew |
| `events` | `short`: how many of the items were gone already | An event without any changes is not shown in the history |
| `events` | `price`, `currency`, `receipt_line_id` | Receipts |

- **Everything that writes has to raise the number**: also the web pages, the settings and the refresh of Open Food Facts records. A write that forgets it never reaches the phones, and the server goes on with the old rows in memory. The household guard finds those in the tests.
- **No versions for single fields**: the last edit to arrive wins, so the order of arrival is enough.
- Names and barcodes stay unique in the database, and counts cannot become negative. A phone may believe otherwise for a while, the server never does.
- **On the phone**: the confirmed rows, the shown rows, the queue, the refused changes and the position. Rows are stored as JSON.

Done, in migrations 5, 7 and 8. Three things are different from the first plan:

- **Open Food Facts records** have no `changed` of their own. When one changes, the products and inbox items with its barcode get the new number, and a phone gets the records of all barcodes in the rows that it gets. Otherwise there would be one more table that has to follow every change of a barcode.
- **`positions`** is new: a random id for each number of a household. Only with it can the server tell that a phone has number 812 from a database that was replaced by a backup since.
- **`device_id`** is the id of the app session, not one that the phone makes up.

### Changes that overlap

The owner decided on 24 December 2026: what can be resolved without asking is, and only the rest is listed. `rules/tests/late.rs` has a test for each of these.

| Two phones | Result |
|---|---|
| Both put something in | Both count |
| Both take something out, and there is enough | Both count |
| Both take the last one | Both are done, and none is left |
| Both take the last one of a lot, but there are others of the product | The second is listed: it may have been one of the others |
| Both take a part of the same item, such as eggs out of a box | Both count. If it was one of several full boxes, two are open then, with as many eggs as there should be |
| One undoes a move or taking a part, the other takes some of the same item | Both are done. What is taken comes out of the item as it is since then |
| Both take more out of the only item than is in it | Both are done, and none is left. The event says how much there was |
| The same, but there are others of the product | The second is listed: it may have been out of another one |
| One takes the only item, the other a part of it | Both are done, and none is left |
| One moves an item or changes its date, the other takes it out or moves it | It is followed to where it is now, if it went to one place only. Otherwise listed |
| One moves an item, the other corrects the number in the old place | Not followed. It is missing there because it was moved |
| Both change different fields of a product | Both count |
| Both change the same field | The one that arrives last wins |
| One changes the shape of a product, the other chooses its colour (`look`) | Both count if the shape has that colour. If not, the shape stays and the colour is automatic again, as today |
| Both create a product with the same barcode | The second becomes the first. What was put into it counts |
| Both create a parent product or location with the same name | The same |
| One deletes a location, the other renames or deletes it | It is gone |
| One deletes a location, the other puts something in there | Listed |
| Each deletes one of the last two locations | The second is listed, as one has to stay |
| One merges a parent product, the other changes it or puts something in | Stock goes to the other parent product. Edits of the one that is gone are dropped |
| One deletes a product, the other puts one in | Listed |
| One deletes a product, the other takes one out | Done, and none is left. It could only be deleted because there was none |
| One deletes a product, the other changes its name | Dropped |
| One puts something in, the other deletes the product, its parent product or the location | It stays |
| Both undo the same change | The second undo does nothing |
| One undoes what they put in, the other has taken some of it | As when taking out |
| Both sort out the same scan | It is put in once. Listed if they chose different products |
| One sorts out a scan, the other changes how many items its barcode stands for | As many are put in as the phone showed. The new number counts for later scans |
| One gives a name or barcode that somebody else has used meanwhile for something else | Listed |

**One thing becomes another.** The server stores that the id X now stands for Y, sends this to the phones, and both use it for all later commands. For X, only changes of stock count, and barcodes that nobody had. Editing or deleting it does nothing, so that an old "delete" of mine never removes something of the others.

**Listed changes** were refused as a whole, so nothing of them was done. The home screen says "1 change did not work", and the list has for each one what happened, "Forget it", and "Choose another one" (the usual question which item to take). A product that was deleted meanwhile can go to the inbox if it has a barcode.

**On the web, and when a phone is online with today's routes**, nothing is resolved like this. Somebody is waiting for the answer, so they are told at once, as today.

Not nice, but harmless: whoever scans a new product and creates a parent product for it, while somebody else does the same with another name, leaves an empty parent product behind.

## Connecting a server

Signing in stays as it is. Then:

- **The locations are matched first**, always, because only the person knows which of them are the same:
  - By name, ignoring case. The app shows the list, to correct it ("Vorrat" is "Pantry").
  - Locations that hold nothing and are nowhere used in the queue are left out.
  - For one without a counterpart, the person picks one of the household's, or "Add …" with its name, which makes a new one there. Nothing is chosen beforehand, as "Vorrat" would otherwise be added next to "Pantry" too easily.
  - The new one is sent first, by itself, and everything else is prepared once the server has it. So the rest only ever refers to locations that are there. If the household has something in it already, this waits for the answer to the question below; until then the app works out what will happen as if the location was there.
- **The household on the server is empty**: the queue is sent, with the whole history. Before, the ids of the server's locations go into it, and `create_location`, `rename_location` and `delete_location` are taken out. The commands get their final form once and are saved before the first is sent, so that sending again finds the same content.
  - **Checked**: two locations of the phone can become the same one. Then a move between them is one to the same place, and two lots become one, whose count is the sum of both. Running the queue again therefore never gives other counts, and 20,000 random households did not either. The rules still compare the result with the phone, and if it ever differs, the present state is sent instead of the queue, as below, and the app says so.
- **It has something in it**, usually because somebody else has started: the app asks (decided by the owner), because it cannot know:
  - *Same food*: what the household knows already keeps its counts. Only products that it does not know are added, with what is there of them. Nothing known is counted twice.
  - *Other food*: the same, but the counts of products that both know are added up.

Uploading can stop and go on at any point. The person on the phone becomes the one who signed in.

### How it is done

- **Two databases.** `household/household.sqlite` stays as it is and in use. The new one, `local/…/household.sqlite`, is that of any phone with a server. The old one keeps where it is going and the commands in their final form (`connection`, `prepared`). They go into the queue of the new one, which sends them like all others.
- **What decides how to go on** is the server: before anything is sent, the phone loads what is there. If some of its own things are there, it goes on. If the household is empty, it starts, and the locations are matched again. Otherwise it asks, see below. So it does not matter whether an answer was lost, the app was ended, or somebody else of the same household has signed in meanwhile. Commands that arrive twice count once.
- **A location that was added** counts for nothing in this: a household with nothing but locations is empty. If the answer is lost, trying again sends the same id. After a restart the location is found by its name. If somebody else has added one with that name, the server takes both as the same. After "Do not connect" it stays on the server, if it had arrived.
- **What is changed on the phone meanwhile** is prepared in addition, and may need another location matched.
- **When the old household is deleted**: once the server has answered every command and really has everything (see below), and nothing was added since, the old database gets a mark (`finished_at`). This is the moment that decides. From then on it is not used any more, then the app switches to the server, keeps the session, and deletes the folder. If the app ends in between, the next launch does the rest. Without the mark, nothing deletes it, apart from "Delete all data…". There is no way back: the server has the same, with the history.
- **The session** is kept apart from the usual one until then, so the app always starts with the old household before the mark.
- **Names and pictures**: the server looks up the barcodes before it gets the commands. What it cannot say then, the phone sends as edits (name, brand, size, shape), so other phones see it too. Pictures cannot be edited. This phone keeps showing its own until the server has them, which looks each one up when a phone asks for the picture. Other phones see the drawing until then.
- **Whether the server has everything** is checked right before the mark. It must have refused none of the commands. And it must have as many of each product as the phone. Products whose stock somebody else has changed there are left out of that, as nobody can tell which part of a difference was a mistake; the refusals still count for them. If something is missing, the page lists it, also after a restart, and only somebody who has seen this list can finish without it. If more is missing by then, it asks again.
- **A matched location that is deleted** during a pause, which the server allows while nothing refers to it, is matched again. Everything is then prepared again for the new one. Commands that the server has answered keep their ids and are not sent again. If an answer was lost, some can be sent with another location under an id that the server knows. It refuses those, and the page lists them.
- **If the server has refused everything**, for example because the only location was deleted at the last moment, it is still empty, and the phone starts again. The server never forgets a refusal, so the commands get other ids for that (`renaming`), but only once none of the old ones can be on its way.

### Merging into a household with stock

Built, in `rules/src/merge.rs` and `Merging.swift`. **Only what is there now is sent, not the queue**: parent products, products, one "add" for each lot, and barcodes that are not sorted out. Sending years of changes into another household is what would get complicated: old names, things that were renamed, merged or deleted since, moves between two places that are one place there. The history from before therefore does not come along, and the app says so.

| | Matched by | If both have it |
|---|---|---|
| Location | As above | One location |
| Parent product | Name, ignoring case | The household's name, minimum and settings stay |
| Product with a barcode | Any of its barcodes | One product, under the household's parent product. Its local edits stay, and it gets the barcodes that nobody has |
| Product without a barcode | Its name, under the same parent product, unless both have a brand and it is another one | One product |
| Lot | Location, date and weight | One lot |
| Barcode that is not sorted out | Its code, only with "same food" | It is not sent, as somebody has scanned it there or knows the product |

- If the barcodes of one product belong to two products of the household, the first barcode decides.
- A parent product whose products are all known, under another name, is not created. It would be empty, and its minimum would say that something is missing.
- **What is not found**: "Pasta" and "Nudeln", or homemade jam under two names, become two. With "Same food", their items are then counted twice. The page shows them as new before anything is sent. Parent products can be merged afterwards. Two products cannot, which may be worth adding.

**What is missing is worked out, not remembered.** `merge` compares both households and adds up the events on the server that came from this phone (`prepared_ever` has the ids of all commands it ever made for a server). What is to come from the phone, less what has come, is what it sends. That one comparison answers everything:

- **Interrupted**: commands get their ids once and are saved before the first is sent. They are all sent again until each has an answer. Only then is it compared again.
- **Changed on the phone while it is going on**: this is allowed, and counts. How many there are is sent as the difference. For what came from the phone, names, minimums, barcodes and deletions follow too, and win over changes that others have made to the same field meanwhile. What only the server has stays. For products that the household knew before, "same food" goes on to mean that its numbers are right, so taking one out on the phone changes nothing there.
- **"Do not connect", and again later**: its own products are found by their ids. With the other answer, what was added is taken out again, or the other way round. Without an overlap that came from others, there is nothing to ask.
- **When the old household is deleted**: once comparing finds nothing that is missing, instead of comparing counts, which with "same food" differ on purpose. Refusals only matter if something is missing or a name could not be changed; others were made good by then. If something is still missing after three more tries, for example because somebody else was faster, the page lists it as in an empty household.
- **What nobody can know**: something of a product had arrived, and then both sides changed it. If one jar is gone here and one there, that can be the same jar or two. The number on the server stays, and the app lists the product, before sending if it knows then, otherwise at the end. The same goes for something that was deleted there after it had arrived: it does not come back.
- What the first comparison found to be the same stays so (`matches`), also if it gets another name on the phone. "Do not connect" forgets it, so that a wrong match can be corrected with another name.

**If only a part of the history was sent** before "Do not connect", and nobody else has used the household since, the rest follows with the history. Otherwise what is there now is merged.

**An imported household** (`has_history` is 0 in `household`) has no commands in its queue for what came from the file, only rows. When it connects to an empty household on a server, the app warns beforehand that the history on the phone (both imported and later changes) will not come along and will be deleted at the end, and after confirmation sends only what is there now, as when merging. Importing a file that only adds locations keeps `has_history` intact. Importing clears any stopped connection (`connection` and `prepared`, keeping `prepared_ever`) when `has_history` is cleared, and is refused while a connection is active.

**Left out**:

- **Going back**: keeping the old database for 30 days would need a page to look at it and a way to leave the server again. The added items are events and can be undone one by one.
- **Leaving out single products** before sending. They can be deleted afterwards.

Signing out deletes the data on the phone as today, after asking if there is something to send. Going back from a server to a phone alone, with the data, is put off.

## Without a server

- **Start**: "Start on this iPhone" and "Connect to a server" on the first page. Who was signed in before sees the page for signing in, with "Use without a server" below. The server can be connected later in the settings. "Delete all data…" there leads back to the first page.
- **Locations**: the app has a page to add, rename and delete them. The last one cannot be deleted. The page is the same with a server.
- **Product data**: the app can keep the products of some countries, see `product-data.md`. For all others, it asks Open Food Facts itself. Their limit of 15 products a minute then applies to each user, by their own documentation. What gets no answer goes to the inbox, as on the server. Answers are used for 30 days, "not found" for 7. The rules convert the records, for the server too. They ask for a name and contact address in the requests and for a short form about the use. The app sends its name, its version and a link to the project, see "What Open Food Facts is told about us" in the design document. **Open**: who fills in the form.
- **Privacy**: Open Food Facts then sees the address of the phone and what it scans, except for products that are found on the phone. GitHub sees the address of the phone and which countries it loads, but not what is scanned. The privacy details in the App Store and the settings have to say so.
- **Backup**: the database is the only copy, so it must be part of the iCloud backup. The settings say that the data is only on this phone. The pictures of products and photos of what is not sorted out are not part of it.
- **Receipts** are matched on the server only, so they are left out at first.
- **Several phones** need a server. Syncing through iCloud would work without one, but not with Android, and would be a second way to sync.

## App Store review

The guidelines ask to let people use an app without a login if accounts are not essential (5.1.1(v)). This mode does that, and a reviewer can try nearly everything.

It does not settle the server part. Guideline 2.1 wants a demo account and a running server for apps with a login. Ours has passkeys only, and a link that works once, for 7 days, which is not enough for several reviewers. Whether they insist on it when the app is usable without is not known.

Decided by the owner: submit without a demo server first, and only set one up if Apple refuses. It needs another way to sign in, which is planned in `demo-login.md`. That plan also covers what Apple may ask about deleting accounts.

## Steps

| Step | Result |
|---|---|
| 1. The rules and the data model | Commands and rules in Rust, and the server uses them, with the new tables and columns. Its tests pass, nothing visible changes |
| 2. The iPhone app without a server | GRDB, the rules in the app, `LocalAPI`, asking Open Food Facts, locations, first page. **Can go to App Review.** With a server, the app works as before |
| 3. Sync on the server | `POST /api/v1/sync`, and duplicates that become one |
| 4. The iPhone app with a server | Uses the same database, connects and uploads, lists refused changes. `OfflineCopy` goes away |
| 5. Android | The same with the same rules, when it is taken up again |

- Steps 1 and 2 are done. It was used by hand in the simulator only, not on an iPhone. The owner has seen the first page, the settings, "Delete all data…", "Use without a server" and the page for locations, and accepted them for now. They are not decided for good.
- Step 3 is done. `server/tests/test_sync.py` has the random phones with the real database and requests, and checks that whatever writes on the server reaches them.
- **Android is not tried**, only that Kotlin can be generated. Its SDK and NDK are not installed, to save space.
- Step 2 needs Rust from rustup, about 700 MB on disk. In the app, the rules take 1.5 MB.
- Step 2 already writes the queue, so whoever started then can connect a server now. That is why the format of the commands belongs to step 1.
- Step 4 was done in three parts. **The first is built**: syncing for somebody who signs in with nothing on the phone. Without the confirmed rows being copied, as planned above: the phone keeps them (`is_own` is 0) and the rows that came out of its queue over them. After each sync only the second kind is made again. **The second is built** too: connecting a household from the iPhone to an empty one on the server. **So is the third**: connecting to one that has something in it already. All of it was tried in the simulator only.
- In step 4, a phone removes its confirmed rows and starts from the beginning after an update of the app, because an older one leaves out what it does not know. It leaves events without changes out of the history, as the server does. While it is online it looks up new barcodes with `GET /barcodes/{code}`: syncing only brings what the server knows already.
- The other routes of the API stay for the web and Android.

## To try on a real iPhone

Nobody but the owner can do this. Everything below was only tried in the simulator, or by tests. Update the server first, then the app.

1. **Signing in with a passkey.** Install the app, choose "Connect to a server", and sign in with your passkey. The stock should be there after a few seconds.
2. **No connection.** Switch on airplane mode, or go to the cellar. Take something out, put something in, and scan a product that you have at home. The numbers should change at once, and a line on top should say that the changes are not sent yet. Go back upstairs: the line should disappear by itself, and the web page should show the same numbers. Do it once more, and close the app completely before you are back.
3. **Two phones at once.** Take a second iPhone, on which somebody else has signed in with an invite. Switch on airplane mode on both. Take one item of the same product out on each phone, then go back online on both. Both should have been counted, and the history should show both names.
4. **The same item, twice.** Put one of a product into the cellar and one into the kitchen. Offline again, take the one from the cellar out on both phones. The phone that is online last should say "1 change did not work", and let you choose the other one. Look whether you understand it without thinking about how it works.
5. **Starting without a server.** On an iPhone without Tinkeeper, choose "Start on this iPhone". Add a few products, some of which your household also has, and use one or two up.
6. **Connecting it.** In the settings, choose "Connect to a server" and sign in. Choose where the things belong. If a place is missing there, choose "Add …". Then the app asks whether it is the same food. Choose one answer and then the other, and look at what is shown below: are these the numbers that you expect? Then connect, and compare with the web page.
7. **An interruption.** If you do step 5 and 6 again, switch on airplane mode while it is sending, or close the app. Then go on with it from the first page. Nothing should be there twice.
8. **Large text.** If somebody in the household uses large text on their iPhone, let them do step 2.

If something is wrong, note the time and what the phone showed. Nothing has to be deleted: the history shows what has arrived.

## Decisions

By the owner on 24 December 2026:

- All changes work without a connection, not only scans.
- Only the rules are shared, as a Rust library. Databases, network and views stay native.
- The app asks before it adds to a household that has something in it.
- App Review is tried without a demo server first.
- A late change that is not possible any more is resolved without asking where that is clear. Only the rest is listed for the person who made it.
- Only administrators change locations, and only on the web. *Replaced the day after, see below.*

By the owner on 25 December 2026:

- Everyone in the household can add, rename and delete locations, in the app and on the web, like stock and products. The server takes these commands from phones like all others. When a phone connects to a household, the person can add what is missing there.
