"""Generate the per-format OCR fixtures from phototest.tif (see README.md here).

Usage: python -I make-fixtures.py <fixtures folder>

Needs Pillow built with libtiff, JPEG, WebP and OpenJPEG support (the PyPI wheels are).
The generated files are committed; re-run only to regenerate them on purpose.
"""
import sys
from pathlib import Path

from PIL import Image, features

for feature in ("libtiff", "jpg", "webp", "jpg_2000"):
    if not features.check(feature):
        sys.exit(f"Pillow lacks {feature} support")

out = Path(sys.argv[1])
src = Image.open(out / "phototest.tif")
src.load()
if src.info.get("compression") != "raw":
    sys.exit("phototest.tif is expected to be an uncompressed TIFF")

bw = src.convert("1")    # bilevel, as the original
gray = src.convert("L")  # 8-bit, for lossy codecs and JPEG-in-TIFF
dpi = src.info.get("dpi", (200, 200))

bw.save(out / "phototest.png", optimize=True, dpi=dpi)
gray.save(out / "phototest.jpg", quality=90, dpi=dpi)
gray.save(out / "phototest-jpeg.tif", compression="jpeg", quality=90, dpi=dpi)
bw.save(out / "phototest-deflate.tif", compression="tiff_adobe_deflate", dpi=dpi)
bw.save(out / "phototest.gif")
gray.save(out / "phototest.webp", lossless=True)
gray.save(out / "phototest.jp2", irreversible=False)

# Check each TIFF uses the codec it is meant to test.
for name, expected in (("phototest.tif", "raw"),
                       ("phototest-jpeg.tif", "jpeg"),
                       ("phototest-deflate.tif", "tiff_adobe_deflate")):
    got = Image.open(out / name).info.get("compression")
    if got != expected:
        sys.exit(f"{name}: compression {got}, expected {expected}")
print("ok")
