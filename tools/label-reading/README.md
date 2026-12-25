# Label reading

A command line program for the Mac that tries to read the labels shops print for weighed food: name, weight, price per kilo, price and expiry date. It measures the rules of the iPhone app on pictures and is not part of its tests.

It uses the text and barcode recognition of iOS and macOS (Vision), the rules of the app (`ShopLabel.swift`), and Apple's on-device language model (`LabelName.swift`). These files, `Pattern.swift`, `PrintedDate.swift` and `LocalDate.swift` are links to the ones of the app. The rules for dates are in `rules/`, and `./rules.sh` builds them for the Mac; it needs Rust, and has to run again when they change. Only here, for comparison: names found by rules (`Names.swift`) and the model looking at the picture itself (`Model.swift`). A weight is only confirmed if something else on the label agrees with it: weight × price per kilo = price, or the digits in the barcode.

    ./rules.sh
    swift build -c release
    P=.build/release/label-reading
    $P read de-DE,fr-FR,it-IT,en-US 0 pictures/*.jpg > pages.jsonl   # the second argument turns the picture
    $P rules pages.jsonl barcodes.json                               # {"<picture without .jpg>": "<barcode>"}
    $P names pages.jsonl                                             # what the app suggests as the name
    $P model pages.jsonl                                             # from the recognised text
    $P model pages.jsonl pictures                                    # from the pictures themselves

It needs macOS 27, and Apple Intelligence for `names` and `model`.

No pictures are included. The ones it was tried on are from Open Food Facts and are under CC BY-SA 3.0: if any are ever committed as test data, name the source and the licence next to them. Their rules for downloads are at <https://openfoodfacts.github.io/openfoodfacts-server/api/how-to-download-images/>.

## Fronts of packages

The same program measures what the app reads from the photo of an unknown product (`PackageFront.swift`, `PackageText.swift`):

    $P fronts pictures/*.jpg > fronts.jsonl          # the recognised lines and how large they are
    $P front-rules fronts.jsonl brands.txt           # whether it looks like the front, the size, and a brand of the list
    $P front-model fronts.jsonl app pictures         # name and brand as the app suggests them
    $P front-model fronts.jsonl picture pictures     # the model alone; also: both, text

Tried on 24 December 2026 with the front photos of 230 random products with barcodes from Germany (110), Switzerland (60) and France (60), and 97 photos of other sides. 60 fronts were used to choose the rules, the other 170 only for measuring. The names in Open Food Facts are often in another language or say something else than the package, so comparing them with a program (at least half of the words agree) finds fewer than are right.

| | 60 | 170 |
|---|---|---|
| Name agrees, model with the recognised text only | 45 % | |
| Name agrees, model with the picture | 72 % | |
| Name agrees, as in the app | 72 % | 63 % |
| Brand agrees, as in the app | 55 % | 65 % |
| No name suggested | 7 % | 12 % |
| Size right / wrong / none | 19 / 4 / 37 | 45 / 13 / 112 |

- Read by eye, about 8 of 10 names of a sample of 60 out of the 170 were usable, some with a letter to correct.
- The size rules were changed once more after looking at the 170, so its last column is a little too good. Often the size is not on the front. Some of the "wrong" ones are only missing or wrong in Open Food Facts.
- 75 % of the 170 fronts were taken for one, and 14 of the 97 other sides.
- The model takes about a second for each picture on a Mac.
