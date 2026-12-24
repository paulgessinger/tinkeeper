#!/usr/bin/env python3
"""Build every Tinkeeper icon asset from one set of shapes.

Run `python3 brand/build.py`. Needs rsvg-convert, ImageMagick and Xcode's Icon
Composer (for the previews). Everything except this script and README.md is
generated: change the shapes here, not in the output files. The package
drawings have their own script, `packages.py`.
"""

import json
import re
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
ICON = HERE / "AppIcon.icon"
SVG = HERE / "svg"
WEB = HERE / "web"
PREVIEW = HERE / "preview"
ANDROID = HERE.parent / "android/app/src/main/res"

# Colours from docs/mockups/core-screens.html
GREEN = "#0f5b46"
SHELF = "#2f7a63"
METAL = "#d3dad7"
RIM = "#a9b5b0"
RED = "#c23b2b"
CREAM = "#f7e9d2"
INK = "#15201b"
TEAL = "#4c8f9b"
MUSTARD = "#d8a021"
JAR_LID = "#8a5a12"
JAR_LABEL = "#fff6dc"
# New: only used for the cheeks
BLUSH = "#ef9c86"

SHELF_Y = 828  # top of the shelf, where everything stands


def rect(x, y, w, h, r=0, fill=""):
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{fill}"/>'


def circle(x, y, r, fill):
    return f'<circle cx="{x}" cy="{y}" r="{r}" fill="{fill}"/>'


def face(eye_x, eye_y, eye_w, eye_h, smile_x, smile_y, smile_depth, stroke):
    """Eyes and smile, measured from the centre of the label."""
    x, y = 512, 498
    eyes = "".join(
        f'<ellipse cx="{x + side * eye_x}" cy="{y + eye_y}" rx="{eye_w}" ry="{eye_h}" fill="{INK}"/>'
        for side in (-1, 1)
    )
    return eyes + (
        f'<path d="M{x - smile_x} {y + smile_y}q{smile_x} {smile_depth} {2 * smile_x} 0" '
        f'fill="none" stroke="{INK}" stroke-width="{stroke}" stroke-linecap="round"/>'
    )


# --- The tin: 536 x 660, centred on x = 512, standing on the shelf ---------
CAN = rect(260, 186, 504, 626, 40, METAL)
RIMS = rect(244, 168, 536, 78, 36, RIM) + rect(244, 750, 536, 78, 36, RIM)
BAND = rect(260, 298, 504, 400, 0, RED)
LABEL = circle(512, 498, 174, CREAM)
FACE = face(68, -22, 24, 32, 48, 40, 56, 23)
CHEEKS = circle(396, 538, 26, BLUSH) + circle(628, 538, 26, BLUSH)
# Only in flat artwork. In the app icon, Liquid Glass draws the highlight.
SHINE = '<rect x="292" y="246" width="34" height="504" fill="#fff" opacity=".28"/>'
TIN = CAN + BAND + SHINE + RIMS + LABEL + CHEEKS + FACE
# Flat artwork has no shadows, so a gap separates the tin from its neighbours.
GAP = rect(228, 152, 568, 676, 0, GREEN)

# --- Neighbours, half hidden behind the tin --------------------------------
JAR = (
    rect(36, 542, 300, 286, 58, MUSTARD)
    + rect(36, 640, 300, 110, 0, JAR_LABEL)
    + rect(54, 466, 264, 90, 24, JAR_LID)
)
SMALL_TIN = (
    rect(690, 506, 286, 310, 26, METAL)
    + rect(690, 566, 286, 190, 0, TEAL)
    + rect(680, 494, 308, 46, 21, RIM)
    + rect(680, 782, 308, 46, 21, RIM)
)
PLANK = rect(0, SHELF_Y, 1024, 44, 0, SHELF)


def svg(body, box="0 0 1024 1024", title=None):
    label = f"<title>{title}</title>" if title else ""
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{box}">{label}{body}</svg>\n'


def rgb(value):
    parts = [int(value[i : i + 2], 16) / 255 for i in (1, 3, 5)]
    return "srgb:" + ",".join(f"{p:.5f}" for p in [*parts, 1])


