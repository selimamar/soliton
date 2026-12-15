"""Draw the Soliton "Eclipse" logo and write every platform's app icon.

A solitary wave rising across a crimson disc: the pulse a soliton is named
for, drawn as a dark hill under a paper-white crest. Silver variant: a light
tile with a soft top-to-bottom shade, a crimson disc, a paper crest and a
slate hill.

    source env.sh && uv run python tool/make_icons.py

Writes the iOS, macOS, Android (legacy, adaptive and monochrome) and web
icons in place, the in-app mark, the Codex skill's icons, and a master SVG
at assets/branding/eclipse.svg. The geometry is the master SVG's, in its
600-unit box.
"""

import json
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent

TILE_TOP = (0xF6, 0xF7, 0xF8)
TILE_BOTTOM = (0xE6, 0xE8, 0xEB)
CRIMSON = (0xE4, 0x56, 0x6A)
PAPER = (0xF6, 0xF7, 0xF8)  # the crest, the tile's top colour
SLATE = (0x1F, 0x22, 0x28)

# The master geometry, in a 600-unit box: the tile's corner radius, the
# disc, and the crest and hill as cubic Béziers closed along the bottom.
BOX, RADIUS = 600, 133
CX = CY = 300
DISC = 221
CREST = [((50, 370), (250, 386), (222, 199), (300, 199)), ((300, 199), (378, 199), (350, 386), (550, 370))]
HILL = [((50, 396), (247, 406), (270, 260), (300, 260)), ((300, 260), (330, 260), (353, 406), (550, 396))]
FLOOR = 550
# The disc's diameter as a fraction of the tile.
DISC_SCALE = 2 * DISC / BOX


def hexc(c):
    return "#%02x%02x%02x" % c


def bezier(p0, p1, p2, p3, n=64):
    out = []
    for i in range(n + 1):
        t = i / n
        a, b, c, d = (1 - t) ** 3, 3 * t * (1 - t) ** 2, 3 * t * t * (1 - t), t**3
        out.append((a * p0[0] + b * p1[0] + c * p2[0] + d * p3[0], a * p0[1] + b * p1[1] + c * p2[1] + d * p3[1]))
    return out


def outline(curves):
    """The closed shape under a curve, down to the floor."""
    pts = []
    for seg in curves:
        pts += bezier(*seg)
    return pts + [(curves[-1][3][0], FLOOR), (curves[0][0][0], FLOOR)]


def draw_mark(img, cx, cy, radius, mono=False):
    """Draw the disc, crest and hill centred on (cx, cy) with the given disc radius."""
    n = img.size[0]
    k = radius / DISC
    p = lambda pts: [(cx + (u - CX) * k, cy + (v - CY) * k) for u, v in pts]
    layer = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    disc = [cx - radius, cy - radius, cx + radius, cy + radius]
    if mono:  # alpha only: the crest is a gap between disc and hill
        d.ellipse(disc, fill=(255, 255, 255, 255))
        d.polygon(p(outline(CREST)), fill=(0, 0, 0, 0))
        d.polygon(p(outline(HILL)), fill=(255, 255, 255, 255))
    else:
        d.ellipse(disc, fill=CRIMSON)
        d.polygon(p(outline(CREST)), fill=PAPER)
        d.polygon(p(outline(HILL)), fill=SLATE)
    mask = Image.new("L", (n, n), 0)
    ImageDraw.Draw(mask).ellipse(disc, fill=255)
    layer.putalpha(ImageChops.multiply(layer.getchannel("A"), mask))
    return Image.alpha_composite(img, layer)


def tile_image(n, box, radius):
    """The shaded tile over `box` (x0, y0, x1, y1), with rounded corners."""
    x0, y0, x1, y1 = box
    shade = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    h = max(1, round(y1 - y0))
    for i in range(h):
        t = i / max(1, h - 1)
        c = tuple(round(a + (b - a) * t) for a, b in zip(TILE_TOP, TILE_BOTTOM))
        ImageDraw.Draw(shade).line([(x0, y0 + i), (x1, y0 + i)], fill=c)
    mask = Image.new("L", (n, n), 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius, fill=255)
    shade.putalpha(mask)
    return shade


