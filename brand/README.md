# Tinkeeper icon

A smiling tomato tin on a shelf, taken from the Shelf mockups (`docs/mockups`): same package shapes, same colours.

| Path | Use |
| --- | --- |
| `AppIcon.icon` | Icon Composer document for the iOS app. Add it to the app target and set `ASSETCATALOG_COMPILER_APPICON_NAME` to `AppIcon` |
| `svg/icon.svg`, `svg/icon-square.svg` | Flat icon with and without rounded corners |
| `svg/mark.svg` | The tin alone on a transparent background |
| `svg/mark-mono.svg` | One-colour tin; follows the CSS `color` when inlined |
| `web/` | Favicons, home screen icons and web app manifest |
| `../android/app/src/main/res/` | `ic_launcher*` for the Android app, and `mark.xml`, the tin alone |
| `packages/` | Package drawings, see below |
| `preview/` | `AppIcon.icon` as the system draws it, in each appearance |

Every icon is generated. Change the shapes in `build.py` and run:

    python3 brand/build.py

This needs `rsvg-convert`, ImageMagick and Xcode. It overwrites `AppIcon.icon`, so copy any changes made in Icon Composer back into the script.

HTML for the web interface, with the files of `web/` served from the root:

    <link rel="icon" href="/favicon.ico" sizes="32x32">
    <link rel="icon" href="/favicon.svg" type="image/svg+xml">
    <link rel="apple-touch-icon" href="/apple-touch-icon.png">
    <link rel="manifest" href="/manifest.webmanifest">

## Package drawings

The SVGs in `packages/` are the only source of the packages on the shelves, for both apps and the web. Edit them in any vector editor, then run `just drawings`. It writes:

| Path | Use |
| --- | --- |
| `packages.json` | What the apps draw from |
| `rules/src/drawings.rs` | Only the names, for the rules |
| `server/src/tinkeeper/packages.json`, `static/packages.css`, `static/packages.svg` | The same for the web: sizes and palettes, colors as a style sheet, and all shapes in one file |

A server test fails if these are out of date.

Each shape has two files: the drawing, such as `tin.svg`, and `tin-missing.svg`, the outline of a missing one. `palettes.json` lists the colours of each shape.

- **Colours stand for roles.** A drawing is made in the palette named by `drawnIn`. The script finds its body, label and detail colours and replaces them with these roles, so the same drawing works in every colour. Other than these, only the two metal colours, white and black can be used. Anything else is an error.
- **Light comes from the left**: white and black with some opacity, so that it fits every colour. Gradients, masks, clipping, filters, dashes and text are not supported. For a hole, draw its outline in the opposite direction.
- **Opacity** belongs on the shape, or on one group around it.
- One unit is one point in the lists. The apps enlarge the drawings up to 3.4 times.
- **Order matters**: the palette is picked by the product's id. Adding, removing or moving a palette changes the colours of existing products.
- **Names are stored** when somebody chooses the colour of a product. After renaming or removing a palette or a drawing, those products get their automatic colour again.

For a new shape, add its two SVGs, its line in `palettes.json` and a `PackageShape` in `server/src/tinkeeper/models.py` and `ios/Tinkeeper/Sources/API/Models.swift`. Its name goes into the string catalog and `Design/PackageShapeName.swift`. The drawing itself needs no code.

`packages.json` has a list of `parts` for each shape, from back to front. Each has a `path`, a `color` (a role) and perhaps an `opacity`. A part with `stroke` is a line of that width, not a filled area, with round ends if it has `round`. Paths only use `M`, `L`, `C` and `Z` with absolute coordinates, separated by single spaces.
