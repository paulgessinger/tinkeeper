# Product files

Every night, a workflow of this repository makes files with the food products of Open Food Facts and publishes them on ghcr.io. The servers fill their copy from them, and the iPhone app can keep the products of some countries. This is their format. Why it is like this is in `../docs/plans/product-data.md`.

`server/importer` writes the files (`tinkeeper-offpublish`) and reads them for the server (`tinkeeper-offimport`). `ProductFile.swift` and `PublishedProducts.swift` read them in the iPhone app.

## Where they are

`ghcr.io/paulgessinger/tinkeeper/products`, with one tag for each area:

| Tag | Products |
|---|---|
| `world-v1` | All |
| `de-v1`, `at-v1`, `ch-v1`, `fr-v1` | Those that Open Food Facts has marked as sold in that country |

A registry for containers can store any files. Reading them needs the usual steps of such a registry, and no account:

1. `GET /token?scope=repository:paulgessinger/tinkeeper/products:pull&service=ghcr.io` gives a token.
2. `GET /v2/paulgessinger/tinkeeper/products/manifests/de-v1`, with the token and `Accept: application/vnd.oci.image.manifest.v1+json`, gives the list of files.
3. `GET /v2/paulgessinger/tinkeeper/products/blobs/sha256:…` leads to a file. It redirects to another host, which must not get the token.

## The list

An OCI image manifest. Its `layers` are the files; `config` is empty.

- Only layers with the media type `application/vnd.tinkeeper.products.v1.jsonl+xz` are described here. **Ignore all others**, there may be some later.
- A **version** is a whole number that only goes up: the time when it was made, in seconds since 1970.
- `io.github.paulgessinger.tinkeeper.to` on a layer is the version that you have after reading it.
- `io.github.paulgessinger.tinkeeper.from` makes it a **difference**: it has the products that changed between `from` and `to`. The one layer without it is the **base**, with all products.

Each difference begins where the one before ends. The first begins at the base or earlier, so that those who have an older version do not need a new base.

On the list itself, also starting with `io.github.paulgessinger.tinkeeper.`:

| Annotation | Meaning |
|---|---|
| `covered` | All changes of Open Food Facts up to this time are in it |
| `complete` | When all products were last read, not only the changes |
| `contents` | Only for the program that writes the files: goes up when it makes something else of the same product |

## Updating

With the version `v` that you have:

1. If `v` is the newest version, there is nothing to do.
2. If `v` is not newer than that and the first difference does not begin after `v`, read all differences with `to` greater than `v`, in order.
3. Otherwise remove everything, and read the base and all differences with `to` greater than that of the base.

A difference may begin before `v`. That is fine, as it has each product as it is at the end, not what changed in it.

Check the SHA-256 of a file before using it, and store its products together with the new version in one transaction.

## The files

Lines of JSON in UTF-8, one for each product, sorted by barcode and compressed with xz. Unpacking needs up to 8 MB for the window.

    {"code":"4001234567895","lang":"de","product_name":"Gehackte Tomaten","brands":"Beispiel","quantity":"400 g","product_quantity":400,"product_quantity_unit":"g","categories_tags":["en:canned-foods","en:canned-tomatoes"],"packagings":[{"shape":"en:can","material":"en:steel"}],"front":"de.7","product_name_fr":"Tomates concassées"}
    {"code":"4001234567901","deleted":true}

The names and values are those of Open Food Facts, except for `code`, `deleted` and `front`. **What is not known is left out**, so a missing field never means "no" or "none".

| Field | Meaning |
|---|---|
| `code` | The barcode, written as `barcodes.py` and the rules do it |
| `deleted` | Only in differences: the product is not in this area any more. There are no other fields then |
| `lang` | Main language of the package |
| `product_name` | Name in that language |
| `product_name_<language>` | Names in other languages, if they differ from the main one |
| `brands`, `quantity` | As text |
| `product_quantity`, `product_quantity_unit` | The size as a number, and its unit |
| `categories_tags`, `packaging_tags` | Lists of tags |
| `packagings` | Parts of the package, each with `shape` and perhaps `material` |
| `front` | Language and revision of the front picture. With the barcode, this gives its address |

## Changing it

- **More fields** can be added to the lines at any time. Readers ignore fields that they do not know. Raise `CONTENTS` in `tinkeeper-offpublish.rs`: everybody then loads a new base once.
- **More data that not everybody needs**, such as nutrition, gets files with a media type of its own in the same list. Older versions ignore them.
- **A change that older versions cannot read** needs new tags, `world-v2` and so on. Keep publishing the old ones until nobody needs them.

## Licence

The files are a part of the database of [Open Food Facts](https://openfoodfacts.org), changed as described above and republished by this project. They are available under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/), their contents under the [Database Contents License](https://opendatacommons.org/licenses/dbcl/1-0/). Whoever passes them on has to say so, too. The list of each area has the notice in its annotations, as there is no place for it in the files.
