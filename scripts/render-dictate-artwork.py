#!/usr/bin/env python3
"""Render the owned product vector through the unchanged, pinned Health recipe.

Run on the existing build server. Output is a NEW preparation directory, never
an installation. The SVG is the only editable artwork; PNG and PDF are derived.
"""
import argparse
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

RECIPE_REPO = "ForITLLC/for-Health"
RECIPE_COMMIT = "264e03f40dc0fdba818dd6c0aec92dca76b7fa47"
RECIPE_PATH = "ios/scripts/icon_family.py"
RECIPE_SHA256 = "a26587c4081e1d72206d29647b93aaf146353cfb6d02e34a9a507c40da8072d7"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--health-recipe", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    master_path = root / "forit/branding/dictate-glyph.svg"
    master = master_path.read_bytes()
    document = ET.fromstring(master)
    if document.attrib.get("viewBox") != "0 0 256 256":
        parser.error("the canonical product glyph must retain its 256-unit canvas")
    colours = {name: document.attrib[f"data-{name}"]
               for name in ("accent", "ink", "recording", "dock-top", "dock-bottom")}
    if any(len(value) != 7 or value[0] != "#" for value in colours.values()):
        parser.error("each master colour must be a six-digit RGB value")
    for value in colours.values():
        int(value[1:], 16)
    actual_colours = {value for element in document.iter()
                      for key, value in element.attrib.items() if key in ("fill", "stroke") and value != "none"}
    if actual_colours != {colours["accent"]}:
        parser.error("master geometry and declared palette diverged")
    # Refuse an existing output instead of deleting a tree or silently overwriting a prior render.
    args.output.mkdir(parents=True, exist_ok=False)
    recipe_bytes = args.health_recipe.read_bytes() if args.health_recipe else subprocess.run(
        ["gh", "api", "-H", "Accept: application/vnd.github.raw",
         f"repos/{RECIPE_REPO}/contents/{RECIPE_PATH}?ref={RECIPE_COMMIT}"],
        check=True, capture_output=True).stdout
    if sha(recipe_bytes) != RECIPE_SHA256:
        raise ValueError("shared Health renderer differs from the published, reviewed pin")
    recipe_path = args.output / "shared-health-recipe.py"
    recipe_path.write_bytes(recipe_bytes)
    spec = importlib.util.spec_from_file_location("forit_shared_health_recipe", recipe_path)
    recipe = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = recipe
    spec.loader.exec_module(recipe)

    # Preserve shared optical placement, canonical-mark validation, Mac mask and
    # ten slots. Ben explicitly requested the mark on TOP, so the exact shared
    # PNG is inside the master and no duplicate footer mark is added.
    mark = recipe.mark_source()
    images = list(document.iter("{http://www.w3.org/2000/svg}image"))
    if len(images) != 1:
        raise ValueError("the master must contain exactly one canonical ForIT mark")
    prefix = "data:image/png;base64,"
    href = images[0].attrib.get("href", "")
    embedded_mark = base64.b64decode(href.removeprefix(prefix), validate=True)
    if (not href.startswith(prefix) or sha(embedded_mark) != recipe.MARK_SHA256
            or document.attrib.get("data-canonical-mark-sha256") != recipe.MARK_SHA256):
        raise ValueError("embedded top mark differs from canonical ForIT source")
    geometry = "".join(ET.tostring(child, encoding="unicode") for child in document
                       if not child.tag.endswith("title"))
    transform = recipe.placement(geometry, "")
    artwork = (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
               '<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">'
               f'<stop offset="0" stop-color="{colours["dock-top"]}"/>'
               f'<stop offset="1" stop-color="{colours["dock-bottom"]}"/></linearGradient></defs>'
               '<rect width="1024" height="1024" fill="url(#bg)"/>'
               f'<g transform="{transform}">{geometry}</g></svg>')
    icon = recipe.mac_icon(recipe.flat_png(artwork))
    recipe.write_mac_appiconset(icon, args.output / "AppIcon.appiconset")

    pdf = recipe.cairosvg.svg2pdf(bytestring=master)
    (args.output / "DictateGlyph.pdf").write_bytes(pdf)
    recipe.cairosvg.svg2png(bytestring=master, write_to=str(args.output / "glyph-preview.png"),
                          output_width=256, output_height=256)
    outputs = {str(p.relative_to(args.output)): {"sha256": sha(p.read_bytes()), "bytes": p.stat().st_size}
               for p in sorted(args.output.rglob("*")) if p.is_file() and "__pycache__" not in p.parts}
    receipt = {
        "schema": "forit.dictate.app-icon-adoption.v2",
        "state": "RENDERED_PREPARATION_NOT_NATIVE_COMPILE_OR_INSTALL",
        "productMaster": {"owner": "ForITLLC/for-Dictate", "path": str(master_path.relative_to(root)),
                          "sha256": sha(master), "palette": colours},
        "sharedRecipe": {"owner": RECIPE_REPO, "commit": RECIPE_COMMIT,
                         "path": RECIPE_PATH, "sha256": RECIPE_SHA256, "modified": False,
                         "functions": ["placement", "mark_source", "flat_png", "mac_icon", "write_mac_appiconset"]},
        "canonicalMark": {"owner": recipe.MARK_REPO, "commit": recipe.MARK_COMMIT,
                          "path": recipe.MARK_PATH, "sha256": recipe.MARK_SHA256,
                          "placement": "top inside shared product master; no duplicate footer (Ben ba-60ba975ab71f)"},
        "consumer": {"bundleIdentifier": "io.forit.dictate", "shippingPlatform": "macOS",
                     "appIcon": "AppIcon.appiconset"},
        "request": "Ben ba-ee58ec51afeb/ba-60ba975ab71f: remove yellow; ForIT logo on top, colour changes when engaged. Squelch unchanged.",
        "nativeTests": "unrun", "signedDelivery": "unrun", "twoRunDeterminism": "not established",
        "files": outputs,
    }
    (args.output / "provenance.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps({"output": str(args.output), "masterSHA256": sha(master),
                      "pdfSHA256": sha(pdf), "files": len(outputs), "scope": receipt["state"]}))


if __name__ == "__main__":
    main()
