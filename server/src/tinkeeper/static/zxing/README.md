# The barcode reader of the page for scanning

[zxing-wasm](https://github.com/Sec-ant/zxing-wasm) 3.1.9, which is ZXing-C++ in WebAssembly, unchanged from the npm package `zxing-wasm`:

| File | In the package | SHA-256 |
| --- | --- | --- |
| `reader.js` | `dist/iife/reader/index.js` | `456a27a109cfc6019695f19de634e8aac9e92b0b984757036de467a3c4f31057` |
| `zxing_reader.wasm` | `dist/reader/zxing_reader.wasm` | `98354cd653ca45dd875673c34ab4b0e995672f3eda758d6ab79a1ed8b77811f1` |

This is the build that only reads. The full one also contains zint, for writing barcodes, which has another licence. `LICENSES.txt` has the licences of what is in here, and the page links to it.

To update it, replace both files from the same version of the package, check the licences and this table, and try the page with a camera. How it was chosen and measured is in `docs/design.md`, "Scanning".
