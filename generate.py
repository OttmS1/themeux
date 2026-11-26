#!/usr/bin/env python3
"""Generate a themeux theme from a wallpaper.

1. matugen extracts a Material You scheme from the wallpaper.
2. That scheme is turned into a small generic palette (background, foreground,
   accent, red, green, ...).
3. template.theme is rendered with that palette: every {{ expr }} is replaced.

Palette names:
    name, wallpaper, mode ("dark"/"light"), source (wallpaper's main color)
    background, surface_low, surface, surface_high, surface_highest
    foreground, foreground_dim, muted, subtle
    accent, accent_alt, accent3, on_accent, accent_container, selection, error
    red, orange, yellow, green, cyan, blue, purple

Template expressions:
    {{ name }}                       palette value
    {{ name | filter args | ... }}   palette value passed through filters

Filters (colors are "#rrggbb"):
    lighten N        raise HSL lightness by N (0-1)
    darken N         lower HSL lightness by N (0-1)
    saturate N       raise HSL saturation by N (negative to desaturate)
    mix OTHER N      blend N (0-1) of OTHER into the color; OTHER is a palette
                     name or a #hex color
    strip            drop the leading '#'  (e.g. rgba({{accent | strip}}ff))
    upper            uppercase
    ansi256          nearest xterm-256 color index (for lsd)
"""
import argparse
import colorsys
import json
import os
import re
import subprocess
import sys
import tomllib


def die(msg):
    sys.exit(f"Error: {msg}")


# ---------------------------------------------------------------------------
# Color helpers
# ---------------------------------------------------------------------------

def hex_to_rgb(h):
    h = h.lstrip("#")
    if len(h) != 6 or not re.fullmatch(r"[0-9a-fA-F]{6}", h):
        raise ValueError(f"not a #rrggbb color: {h!r}")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))


def rgb_to_hex(rgb):
    return "#" + "".join(f"{round(max(0, min(1, c)) * 255):02x}" for c in rgb)


def to_hls(h):
    return colorsys.rgb_to_hls(*hex_to_rgb(h))


def from_hls(h, l, s):
    return rgb_to_hex(colorsys.hls_to_rgb(h % 1.0, max(0, min(1, l)), max(0, min(1, s))))


def adjust(color, dl=0.0, ds=0.0):
    h, l, s = to_hls(color)
    return from_hls(h, l + dl, s + ds)


def mix(a, b, t):
    ra, rb = hex_to_rgb(a), hex_to_rgb(b)
    return rgb_to_hex(tuple(x * (1 - t) + y * t for x, y in zip(ra, rb)))


def ansi256(color):
    """Nearest xterm-256 index (cube 16-231 or grayscale 232-255)."""
    r, g, b = (round(c * 255) for c in hex_to_rgb(color))
    levels = [0, 95, 135, 175, 215, 255]

    def nearest_level(v):
        return min(range(6), key=lambda i: abs(levels[i] - v))

    ci = [nearest_level(v) for v in (r, g, b)]
    cube = tuple(levels[i] for i in ci)
    cube_idx = 16 + 36 * ci[0] + 6 * ci[1] + ci[2]

    avg = (r + g + b) / 3
    gi = max(0, min(23, round((avg - 8) / 10)))
    gray = (8 + 10 * gi,) * 3
    gray_idx = 232 + gi

    def dist(c):
        return sum((x - y) ** 2 for x, y in zip(c, (r, g, b)))

    return cube_idx if dist(cube) <= dist(gray) else gray_idx


# ---------------------------------------------------------------------------
# Palette
# ---------------------------------------------------------------------------

# Canonical hues (degrees, HSL) for the named terminal colors.
HUES = {"red": 355, "orange": 25, "yellow": 45, "green": 100,
        "cyan": 185, "blue": 215, "purple": 270}


def harmonize(hue_deg, source_deg, amount=0.25, cap=15):
    """Rotate hue_deg toward source_deg by `amount` of the gap, at most `cap` degrees
    (the same idea as Material's color harmonization), so named colors stay
    recognizable but lean toward the wallpaper."""
    diff = (source_deg - hue_deg + 180) % 360 - 180
    shift = max(-cap, min(cap, diff * amount))
    return (hue_deg + shift) % 360


def run_matugen(wallpaper, mode, scheme, prefer, contrast):
    cmd = ["matugen", "image", wallpaper, "--dry-run", "-q", "-j", "hex",
           "-m", mode, "-t", scheme, "--prefer", prefer]
    if contrast is not None:
        cmd += ["--contrast", str(contrast)]
    try:
        out = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
    except FileNotFoundError:
        die("matugen not found; install it (pacman -S matugen)")
    except subprocess.CalledProcessError as e:
        die(f"matugen failed:\n{e.stderr.strip()}")
    data = json.loads(out)
    return {k: v[mode]["color"] for k, v in data["colors"].items()}


def build_palette(m, mode):
    dark = mode == "dark"
    src_h, _, src_s = to_hls(m["source_color"])
    # Named colors: bright enough to read on the background, saturation follows the
    # wallpaper but never so low that red/green become indistinguishable.
    light = 0.70 if dark else 0.42
    sat = max(0.40, min(0.75, src_s * 0.9 + 0.15))

    palette = {
        "mode": mode,
        "source": m["source_color"],
        # backgrounds, darkest/lowest first
        "background": m["surface_container_lowest"] if dark else m["background"],
        "surface_low": m["surface_container_low"],
        "surface": m["surface_container"],
        "surface_high": m["surface_container_high"],
        "surface_highest": m["surface_container_highest"],
        # text
        "foreground": m["on_surface"],
        "foreground_dim": m["on_surface_variant"],
        "muted": m["outline"],
        "subtle": m["outline_variant"],
        # accents
        "accent": m["primary"],
        "accent_alt": m["secondary"],
        "accent3": m["tertiary"],
        "on_accent": m["on_primary"],
        "accent_container": m["primary_container"],
        "selection": m["secondary_container"],
        "error": m["error"],
    }
    for name, hue in HUES.items():
        h = harmonize(hue, src_h * 360) / 360
        palette[name] = from_hls(h, light, sat)
    return palette


