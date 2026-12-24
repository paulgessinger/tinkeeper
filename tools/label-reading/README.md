# Label reading

A command line program for the Mac that tries to read the labels shops print for weighed food: name, weight, price per kilo, price and expiry date. It measures the rules of the iPhone app on pictures and is not part of its tests.

It uses the text and barcode recognition of iOS and macOS (Vision), the rules of the app (`ShopLabel.swift`), and Apple's on-device language model (`LabelName.swift`). These files, `Pattern.swift`, `PrintedDate.swift` and `LocalDate.swift` are links to the ones of the app. Only here, for comparison: names found by rules (`Names.swift`) and the model looking at the picture itself (`Model.swift`). A weight is only confirmed if something else on the label agrees with it: weight × price per kilo = price, or the digits in the barcode.

    swift build -c release
    P=.build/release/label-reading
    $P read de-DE,fr-FR,it-IT,en-US 0 pictures/*.jpg > pages.jsonl   # the second argument turns the picture
    $P rules pages.jsonl barcodes.json                               # {"<picture without .jpg>": "<barcode>"}
    $P names pages.jsonl                                             # what the app suggests as the name
    $P model pages.jsonl                                             # from the recognised text
    $P model pages.jsonl pictures                                    # from the pictures themselves

It needs macOS 27, and Apple Intelligence for `names` and `model`.

No pictures are included. The ones it was tried on are from Open Food Facts and are under CC BY-SA 3.0: if any are ever committed as test data, name the source and the licence next to them. Their rules for downloads are at <https://openfoodfacts.github.io/openfoodfacts-server/api/how-to-download-images/>.
