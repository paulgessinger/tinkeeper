# AGENTS.md

This file provides guidance to coding agents when working with code in this repository.

## Status

Tinkeeper is a self-hosted household food inventory: an iPhone app backed by a small server. **Nothing is built yet.** The repository holds only `docs/design.md` and mockups, so there are no build, lint or test commands. Add them here when the first code lands.

## Design document

`docs/design.md` is the source of truth; read it before implementing anything. It separates two kinds of statement:

- **Decided**: chosen by the owner. Do not deviate without asking.
- **Proposed**: a suggestion until the owner confirms it. This covers most of the technical design, including the repository layout, the server stack and the login flow.

## Planned architecture

Monorepo (the layout and stack are proposed):

- `server/`: Rust (axum) with SQLite, one small binary in Docker on x86, reachable over Tailscale. Memory target 256 MB, hard limit 512 MB. Also serves the web interface as plain HTML with no JavaScript build.
- `ios/`: SwiftUI app generated with XcodeGen, iOS 27 or later. This is the main interface.

Ideas that shape the code in several places:

- **Two product levels, in separate tables.** A parent product ("Canned tomatoes") holds the minimum, default location and expiry setting, but never a barcode or stock. A child product is a specific thing you can buy. Every child has exactly one parent, and a parent's total is the sum of its children.
- **Stock changes are events.** Events are relative ("add 2", not "set to 5") and carry an id created on the phone, so resending is harmless and simultaneous changes both count. Undo adds a reversing event and never deletes history. The first version is online-only, but offline use is meant to build on this.
- **Product data is merged when read.** Each source is converted to `ProductInfo`, where every field is optional, and the first source with a field wins: local edits, then Open Food Facts. Upstream records belong to a barcode and are never edited; local edits belong to a product and are never sent upstream.
- **The Open Food Facts copy is disposable.** It lives in its own SQLite file (about 3 GB, all countries), separate from household data, and can be rebuilt at any time. Imports must stream to stay within the memory limit. The API is only a fallback and is rate limited.
- **The server is the OIDC client, not the app.** The app only ever sees Tinkeeper sessions. Users and identities are separate tables so that password login can be added later.

## Terminology

Use "parent product", "child product", "lot" and "event" as defined in the design document. Never call a parent product a "group".

## Mockups

`docs/mockups/core-screens.html` is a static page, opened directly in a browser; the PNGs are images of its screens. The chosen direction is A (Shelf). Direction B (Tiles, `b-1-home.png`) was not chosen.

Use the mockups for the look, not for behaviour. Where they differ, `design.md` wins:

- They say "group" instead of "parent product".
- The scanner shows two modes (Add, Use). The design has three: Ask (the default), Put in and Take out.
- "Use one" takes the item that expires first. The design asks which item to take.