# ---------------------------------------------------------------------------
# Template rendering
# ---------------------------------------------------------------------------

EXPR_RE = re.compile(r"\{\{\s*(.*?)\s*\}\}")


def color_arg(arg, palette):
    if arg.startswith("#"):
        hex_to_rgb(arg)
        return arg
    if arg not in palette:
        raise ValueError(f"unknown palette name {arg!r}")
    return palette[arg]


def apply_filter(value, filt, palette):
    name, *args = filt.split()
    nargs = {"lighten": 1, "darken": 1, "saturate": 1, "mix": 2,
             "strip": 0, "upper": 0, "ansi256": 0}
    if name not in nargs:
        raise ValueError(f"unknown filter {name!r}")
    if len(args) != nargs[name]:
        raise ValueError(f"filter {name!r} takes {nargs[name]} argument(s), got {len(args)}")
    if name == "lighten":
        return adjust(value, dl=float(args[0]))
    if name == "darken":
        return adjust(value, dl=-float(args[0]))
    if name == "saturate":
        return adjust(value, ds=float(args[0]))
    if name == "mix":
        return mix(value, color_arg(args[0], palette), float(args[1]))
    if name == "strip":
        return value.lstrip("#")
    if name == "upper":
        return value.upper()
    if name == "ansi256":
        return str(ansi256(value))


def render(template, palette):
    errors = []

    def sub(match, lineno):
        parts = [p.strip() for p in match.group(1).split("|")]
        try:
            if parts[0] not in palette:
                raise ValueError(f"unknown palette name {parts[0]!r}")
            value = palette[parts[0]]
            for filt in parts[1:]:
                value = apply_filter(value, filt, palette)
            return value
        except ValueError as e:
            errors.append(f"line {lineno}: {{{{ {match.group(1)} }}}}: {e}")
            return match.group(0)

    lines = template.splitlines(keepends=True)
    # The template's leading comment block documents the template itself; drop it.
    start = 0
    while start < len(lines) and (lines[start].lstrip().startswith("#") or not lines[start].strip()):
        start += 1
    out = [f"# Generated by `themeux generate-from` from {palette['wallpaper']}\n",
           f"# matugen source color: {palette['source']}\n", "\n"]
    for i, line in enumerate(lines[start:], start + 1):
        # comment lines are copied verbatim, so they may mention {{ }} freely
        out.append(line if line.lstrip().startswith("#") else EXPR_RE.sub(lambda m: sub(m, i), line))
    if errors:
        die("template errors:\n  " + "\n  ".join(errors))
    return "".join(out)


# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(prog="themeux generate-from", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("wallpaper")
    ap.add_argument("--name", help="theme name (default: wallpaper filename)")
    ap.add_argument("--template", required=True)
    ap.add_argument("--themes-dir", required=True)
    ap.add_argument("--mode", choices=["dark", "light"], default="dark")
    ap.add_argument("--scheme", default="scheme-tonal-spot",
                    help="matugen scheme type, e.g. scheme-vibrant, scheme-content, scheme-fidelity")
    ap.add_argument("--prefer", default="saturation",
                    help="which color matugen picks when the image has several (default: saturation)")
    ap.add_argument("--contrast", type=float, help="-1 to 1")
    ap.add_argument("--force", action="store_true", help="overwrite an existing theme")
    ap.add_argument("--print", action="store_true", help="print the palette and theme instead of writing")
    a = ap.parse_args()

    wallpaper = os.path.realpath(os.path.expanduser(a.wallpaper))
    if not os.path.isfile(wallpaper):
        die(f"wallpaper not found: {a.wallpaper}")
    name = a.name or os.path.splitext(os.path.basename(wallpaper))[0]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
        die(f"invalid theme name {name!r} (use letters, digits, - _ .)")
    if name == "template":
        die("'template' is reserved")
    out_path = os.path.join(a.themes_dir, f"{name}.toml")
    if os.path.exists(out_path) and not (a.force or a.print):
        die(f"theme '{name}' already exists at {out_path} (use --force to overwrite)")

    home = os.path.expanduser("~")
    wall_display = "~" + wallpaper[len(home):] if wallpaper.startswith(home + os.sep) else wallpaper

    palette = build_palette(run_matugen(wallpaper, a.mode, a.scheme, a.prefer, a.contrast), a.mode)
    palette["name"] = name
    palette["wallpaper"] = wall_display

    with open(a.template) as f:
        text = render(f.read(), palette)
    try:
        tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        die(f"rendered template is not valid TOML: {e}")

    if a.print:
        width = max(map(len, palette))
        for k, v in palette.items():
            print(f"# {k:<{width}}  {v}", file=sys.stderr)
        sys.stdout.write(text)
        return
    with open(out_path, "w") as f:
        f.write(text)
    print(f"Created {out_path}")
    for k in ("background", "foreground", "accent", "red", "green", "yellow", "blue", "purple", "cyan"):
        print(f"  {k:<11} {palette[k]}")


if __name__ == "__main__":
    main()
