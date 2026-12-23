#!/usr/bin/env python3
"""Writes the icon's SVG files from the shapes below.

    tools/make_icon.py

Resources/AppIcon.icon  layered source for Icon Composer; macOS adds the glass, light, dark, clear and tinted looks
Resources/AppIcon.svg   the same picture flattened, for the web

Shapes are drawn on a 1024-point canvas. Edit them here, not in the generated files.
"""
import json, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent / "Resources"
TILT = 'transform="translate(512 512) scale(1.243) rotate(-6.9) translate(-512 -516)"'

BRIM = "M196 652C330 812 694 812 828 652C740 632 284 632 196 652Z"
CROWN = "M334 672C336 554 318 414 296 294C370 238 470 246 560 302C620 334 676 254 728 288C704 414 688 554 690 672C600 724 424 724 334 672Z"
RIBBON = "M328 572C440 616 584 616 697 572L692 670C600 724 424 724 332 670Z"
PATCH_AT = 'transform="translate(590 444) rotate(11.5)"'
STITCHES = "".join(f"M{t} {s*40}V{s*72}M{s*46} {t}H{s*78}" for t in (-38, 0, 38) for s in (-1, 1))

FELT, FELT_LIGHT = "#2B2636", "#544A6B"
RED, TEAL, THREAD = "#D8433F", "#4FA09B", "#FBEFD5"
SUN = ("#FFD06B", "#F0834A")

felt = f'<linearGradient id="felt" gradientUnits="userSpaceOnUse" x1="196" y1="0" x2="828" y2="0"><stop stop-color="{FELT}"/><stop offset=".5" stop-color="{FELT_LIGHT}"/><stop offset="1" stop-color="{FELT}"/></linearGradient>'
layers = {
    "brim": (felt, f'<path fill="url(#felt)" d="{BRIM}"/>'),
    "crown": (felt, f'<path fill="url(#felt)" d="{CROWN}"/>'),
    "ribbon": ("", f'<path fill="{RED}" d="{RIBBON}"/>'),
    "patch": ("", f'<g {PATCH_AT}><rect fill="{TEAL}" x="-62" y="-56" width="124" height="112" rx="14"/></g>'),
    "stitches": ("", f'<g {PATCH_AT}><path fill="none" stroke="{THREAD}" stroke-width="12" stroke-linecap="round" d="{STITCHES}"/></g>'),
}


def svg(defs, body):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
            + (f"<defs>{defs}</defs>" if defs else "") + body + "</svg>\n")


def colour(h, a=1):
    return "srgb:" + ",".join(f"{int(h[i:i+2], 16) / 255:.5f}" for i in (1, 3, 5)) + f",{a:.5f}"


def fill(top, bottom):
    return {"linear-gradient": [colour(top), colour(bottom)], "orientation": {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 1}}}


def group(names, shadow, dark=None, tinted=None):
    out = []
    for n in names:
        layer = {"image-name": f"{n}.svg", "name": n, "glass": n != "stitches"}
        special = [{"appearance": a, "value": fill(*f)} for a, f in (("dark", dark), ("tinted", tinted)) if f]
        if special:
            layer["fill-specializations"] = special
        out.append(layer)
    return {"layers": out, "shadow": {"kind": "neutral", "opacity": shadow}, "specular": True,
            "translucency": {"enabled": False, "value": 0.5}}


icon = ROOT / "AppIcon.icon"
(icon / "Assets").mkdir(parents=True, exist_ok=True)
for name, (defs, body) in layers.items():
    (icon / "Assets" / f"{name}.svg").write_text(svg(defs, f"<g {TILT}>{body}</g>"))
# Dark felt would vanish on a dark background, and tinting keeps only how light each part is.
night, pale = ("#8C7FB0", "#5B4F7A"), ("#B8B8B8", "#8A8A8A")
(icon / "icon.json").write_text(json.dumps({
    "fill-specializations": [{"value": fill(*SUN)}, {"appearance": "dark", "value": fill("#3A2A2E", "#17121C")}],
    "groups": [  # front to back
        group(["stitches", "patch"], 0.3),
        group(["ribbon"], 0.3, tinted=("#4A4A4A", "#3A3A3A")),
        group(["crown", "brim"], 0.5, night, pale),
    ],
    "supported-platforms": {"squares": ["macOS"]},
}, indent=2) + "\n")

sun = f'<linearGradient id="sun" x1="0" y1="0" x2="0" y2="1"><stop stop-color="{SUN[0]}"/><stop offset="1" stop-color="{SUN[1]}"/></linearGradient>'
(ROOT / "AppIcon.svg").write_text(svg(sun + felt, '<rect width="1024" height="1024" rx="230" fill="url(#sun)"/>'
                                      + f"<g {TILT}>" + "".join(b for _, b in layers.values()) + "</g>"))
