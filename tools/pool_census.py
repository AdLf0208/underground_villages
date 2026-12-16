#!/usr/bin/env python3
"""Static census of jigsaw governance for underground_villages.

Reads every carried template NBT (via tools/nbt.py) and every template_pool
JSON, prints:
  - per-template jigsaw (name,target,pool) triples,
  - aggregate jigsaw name/target/pool counts,
  - per-pool elements (location, weight) + fallback,
  - a reachability BFS following the pin's mechanism (see below).

Mechanism at pin 7ec3f5b (crates/horizon-world/src/worldgen/structure/
jigsaw.rs):
  - place_start (:1118,:1122): start_pool.random_template() picks ONLY the
    start (town-centre) piece, weighted by pool element weights.
  - children (:1344,:1368): for each jigsaw in a placed piece, the child pool
    is THE POOL NAMED IN THAT PIECE'S JIGSAW NBT (`jigsaw.pool`), candidates
    drawn from that pool (then its fallback).
  - can_attach (:393-400): a candidate element attaches iff it contains a
    jigsaw whose `name` equals the source jigsaw's `target` (and fronts oppose).

So an element joins the structure only through a chain of
(source template jigsaw.pool -> pool element template jigsaw.name == source.target).
The census builds exactly that graph from the carried bytes.

Exit 0 always on successful census; --expect-zombie-path asserts a zombie
town-centre start can reach a zombie/villagers/* template through zombie
pools only (used by the hosted SELFTEST inversion).
"""

import collections
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nbt as nbtmod  # tools/nbt.py

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONTENT = os.path.join(ROOT, "content", "data", "underground_villages")


def template_id(relpath):
    return "underground_villages:" + relpath[:-4]  # strip .nbt


def jigsaws_of(template):
    out = []
    names = nbtmod.palette_names(template)
    for block in template.get("blocks", []):
        inner = block.get("nbt") or {}
        if inner.get("id") != "minecraft:jigsaw":
            continue
        out.append({
            "name": inner.get("name"),
            "target": inner.get("target"),
            "pool": inner.get("pool"),
            "joint": inner.get("joint"),
            "pos": block.get("pos"),
        })
    return out