def build_icon():
    """Write the Icon Composer document. Groups and layers go front to back."""
    shutil.rmtree(ICON, ignore_errors=True)
    assets = ICON / "Assets"
    assets.mkdir(parents=True)

    def layer(name, body, glass=True):
        file = name.lower().replace(" ", "-") + ".svg"
        (assets / file).write_text(svg(body).replace("<svg ", '<svg width="1024" height="1024" ', 1))
        return {"glass": glass, "image-name": file, "name": name}

    def group(name, layers, shadow, translucency, **extra):
        return {
            "layers": layers,
            "name": name,
            "shadow": {"kind": "neutral", "opacity": shadow},
            "specular": True,
            "translucency": {"enabled": translucency > 0, "value": translucency},
            **extra,
        }

    document = {
        "fill-specializations": [
            {"value": {"linear-gradient": [rgb("#156b53"), rgb("#0b4838")]}},
            {"appearance": "dark", "value": {"linear-gradient": [rgb("#12382d"), rgb("#071812")]}},
        ],
        "groups": [
            group("Face", [layer("Face", FACE, glass=False), layer("Cheeks", CHEEKS, glass=False), layer("Label", LABEL)], 0.25, 0),
            group("Tin", [layer("Rims", RIMS), layer("Band", BAND, glass=False), layer("Can", CAN)], 0.5, 0, lighting="individual"),
            group("Shelf", [layer("Plank", PLANK)], 0.4, 0.3),
            group("Neighbours", [layer("Jar", JAR), layer("Small tin", SMALL_TIN)], 0.3, 0.35),
        ],
        "supported-platforms": {"circles": ["watchOS"], "squares": "shared"},
    }
    (ICON / "icon.json").write_text(json.dumps(document, indent=2) + "\n")


def run(*args):
    subprocess.run([str(a) for a in args], check=True, stdout=subprocess.DEVNULL)


def png(source, target, size):
    run("rsvg-convert", "-w", size, "-h", size, source, "-o", target)


def build_flat():
    for folder in (SVG, WEB):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir()

    scene = rect(0, 0, 1024, 1024, 0, GREEN) + JAR + SMALL_TIN + GAP + PLANK + TIN
    square = SVG / "icon-square.svg"
    square.write_text(svg(scene, title="Tinkeeper"))
    rounded = SVG / "icon.svg"
    rounded.write_text(
        svg(
            f'<clipPath id="r"><rect width="1024" height="1024" rx="230"/></clipPath><g clip-path="url(#r)">{scene}</g>',
            title="Tinkeeper",
        )
    )

    tin_box = "172 158 680 680"
    mark = SVG / "mark.svg"
    mark.write_text(svg(TIN, tin_box, "Tinkeeper"))
    # One colour, set by `color`. The gaps are real holes, so it works on anything.
    (SVG / "mark-mono.svg").write_text(
        svg(
            f'<mask id="m"><rect width="1024" height="1024" fill="#fff"/>{circle(512, 498, 174, "#000")}</mask>'
            + '<g fill="currentColor">'
            + RIMS.replace(RIM, "currentColor")
            + f'<g mask="url(#m)">{rect(260, 272, 504, 452, 0, "currentColor")}</g>'
            + FACE.replace(INK, "currentColor")
            + "</g>",
            tin_box,
            "Tinkeeper",
        )
    )

    # Browser tabs: the tin alone, with a larger face that survives 16 px.
    small = (
        CAN + rect(260, 270, 504, 456, 0, RED) + RIMS + circle(512, 498, 212, CREAM)
        + face(78, -34, 36, 46, 74, 58, 84, 38)
    )
    favicon = WEB / "favicon.svg"
    favicon.write_text(svg(small, tin_box, "Tinkeeper"))
    sizes = []
    for size in (16, 32, 48):
        target = WEB / f"favicon-{size}.png"
        png(favicon, target, size)
        sizes.append(target)
    run("magick", *sizes, WEB / "favicon.ico")
    for size in (16, 48):
        (WEB / f"favicon-{size}.png").unlink()

    # Phones apply their own mask, so these stay square.
    png(square, WEB / "apple-touch-icon.png", 180)
    png(rounded, WEB / "icon-192.png", 192)
    png(rounded, WEB / "icon-512.png", 512)
    # Maskable icons may be cropped to a circle of 80 % width.
    maskable = svg(
        rect(0, 0, 1024, 1024, 0, GREEN)
        + rect(0, 764.4, 1024, 35, 0, SHELF)
        + f'<g transform="translate(102.4 102) scale(.8)">{JAR + SMALL_TIN + GAP + TIN}</g>'
    )
    run_input = WEB / "maskable.tmp.svg"
    run_input.write_text(maskable)
    png(run_input, WEB / "icon-maskable-512.png", 512)
    run_input.unlink()
    (WEB / "manifest.webmanifest").write_text(
        json.dumps(
            {
                "name": "Tinkeeper",
                "short_name": "Tinkeeper",
                "description": "Know what food you have at home.",
                "lang": "en",
                "id": "/",
                "start_url": "/",
                "scope": "/",
                "display": "standalone",
                "background_color": GREEN,
                "theme_color": GREEN,
                "icons": [
                    {"src": "icon-192.png", "sizes": "192x192", "type": "image/png"},
                    {"src": "icon-512.png", "sizes": "512x512", "type": "image/png"},
                    {"src": "icon-maskable-512.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable"},
                ],
                "shortcuts": [
                    {"name": "Scan", "url": "/scan"},
                    {"name": "Put in", "url": "/put-in"},
                ],
            },
            indent=2,
        )
        + "\n"
    )


