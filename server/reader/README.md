# The date reader of the web interface

Reads expiry dates in the picture of the camera, **in the browser**. The server only delivers the files. The page for scanning uses it: see "Expiry dates" under "Web interface" in `docs/design.md`.

    just reader         # make the files in server/src/tinkeeper/static/dates
    just check-reader   # format, lint and test, without the models

`just reader` needs Rust from rustup with the target `wasm32-unknown-unknown`, and says how to get it. It downloads the two models once, 13 MB. The files it makes are not committed. The Dockerfile makes them again with the same `build.sh`. Without them, the page for scanning has no button to read dates, and everything else works.

| File | What it is | Size, compressed |
| --- | --- | --- |
| `find.model` | PP-OCRv5 mobile, finds text | 2.5 MB, 1.8 MB |
| `read.model` | PP-OCRv5 mobile for Latin letters, reads a line | 4.0 MB, 3.6 MB |
| `reader.wasm` | This program | 3.6 MB, 1.1 MB |
| `LICENSES.txt` | The page links to it | |

## How it works

1. `static/dates.js` cuts what is in the frame out of the camera's picture, and `static/dates-worker.js` passes it to this program (`src/wasm.rs`), so that the page does not stand still.
2. The first model marks where text is, in a picture of 480 pixels. `src/detect.rs` makes rectangles of it, which can be turned.
3. The second model reads up to 12 of them, those in the middle of the frame first, from the full picture.
4. `rules/src/dates.rs` picks the expiry date, as for the iPhone app.
5. A date counts once two pictures in a row agree, and the model was certain of its digits.

The models are by the authors of [PaddleOCR](https://github.com/PaddlePaddle/PaddleOCR), under the Apache License 2.0. [rten](https://github.com/robertknight/rten) runs them. `prepare.py` changes two things:

- **The weights have 16 instead of 32 bits**, which makes them half as large and hardly changes what is read. With 8 bits it read clearly less.
- **They have more outputs**, one after every 40 layers. rten calls itself for each layer between two outputs, and Safari gives workers so little stack that it failed without them. Chrome did not notice. So try a new model or version of rten in WebKit, too.

## Measured

On 25 December 2026, on the 665 photos for evaluation of [ExpirationDate](https://huggingface.co/datasets/dimun/ExpirationDate) (Seker and Ahn, AFL-3.0). They are not included here. They are mostly Korean packages, single photos and not from a video, so this says little about packages from here:

| | Right | Wrong | Nothing |
| --- | --- | --- | --- |
| Tesseract, whole photo | 29 % | 6 % | 65 % |
| Tesseract, only the date, best of several preparations | 58 % | 7 % | 34 % |
| Apple's text recognition, as in the iPhone app, whole photo | 84 % | 4 % | 11 % |
| This program, date in the frame | 85 % | 2 % | 13 % |
| Also with the rules for dates (538 photos with a full date) | 80 % | 2 % | 18 % |
| Also in a second picture that agrees | 77 % | 1 % | 23 % |
| Also certain of each digit, as it is used | 70 % | 0.6 % | 29 % |

The frame and the second picture were made from the photo: three times as wide as the date, and moved, smaller and less sharp. The rules leave out a date if there is another one and neither is marked.

A picture with two lines takes 0.12 to 0.16 s in Chrome and in WebKit, on a Mac with an M4 Pro.

On an iPhone with iOS 27.2 it took 0.07 to 0.39 s. Of the first 6 packages, 5 dates were right, after 1 to 3 s. One was wrong: "05.01.27" was read as "E6.01.27", in two pictures in a row. Two things changed because of it:

- A day with one digit is left out if it follows a letter, or if only the month has a zero. Also in the iPhone app.
- A date only counts if the model is at least 60 % certain of each digit in its line. On the photos, all four dates with a digit that was taken for another one had a digit below 50 %. The rest of the wrong ones were cut off, or were not the only date. The limit was chosen on the same photos, so new ones have to show whether it holds.
