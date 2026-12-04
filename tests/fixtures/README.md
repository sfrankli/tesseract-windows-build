# OCR test fixtures

Used by `verify.ps1` check 4 (one image per format Leptonica must read) and packaged as
`test/smoke.png` for the installer's final check (`phototest.png`).

## Origin and licence

`phototest.tif` is Tesseract's standard test image, copied unchanged from
[`tesseract-ocr/test`](https://github.com/tesseract-ocr/test) at commit
`232ff181c66516116ec0e84c4963f70de15050fd` (the `test` submodule commit of Tesseract
5.5.5), path `testing/phototest.tif`, git blob `adac046dba073285f945446d5ad557894da82c9b`.
That repository is licensed under **Apache-2.0**.

All other images are derived from it by `make-fixtures.py` (Pillow 12.3.0), and are under
the same licence:

| File | Format | Tests |
|---|---|---|
| `phototest.tif` | TIFF, uncompressed, 1-bit | libtiff |
| `phototest-jpeg.tif` | TIFF, JPEG-compressed, 8-bit grey | libtiff + libjpeg-turbo |
| `phototest-deflate.tif` | TIFF, Deflate-compressed, 1-bit | libtiff + zlib |
| `phototest.png` | PNG, 1-bit | libpng |
| `phototest.jpg` | JPEG, 8-bit grey | libjpeg-turbo |
| `phototest.gif` | GIF | giflib |
| `phototest.webp` | WebP, lossless | libwebp |
| `phototest.jp2` | JPEG 2000, lossless | openjpeg |

To regenerate (only on purpose; the files are committed):

```
python -I make-fixtures.py .
```

## Expected text

Every image reads as:

```
This is a lot of 12 point text to test the
ocr code and see if it works on all types
of file format.

The quick brown dog jumped over the
lazy fox. The quick brown dog jumped
over the lazy fox. The quick brown dog
jumped over the lazy fox. The quick
brown dog jumped over the lazy fox.
```
