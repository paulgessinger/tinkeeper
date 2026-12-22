# Tinkeeper icon

A smiling tomato tin on a shelf, taken from the Shelf mockups (`docs/mockups`): same package shapes, same colours.

| Path | Use |
| --- | --- |
| `AppIcon.icon` | Icon Composer document for the iOS app. Add it to the app target and set `ASSETCATALOG_COMPILER_APPICON_NAME` to `AppIcon` |
| `svg/icon.svg`, `svg/icon-square.svg` | Flat icon with and without rounded corners |
| `svg/mark.svg` | The tin alone on a transparent background |
| `svg/mark-mono.svg` | One-colour tin; follows the CSS `color` when inlined |
| `web/` | Favicons, home screen icons and web app manifest |
| `preview/` | `AppIcon.icon` as the system draws it, in each appearance |

Everything except this file and `build.py` is generated. Change the shapes in `build.py` and run:

    python3 brand/build.py

This needs `rsvg-convert`, ImageMagick and Xcode. It overwrites `AppIcon.icon`, so copy any changes made in Icon Composer back into the script.

HTML for the web interface, with the files of `web/` served from the root:

    <link rel="icon" href="/favicon.ico" sizes="32x32">
    <link rel="icon" href="/favicon.svg" type="image/svg+xml">
    <link rel="apple-touch-icon" href="/apple-touch-icon.png">
    <link rel="manifest" href="/manifest.webmanifest">