def android_paths(body, colour=None):
    """The shapes above as the paths of an Android vector drawable, all in one colour if given."""
    paths = []
    for tag, text in re.findall(r"<(\w+) ([^>]*)/>", body):
        a = dict(re.findall(r'([\w-]+)="([^"]*)"', text))
        n = {k: float(v) for k, v in a.items() if re.fullmatch(r"-?[\d.]+", v)}
        if tag == "path":
            data = a["d"]
        elif tag == "rect":
            x, y, w, h, r = (n.get(k, 0) for k in ("x", "y", "width", "height", "rx"))
            corner = f"a{r:g},{r:g} 0 0 1 "
            data = f"M{x:g},{y:g}h{w:g}v{h:g}h{-w:g}z" if r == 0 else (
                f"M{x + r:g},{y:g}h{w - 2 * r:g}{corner}{r:g},{r:g}v{h - 2 * r:g}{corner}{-r:g},{r:g}"
                f"h{2 * r - w:g}{corner}{-r:g},{-r:g}v{2 * r - h:g}{corner}{r:g},{-r:g}z"
            )
        else:
            rx, ry = n.get("rx", n.get("r")), n.get("ry", n.get("r"))
            data = f"M{n['cx'] - rx:g},{n['cy']:g}a{rx:g},{ry:g} 0 1 1 {2 * rx:g},0a{rx:g},{ry:g} 0 1 1 {-2 * rx:g},0z"
        attributes = [f'android:pathData="{data}"']
        if a["fill"] != "none":
            attributes.append(f'android:fillColor="{colour or {"#fff": "#ffffff"}.get(a["fill"], a["fill"])}"')
        if "opacity" in a:
            attributes.append(f'android:fillAlpha="{n["opacity"]:g}"')
        if "stroke" in a:
            attributes += [
                f'android:strokeColor="{colour or a["stroke"]}"',
                f'android:strokeWidth="{a["stroke-width"]}"',
                'android:strokeLineCap="round"',
            ]
        paths.append("        <path\n            " + "\n            ".join(attributes) + " />\n")
    return "".join(paths)


def android_vector(paths, size, scale, x, y):
    """A square vector drawable, with the artwork moved by `x` and `y` and then scaled."""
    return (
        '<!-- Generated by brand/build.py. -->\n'
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"\n'
        f'    android:width="{size}dp"\n    android:height="{size}dp"\n'
        f'    android:viewportWidth="{size}"\n    android:viewportHeight="{size}">\n'
        f'    <group\n        android:scaleX="{scale:.6f}"\n        android:scaleY="{scale:.6f}"\n'
        f'        android:translateX="{x * scale:.3f}"\n        android:translateY="{y * scale:.3f}">\n'
        f"{paths}    </group>\n</vector>\n"
    )


def build_android():
    """The launcher icon, which the phone cuts to its own shape, and the tin alone."""

    def write(name, text):
        file = ANDROID / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, "utf-8", newline="\n")

    # The icon is 108 dp wide, of which the middle 72 dp are shown. The plank reaches the edge.
    icon = {"size": 108, "scale": 72 / 1024, "x": 256, "y": 256}
    plank = rect(-256, SHELF_Y, 1536, 44, 0, SHELF)
    write("drawable/ic_launcher_foreground.xml", android_vector(android_paths(JAR + SMALL_TIN + GAP + plank + TIN), **icon))
    # The label is a hole in the band.
    band = android_paths(rect(260, 272, 504, 452, 0, RED), "#ffffff").replace(
        'z"', 'zM338,498a174,174 0 1 1 348,0a174,174 0 1 1 -348,0z"\n            android:fillType="evenOdd"'
    )
    write(
        "drawable/ic_launcher_monochrome.xml",
        android_vector(android_paths(RIMS, "#ffffff") + band + android_paths(FACE, "#ffffff"), **icon),
    )
    write("drawable/mark.xml", android_vector(android_paths(TIN), 64, 64 / 680, -172, -158))
    write(
        "mipmap-anydpi/ic_launcher.xml",
        "<!-- Generated by brand/build.py. -->\n"
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@color/brand" />\n'
        '    <foreground android:drawable="@drawable/ic_launcher_foreground" />\n'
        '    <monochrome android:drawable="@drawable/ic_launcher_monochrome" />\n'
        "</adaptive-icon>\n",
    )


def build_previews():
    """Render the Icon Composer document the way the system does."""
    shutil.rmtree(PREVIEW, ignore_errors=True)
    PREVIEW.mkdir()
    developer = Path(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    ictool = developer.parent / "Applications/Icon Composer.app/Contents/Executables/ictool"
    for rendition in ("Default", "Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark"):
        run(
            ictool, ICON, "--export-image", "--output-file", PREVIEW / f"{rendition}.png",
            "--platform", "iOS", "--rendition", rendition, "--width", 1024, "--height", 1024, "--scale", 1,
        )


if __name__ == "__main__":
    build_icon()
    build_flat()
    build_android()
    build_previews()
