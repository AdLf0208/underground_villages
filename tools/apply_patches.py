#!/usr/bin/env python3
"""The two hand rewrites the raw carry cannot make, applied idempotently.

`horizon-port-pack carry` maps a library's worldgen types to vanilla's, but it
cannot know a mod's *own* registered codecs. Underground Villages 4.0.3 uses
exactly one of those, and it also predates 26.3's `chain` -> `iron_chain`
rename. Both are target-version rewrites, which the campaign allows; every one
is listed in `notes.md` and re-checked by `tools/verify_content.py`.

1. `worldgen/structure/underground_village.json`
   `start_height` is `{"type": "underground_villages:constant"}` — a
   `HeightProviderType` registered in Java (`height/ConfigHeight.java`) whose
   `sample()` returns the `Generation.yLevel` config value, default **-20**
   (`UndergroundConfigForge.java:16`). 26.3 has no such type and the structure
   registry refuses the whole bundle on an unknown height provider, so it
   becomes vanilla's `minecraft:constant` with `{"absolute": -20}` — the same
   number the mod samples by default.

2. `data/underground_villages/structure/**/*.nbt`
   Three templates carry a `minecraft:chain` palette cell. 26.3 renamed the
   block to `minecraft:iron_chain`, and the template reader turns an unknown id
   into air, so the chain would silently disappear. The patch replaces the
   length-prefixed NBT string where it stands (`0x000f` + `minecraft:chain` ->
   `0x0014` + `minecraft:iron_chain`) and re-gzips: a byte substitution, not a
   re-encode, so every other byte of the template is untouched.

3. `structure/village/underground/houses/small_house_1.nbt` (bat attributes)
   The jar template carries two Forge-only attribute ids (PR #1860 review):
   `forge:entity_gravity` base 0.08 and `forge:step_height_addition` base 0.0.
   26.3 has no Forge attributes; its vanilla equivalents are
   `minecraft:gravity` (default 0.08) and `minecraft:step_height`
   (default 0.6). The patch converts the ids by length-prefixed byte
   substitution and, for step height, the base double 0.0 -> 0.6, because
   the Forge value was *additive* on vanilla's 0.6 while the vanilla
   attribute is absolute. Intended values are unchanged; every other byte
   of the template is untouched, and the result is re-gzipped.

    python3 tools/apply_patches.py --content content --jar <jar>
"""

import argparse
import gzip
import json
import struct
import sys
import zipfile
from pathlib import Path

STRUCTURE = "data/underground_villages/worldgen/structure/underground_village.json"
CHAIN = b"minecraft:chain"
IRON_CHAIN = b"minecraft:iron_chain"
FORGE_GRAVITY = b"forge:entity_gravity"
VANILLA_GRAVITY = b"minecraft:gravity"
FORGE_STEP = b"forge:step_height_addition"
VANILLA_STEP = b"minecraft:step_height"
FORGE_TEMPLATE = "data/underground_villages/structure/village/underground/houses/small_house_1.nbt"
#: 1.21.1's config default, and the value the port adopts.
START_HEIGHT = {"type": "minecraft:constant", "value": {"absolute": -20}}


def patch_structure(content: Path) -> str:
    """Rewrite `start_height`; returns 'rewritten' or 'already patched'."""
    path = content / STRUCTURE
    document = json.loads(path.read_text(encoding="utf-8"))
    current = document.get("start_height")
    if current == START_HEIGHT:
        return "already patched"
    if current != {"type": "underground_villages:constant"}:
        raise SystemExit(f"{path}: unexpected start_height {current!r}")
    # Rebuild in the file's own key order so the diff is one line.
    document["start_height"] = START_HEIGHT
    path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    return "rewritten"


