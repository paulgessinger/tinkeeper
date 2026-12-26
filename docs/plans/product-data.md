# Plan: product files made from Open Food Facts

Status: built on 25 December 2026, for the server and the iPhone app. **Nothing is published yet**, see "The first publication". The owner decided what is listed under "Decided"; everything else is proposed. The format is described in `../../api/products.md`.

## Why

- **The CSV export lacks things.** It has the English name instead of the one on the package for most products, so the server had to ask the API again for each of them, 15 times a minute at most. The complete export has the names in all languages, but is a download of 14 GB.
- **Every server did the same work**: 1.6 GB at first, and again after each change of the copy's tables.
- **An iPhone without a server** could only ask the API, one product at a time, and Open Food Facts saw everything that it scanned.

So one job reads the complete export, keeps what Tinkeeper needs, and publishes that. It is small enough for a phone.

## Decided

By the owner on 25 December 2026:

- **One source for each product.** If there are other databases some day, the first one that knows a barcode is used for all of its fields. They are not merged field by field. What a household has edited itself still goes on top, for each field.
- **Registration stays closed.** People join by invite, also when they get a household of their own.
- **"Add to Open Food Facts" stays.** It is offered when Open Food Facts does not have the barcode. Values of another database are never shown there, as their licence may not allow passing them on.
- **Published every night by GitHub Actions to ghcr.io.** If GitHub switches the schedule off, a cron job elsewhere can start it.
- **Short failures are fine**, because servers and phones still ask Open Food Facts for what they do not find.
- **More can be added later**, such as nutrition, so the format has to allow it.

## How it works

    Open Food Facts ── every night: the changes ───────┐
                    └─ every 30 days: all, 14 GB ──── tinkeeper-offpublish ── ghcr.io
                                                                                │
                      ┌── world: servers, every day (tinkeeper-offimport) ──────┤
                      └── one country: iPhone without a server, about weekly ───┘

**Making the files** (`tinkeeper-offpublish`, `.github/workflows/products.yml`): it loads what was published last, adds the changes of Open Food Facts, and compares. All products are read once in 30 days, because the daily changes do not say what was deleted, or earlier if Open Food Facts no longer has all changes since the last time. If fewer than 90% of the products are left then, it stops: the export is probably broken.

**Only differences are loaded.** One list names a base with all products and the differences after it. Each difference has the products that changed, complete, as they are at its end. So reading one twice does no harm, and no order can go wrong within a file.

- Daily differences stay for 14 days, then seven of them become one. After 90 days they go, and whoever was away for longer loads the base.
- That makes at most about 35 files. Registries accept lists of up to 4 MB, and one file takes about 300 bytes there. The well-known limit of 127 layers is one of Docker's file system and does not apply, as nobody runs this as a container.
- When all products are read, there is a new base **and** a difference to it. Nobody has to load the new base who was up to date.

**On the server**, the importer tries the product files first. If they are more than three days old, it goes on with the changes of Open Food Facts itself. If they cannot be loaded at all, it waits for five attempts, about five hours, before it reads the export of 14 GB instead: that is not worth it for a short failure. With the names in their own language in the copy, the server no longer asks the API for them.

**On the iPhone, without a server**, "Products on this iPhone" in the settings has a switch for each country. The one of the phone's region is on at first. The files are loaded over Wi-Fi only, looked at about once a week, and not part of the backup. A barcode is looked up there first, and only what is not found is asked for. With a server, the phone asks the server as before.

## What is in the files

What the app shows, or works out something from: names in all languages, brand, size, categories, package and front picture. The picture is only its language and revision, as its address follows from that and the barcode.

Left out: ingredients, allergens, nutrition, Nutri-Score, NOVA group, labels and additives. The old copy had some of them, and nothing used them. If allergens are added, a missing value must never be shown as "contains none".

**Adding something later**:

| | What happens |
|---|---|
| A small field for everybody | It is added to the lines. Everybody loads a new base once |
| Something large that only some need, such as nutrition | Files of another kind in the same list. Older versions ignore them |
| A change that older versions cannot read | New tags, `world-v2`. The old ones are published as well for a while |

## Why JSON lines and xz

