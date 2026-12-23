# Label reading

A command line program for the Mac that tries to read the labels shops print for weighed food: name, weight, price per kilo, price and expiry date. It is an experiment and not part of the app, the server or their tests.

It uses the text and barcode recognition of iOS and macOS (Vision), simple rules (`Label.swift`, `Names.swift`), and for comparison Apple's on-device language model (`Model.swift`). A weight is only confirmed if something else on the label agrees with it: weight × price per kilo = price, or the digits in the barcode. `PrintedDate.swift` and `LocalDate.swift` are links to the files of the iPhone app.

    swift build -c release
    P=.build/release/label-reading
    $P read de-DE,fr-FR,it-IT,en-US 0 pictures/*.jpg > pages.jsonl   # the second argument turns the picture
    $P rules pages.jsonl barcodes.json                               # {"<picture without .jpg>": "<barcode>"}
    $P model pages.jsonl                                             # from the recognised text
    $P model pages.jsonl pictures                                    # from the pictures themselves

It needs macOS 27, and Apple Intelligence for `model`.

No pictures are included. The ones it was tried on are from Open Food Facts and are under CC BY-SA 3.0: if any are ever committed as test data, name the source and the licence next to them. Their rules for downloads are at <https://openfoodfacts.github.io/openfoodfacts-server/api/how-to-download-images/>.