def render(size, shape="rounded", scale=DISC_SCALE, background=True, mark=True, mono=False):
    """Render one icon.

    shape: "square" (full bleed, the OS masks it), "rounded" (rounded tile
    filling the canvas) or "macos" (rounded tile on the macOS icon grid with
    a soft shadow). scale: the disc's diameter as a fraction of the tile.
    """
    ss = max(4, 2048 // size)
    n = size * ss
    img = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    if shape == "macos":
        body = round(n * 824 / 1024)
        off = (n - body) // 2
        radius = body * 0.2237
        shadow = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        ImageDraw.Draw(shadow).rounded_rectangle(
            [off, off + n * 0.012, off + body, off + body + n * 0.012], radius, fill=(0, 0, 0, 90)
        )
        img = Image.alpha_composite(img, shadow.filter(ImageFilter.GaussianBlur(n * 0.014)))
    else:
        body, off = n, 0
        radius = n * RADIUS / BOX if shape == "rounded" else 0
    if background:
        img = Image.alpha_composite(img, tile_image(n, [off, off, off + body - 1, off + body - 1], radius))
    if mark:
        c = off + body / 2
        img = draw_mark(img, c, c, scale * body / 2, mono)
    return img.resize((size, size), Image.LANCZOS)


def save(img, path, opaque=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    (img.convert("RGB") if opaque else img).save(path, optimize=True)
    print("wrote", path.relative_to(ROOT))


def appiconset(folder):
    contents = json.loads((folder / "Contents.json").read_text())
    for entry in contents["images"]:
        if "filename" not in entry:
            continue
        px = round(float(entry["size"].split("x")[0]) * int(entry["scale"].rstrip("x")))
        yield px, folder / entry["filename"]


def write_svg(path):
    def d(curves):
        s = curves[0][0]
        out = f"M{s[0]} {s[1]}"
        for _, c1, c2, e in curves:
            out += f" C{c1[0]} {c1[1]} {c2[0]} {c2[1]} {e[0]} {e[1]}"
        return out + f" V{FLOOR} H{curves[0][0][0]}Z"

    svg = (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 {BOX} {BOX}">'
        f'<defs><linearGradient id="tile" x2="0" y2="1"><stop offset="0" stop-color="{hexc(TILE_TOP)}"/>'
        f'<stop offset="1" stop-color="{hexc(TILE_BOTTOM)}"/></linearGradient>'
        f'<clipPath id="disc"><circle cx="{CX}" cy="{CY}" r="{DISC}"/></clipPath></defs>'
        f'<rect width="{BOX}" height="{BOX}" rx="{RADIUS}" fill="url(#tile)"/>'
        f'<g clip-path="url(#disc)"><circle cx="{CX}" cy="{CY}" r="{DISC + 4}" fill="{hexc(CRIMSON)}"/>'
        f'<path d="{d(CREST)}" fill="{hexc(PAPER)}"/><path d="{d(HILL)}" fill="{hexc(SLATE)}"/></g></svg>\n'
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(svg)
    print("wrote", path.relative_to(ROOT))


def main():
    write_svg(ROOT / "assets/branding/eclipse.svg")
    save(render(1024), ROOT / "assets/branding/eclipse.png")
    # Beside the screen titles: 24 pt at up to 3x.
    save(render(72), ROOT / "assets/branding/app_mark.png")
    # The Codex skill's icons.
    save(render(1024), ROOT / "skills/codex/soliton/assets/icon-large.png")
    save(render(72), ROOT / "skills/codex/soliton/assets/icon-small.png")

    # iOS masks the corners itself and rejects transparency.
    for px, path in appiconset(ROOT / "ios/Runner/Assets.xcassets/AppIcon.appiconset"):
        save(render(px, "square"), path, opaque=True)

    for px, path in appiconset(ROOT / "macos/Runner/Assets.xcassets/AppIcon.appiconset"):
        save(render(px, "macos"), path)

    res = ROOT / "android/app/src/main/res"
    for dpi, factor in {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}.items():
        save(render(round(48 * factor)), res / f"mipmap-{dpi}/ic_launcher.png")
        # Adaptive layers are 108 dp; the launcher shows the centre 72 dp and
        # may crop to a 66 dp circle. The disc keeps its share of the 72 dp
        # (53 dp across), inside that circle.
        fg = round(108 * factor)
        disc = DISC_SCALE * 72 / 108
        save(render(fg, "square", mark=False), res / f"mipmap-{dpi}/ic_launcher_background.png", opaque=True)
        save(render(fg, scale=disc, background=False), res / f"mipmap-{dpi}/ic_launcher_foreground.png")
        save(
            render(fg, scale=disc, background=False, mono=True),
            res / f"mipmap-{dpi}/ic_launcher_monochrome.png",
        )

    web = ROOT / "web"
    save(render(32), web / "favicon.png")
    save(render(192), web / "icons/Icon-192.png")
    save(render(512), web / "icons/Icon-512.png")
    # Maskable icons may be cropped to the central 80% circle.
    save(render(192, "square", scale=0.66), web / "icons/Icon-maskable-192.png", opaque=True)
    save(render(512, "square", scale=0.66), web / "icons/Icon-maskable-512.png", opaque=True)


if __name__ == "__main__":
    main()