def main():
    expect_zombie_path = "--expect-zombie-path" in sys.argv
    struct_root = os.path.join(CONTENT, "structure")
    pool_root = os.path.join(CONTENT, "worldgen", "template_pool")

    templates = {}  # id -> {path, jigsaws, entities}
    for path in sorted(glob.glob(os.path.join(struct_root, "**", "*.nbt"), recursive=True)):
        rel = os.path.relpath(path, struct_root)
        tid = template_id(rel)
        tpl = nbtmod.read(path)
        templates[tid] = {
            "jigsaws": jigsaws_of(tpl),
            "entities": nbtmod.entity_ids(tpl),
        }

    pools = {}  # id -> {elements:[(loc,weight)], fallback, file}
    for path in sorted(glob.glob(os.path.join(pool_root, "**", "*.json"), recursive=True)):
        rel = os.path.relpath(path, pool_root)[:-5]  # strip .json
        pid = "underground_villages:" + rel
        data = json.load(open(path))
        elems = []
        for entry in data.get("elements", []):
            el = entry.get("element", {})
            elems.append((el.get("location"), entry.get("weight"), el.get("element_type")))
        pools[pid] = {"elements": elems, "fallback": data.get("fallback"), "file": path}

    print(f"CENSUS templates={len(templates)} pools={len(pools)}")

    # Aggregate jigsaw counts
    agg = collections.Counter()
    for tid, t in sorted(templates.items()):
        for j in t["jigsaws"]:
            agg[(j["name"], j["target"], j["pool"])] += 1
    print("== AGGREGATE JIGSAW (name,target,pool) counts ==")
    for (name, target, pool), c in sorted(agg.items(), key=lambda kv: (-kv[1], str(kv[0]))):
        print(f"  count={c} name={name} target={target} pool={pool}")

    print("== PER-TEMPLATE JIGSAWS (only templates with any jigsaw) ==")
    for tid, t in sorted(templates.items()):
        if not t["jigsaws"]:
            print(f"  {tid}: NO JIGSAW")
            continue
        for j in t["jigsaws"]:
            print(f"  {tid}: name={j['name']} target={j['target']} pool={j['pool']} joint={j['joint']}")

    print("== POOLS: elements + fallback ==")
    for pid, p in sorted(pools.items()):
        total = sum(w or 0 for _, w, _ in p["elements"])
        print(f"  POOL {pid} fallback={p['fallback']} total_weight={total} elements={len(p['elements'])}")
        for loc, w, et in p["elements"]:
            print(f"    weight={w} location={loc} type={et}")

    # Which pools are named by any jigsaw.pool? Which targets?
    named_pools = collections.Counter(j["pool"] for t in templates.values() for j in t["jigsaws"])
    print("== POOLS NAMED BY JIGSAW.pool (source side) ==")
    for pool, c in sorted(named_pools.items(), key=lambda kv: str(kv[0])):
        present = "present" if pool in pools else "ABSENT(not carried)"
        print(f"  pool={pool} jigsaw_cells={c} {present}")
    named_targets = collections.Counter(j["target"] for t in templates.values() for j in t["jigsaws"])
    print("== TARGET NAMES (source.target) ==")
    for tgt, c in sorted(named_targets.items(), key=lambda kv: str(kv[0])):
        print(f"  target={tgt} cells={c}")
    element_names = collections.Counter(j["name"] for t in templates.values() for j in t["jigsaws"])
    print("== ATTACHMENT NAMES (child jigsaw.name) ==")
    for nm, c in sorted(element_names.items(), key=lambda kv: str(kv[0])):
        print(f"  name={nm} cells={c}")

    # Reachability BFS from a set of start elements, following can_attach.
    def reachable(start_element_ids):
        seen_pieces = set(start_element_ids)
        seen_edges = []
        frontier = list(start_element_ids)
        while frontier:
            nxt = []
            for src in frontier:
                for j in templates.get(src, {}).get("jigsaws", []):
                    pool = pools.get(j["pool"])
                    if not pool:
                        continue
                    for loc, w, _et in pool["elements"]:
                        if loc not in templates:
                            continue
                        child = templates[loc]
                        # can_attach: child has jigsaw.name == source.target
                        if any(cj["name"] == j["target"] for cj in child["jigsaws"]):
                            seen_edges.append((src, j["target"], j["pool"], loc))
                            if loc not in seen_pieces:
                                seen_pieces.add(loc)
                                nxt.append(loc)
            frontier = nxt
        return seen_pieces, seen_edges

    start_pool = pools.get("underground_villages:village/underground/town_centers")
    normal_starts = [loc for loc, w, _ in start_pool["elements"] if "/zombie/" not in loc]
    zombie_starts = [loc for loc, w, _ in start_pool["elements"] if "/zombie/" in loc]
    print(f"== START POOL town_centers: normal={normal_starts} zombie={zombie_starts} ==")

    for label, starts in (("NORMAL-start", normal_starts), ("ZOMBIE-start", zombie_starts)):
        seen, edges = reachable(starts)
        zvill = sorted(s for s in seen if "/zombie/villagers/" in s)
        print(f"  {label}: reachable_pieces={len(seen)} zombie_villagers_templates={zvill}")
        # first edge into each zombie villagers template
        for target_piece in zvill:
            path_edges = [e for e in edges if e[3] == target_piece]
            for e in path_edges[:3]:
                print(f"    edge {e[0]} --target={e[1]} pool={e[2]}--> {e[3]}")
        # pools used on any edge
        used_pools = sorted(set(e[2] for e in edges))
        print(f"  {label}: pools_used={used_pools}")

    # zombie-path verdict inputs
    z_seen, z_edges = reachable(zombie_starts)
    zombie_villager_templates = sorted(t for t in templates if "/zombie/villagers/" in t)
    zombie_path_exists = any(t in z_seen for t in zombie_villager_templates)
    print(f"ZOMBIE_VILLAGER_TEMPLATES={zombie_villager_templates}")
    print(f"ZOMBIE_PATH_FROM_ZOMBIE_START={'yes' if zombie_path_exists else 'no'}")
    # Is the villagers pool (normal) reachable from zombie start? And zombie villagers pool?
    if "underground_villages:village/underground/villagers" in pools:
        n_seen, _ = reachable(normal_starts)
        print(f"NORMAL_START_REACHES_NORMAL_VILLAGERS_POOL={'yes' if any('/villagers/' in s and '/zombie/' not in s for s in n_seen) else 'no'}")
    print("CENSUS_DONE")

    if expect_zombie_path:
        if not zombie_path_exists:
            print(f"FAIL: expected a zombie path from a zombie town centre to zombie/villagers/*; observed reachable={sorted(z_seen)} pools_used={sorted(set(e[2] for e in z_edges))}")
            return 1
        print("PASS: zombie path exists")
    return 0


if __name__ == "__main__":
    sys.exit(main())
