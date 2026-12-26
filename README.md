# Tinkeeper

Know what food is at home. Tinkeeper is a self-hosted food inventory for a few households: an iPhone app for scanning barcodes, backed by a small server.

<img src="docs/mockups/1-home.png" width="300" alt="Mockup of the home screen: food that expires soon, and the stock drawn as packages on shelves">

*A mockup; the app may differ in details.*

- Put things in and take them out by scanning or tapping, with optional expiry dates
- Totals by what something is ("Canned tomatoes"), regardless of brand
- A history in which every change can be undone
- Product data from Open Food Facts, which can be corrected locally
- A web interface to look at the stock and edit it, which can also scan, and works like an app from the home screen of a phone
- An iPhone app that works without a connection, and also without a server. Such a household can be connected to one later
- Everything in a household can be exported as one JSON file, and imported into an empty one
- Several households on one server, which see nothing of each other
- Sign-in with passkeys, and accounts only through invite links

## Status

This is an early version, made for my own household. The apps have to be built from the source, and there is no published Docker image, only a Dockerfile. An Android app is being built; it cannot scan yet.

## Trying it out

The server needs [uv](https://docs.astral.sh/uv/) and [just](https://just.systems):

    just demo     # fill an empty database with example stock
    just serve    # http://localhost:8377

`just serve` uses the development login, which lets anyone sign in as an administrator without a password. **Never use it on a server that others can reach.** [server/README.md](server/README.md) explains the settings and how to invite people.

The app needs iOS 27, Xcode 27.2, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and xcbeautify. `just build-ios` builds it for the simulator. To run it on an iPhone, set your own team and bundle identifier in `ios/Config/Shared.xcconfig`.

The Android app is explained in [android/README.md](android/README.md).

## More

- [docs/design.md](docs/design.md): what it should do and why
- [api/README.md](api/README.md): the contract between the app and the server
- [AGENTS.md](AGENTS.md): commands, architecture and conventions

## Licence

The code is under the [MIT licence](LICENSE), except the barcode reader of the web interface in `server/src/tinkeeper/static/zxing`. It is mostly under the Apache License 2.0; [LICENSES.txt](server/src/tinkeeper/static/zxing/LICENSES.txt) has all of its licences.

Product data comes from [Open Food Facts](https://world.openfoodfacts.org) and is not covered by it. The database is available under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/), its contents under the [Database Contents License](https://opendatacommons.org/licenses/dbcl/1-0/), and product pictures under [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/). This repository contains a few of its records as test data in `server/tests/openfoodfacts`.

**This project also republishes a part of that database**: the [product files](https://github.com/paulgessinger/tinkeeper/pkgs/container/tinkeeper%2Fproducts) on ghcr.io, which servers and the iPhone app load. They are made from the exports of Open Food Facts every night, with only the fields and the food products that Tinkeeper needs, and without pictures. They are a derivative database under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/), not under the MIT licence, and anyone may use them under its terms. [api/products.md](api/products.md) describes them, and the program that makes them is in `server/importer`. Open Food Facts has not made or checked them.