- **Not Parquet**: it is made for reading single columns of a large file. We read every row once, into SQLite. It would need a large library on the phone, and has no differences.
- **Not a finished SQLite file**: it is larger, fixes the tables of server and app to each other, and would not help with differences.
- **Not zstd, but xz**: iOS cannot unpack zstd without a library of its own, but can unpack xz. It is also a little smaller. zstd unpacks about eight times as fast, but that is 0.03 s against 0.27 s, in an import that takes seconds.

Measured with the 419,323 products of Germany, 76.4 MB of JSON lines, on one core of a Mac (arm64):

| | Size | Time to pack |
|---|---|---|
| gzip 9 | 12.21 MB | not measured |
| zstd 3 (its default) | 12.31 MB | 0.16 s |
| zstd 9 | 9.70 MB | 0.57 s |
| zstd 15 | 8.85 MB | 6.6 s |
| zstd 19 | 7.89 MB | 26 s |
| zstd 22 | 7.87 MB | 31 s |
| xz 9 | 7.98 MB | not measured |
| **xz 9e**, chosen | 7.51 MB | 23 s |

All with a window of 8 MB, which is what unpacking needs of memory. With 128 MB, zstd 19 only gets to 7.72 MB. A high level costs time once a night, and saves about a third for everybody who loads the base. For a difference of one day it makes almost none: 14 to 17 kB for Germany.

## Measurements

On 24 and 25 December 2026, on a Mac (arm64).

| | Measured |
|---|---|
| File for the world, 4,441,198 products | 71.5 MB |
| File for Germany | 7.8 MB |
| First import on a server, in Docker with 512 MB, registry on the same machine | 24 s, 17 MB of memory. Before, with the CSV export: 39 to 47 s, 11 MB |
| The copy | 0.83 GB. Before: 1.96 GB |
| Update with nothing new | 0.2 s |
| Germany on an iPhone, in the simulator, debug build | 7 s, 47 MB on the phone |
| `tinkeeper-offpublish` with the first 600 MB of the export and two daily changes | 18 s, 195 MB of memory |

The two files above were made from the server's old copy: only products with a name, and with one name each. **The real ones will be larger**, as they also have the names in other languages and the products without a name, about 8% more. The first 120,361 lines of the real export gave a file of 2.4 MB, 20 bytes for each product instead of 16. If the rest is like that, the file for the world has about 95 MB.

**Estimated, not measured**: reading all products takes about 7 minutes of computing plus the download of 14.3 GB. GitHub ends a job after 6 hours, ours ends after 5½, which is enough from 0.8 MB/s on.

## The first publication

1. On GitHub, start "Product files" by hand with "Ignore what is published". Without that it fails, because ghcr.io does not say whether a package is missing or private.
2. The package is private at first. Make it public in its settings on GitHub. Until then, no server or phone can read it, and servers go on with the export of 14 GB after five attempts.
3. Release servers and apps that use it only after that.

The schedule begins as soon as the workflow is on `main`. Until step 1 is done, it fails every night.

## What can go wrong

- **GitHub switches the schedule off** after 60 days without a commit in a public repository. Starting it by hand always works, also from a cron job: `gh workflow run products.yml`.
- **ghcr.io is free for public packages.** GitHub has promised to announce a change of that at least a month before. The address is in two places, `lib.rs` and `ProductFiles.swift`. An app that is not updated then asks Open Food Facts for each product, as today.
- **A bad export**: see the 90% above. Smaller mistakes are corrected with the next complete run.

## Not tried yet

- The workflow on GitHub, and reading the complete export of 14 GB.
- Loading from ghcr.io itself. The steps were tried with a local registry, and the redirect with another public package there.
- A real iPhone.

## Put off

- **Android**, together with its mode without a server.
- **More countries** than the four. Each is one line in `tinkeeper-offpublish.rs` and one in `ProductFiles.swift`.
- **Refreshing products that a household on the phone already has** when the files change. They are asked for again after 30 days, as before.
- **Old lists on ghcr.io.** Each night leaves one behind without a tag, together with its files. They cost nothing, and could be removed by the workflow some day.
- **Nutrition**, and other databases.