def patch_templates(content: Path) -> list:
    """Rewrite the chain palette cells; returns the templates touched."""
    touched = []
    for path in sorted(content.glob("data/underground_villages/structure/**/*.nbt")):
        raw = gzip.decompress(path.read_bytes())
        if CHAIN not in raw and IRON_CHAIN not in raw:
            continue
        if IRON_CHAIN in raw:
            continue
        # The NBT string is `u16 length` + bytes; a longer name needs a new
        # length, so substitute both halves together.
        old = bytes([0x00, len(CHAIN)]) + CHAIN
        new = bytes([0x00, len(IRON_CHAIN)]) + IRON_CHAIN
        if raw.count(old) != 1:
            raise SystemExit(f"{path}: {raw.count(old)} chain strings, expected 1")
        rewritten = raw.replace(old, new)
        path.write_bytes(gzip.compress(rewritten, mtime=0))
        touched.append(str(path.relative_to(content)))
    return touched


def _len_prefixed(value: bytes) -> bytes:
    return bytes([0, len(value)]) + value


def patch_forge_attributes(content: Path) -> list:
    """Convert the bat's Forge-only attributes in small_house_1; idempotent.

    Returns the templates touched. Raises if a Forge id appears anywhere
    other than the one expected template, or with an unexpected count/base.
    """
    touched = []
    for path in sorted(content.glob("data/underground_villages/structure/**/*.nbt")):
        raw = gzip.decompress(path.read_bytes())
        if b"forge:" not in raw:
            continue
        relative = str(path.relative_to(content))
        if relative != FORGE_TEMPLATE:
            raise SystemExit(f"{path}: unexpected Forge-only id outside {FORGE_TEMPLATE}")
        if raw.count(_len_prefixed(FORGE_GRAVITY)) != 1:
            raise SystemExit(f"{path}: expected exactly 1 forge:entity_gravity")
        rewritten = raw.replace(_len_prefixed(FORGE_GRAVITY),
                                  _len_prefixed(VANILLA_GRAVITY))
        old_step = (_len_prefixed(FORGE_STEP) + b"\x06\x00\x04base"
                    + struct.pack(">d", 0.0))
        new_step = (_len_prefixed(VANILLA_STEP) + b"\x06\x00\x04base"
                    + struct.pack(">d", 0.6))
        if rewritten.count(old_step) != 1:
            raise SystemExit(f"{path}: expected exactly 1 forge:step_height_addition base 0.0")
        rewritten = rewritten.replace(old_step, new_step)
        if b"forge:" in rewritten:
            raise SystemExit(f"{path}: a Forge-only id remains after conversion")
        path.write_bytes(gzip.compress(rewritten, mtime=0))
        touched.append(relative)
    return touched


def jar_licence(jar: Path) -> dict:
    """The licence the jar itself declares, so the record cites the file."""
    with zipfile.ZipFile(jar) as archive:
        manifest = archive.read("META-INF/neoforge.mods.toml").decode("utf-8")
    fields = {}
    section = None
    for line in manifest.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[[") or line.startswith("["):
            section = line
            continue
        if section not in (None, "[[mods]]") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        if key.strip() in ("license", "authors", "modId", "version", "displayName"):
            fields[key.strip()] = value.strip().strip('"')
    return fields


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--content", required=True, type=Path)
    parser.add_argument("--jar", type=Path, help="the source jar, for the licence line")
    args = parser.parse_args(argv)

    structure = patch_structure(args.content)
    templates = patch_templates(args.content)
    forge_templates = patch_forge_attributes(args.content)
    report = {
        "start_height": structure,
        "templates_rewritten": templates,
        "forge_attributes_rewritten": forge_templates,
    }
    if args.jar:
        report["jar_licence"] = jar_licence(args.jar)
    print(json.dumps(report, indent=1))
    if structure == "rewritten":
        print("start_height: underground_villages:constant -> minecraft:constant absolute -20")
    for name in templates:
        print(f"chain -> iron_chain: {name}")
    for name in forge_templates:
        print(f"forge attributes -> minecraft:gravity/step_height: {name}")
    if structure == "already patched" and not templates and not forge_templates:
        print("nothing to do: the content already carries all rewrites")
    return 0


if __name__ == "__main__":
    sys.exit(main())
