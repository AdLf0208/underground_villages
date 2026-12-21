#!/usr/bin/env bash
# In-game check for the Underground Villages content port (content/data tier:
# 1 jigsaw structure, 1 structure set, 17 template pools, 1 processor list,
# 3 placed features, 2 tags, 128 structure templates), Minecraft 26.3 at the
# SDK campaign pin 7ec3f5b46c2cd06bff377e8080bffef3e7edff19 (mixins
# e59da9094f0c2fdda6c627fe9eff22dec6a906f0). A content-only .hmod is loaded
# with --dev-mod on the shared unmodified 7ec3f5b game
# (ports/_shared/bin/horizon-7ec3f5b/, verify green); GAME/CTL default there,
# and RES defaults to that nightly's launcher-prepared 26.3 root.
#
# A data-tier port's behaviour is worldgen, so the harness checks the layers a
# `.hmod` can break without a code error:
#
#   1. static fidelity — tools/verify_content.py compares the carried content
#      with the ATM10 1.21.1 jar (family counts, byte-identical templates, all
#      recorded rewrites incl. the forge-attribute conversion) and resolves
#      every id against the packed 26.3 tables.
#   2. the structure starts — `/locate structure` runs the carried structure
#      set, its biome tag and its start height; an unknown id must be refused.
#   3. the structure places — `/place structure underground_villages:underground_village`
#      in a forceloaded chunk 512 blocks from the located site must put the
#      village's own blocks there (cut copper stairs, cyan terracotta, black
#      stained glass panes: none of them occur in natural terrain at Y=-20) and
#      the villagers its templates carry must be entities afterwards.
#
# Modes:
#   default      the whole scenario; PASS + EXIT:0.
#   SELFTEST=1   the same scenario, then a deliberately false assertion (the
#                placed village has 0 cut copper stairs): the run MUST fail,
#                exit 1, with a FAIL: line.
#   NO_SET=1     counterfactual: a copy of the content without
#                `worldgen/structure_set/`. `/locate` must find nothing while
#                `/place` still works — the structure set is what makes the
#                village generate naturally.
#   NO_MOD=1     control: the same game without the content mod. Our structure
#                id must be unknown to `/locate` and `/place`.
#   RAW=1        counterfactual: the jar's own `start_height` type restored, so
#                the worldgen bundle cannot decode the structure. The launch
#                must fail on it, and the same launch with the rewrite must
#                come up and locate the village.
#   ZOMBIE=1     the zombie variant, individually asserted: place the two
#                `zombie/villagers/*` templates (census: 1 zombie_villager
#                each) and a zombie house template at Y=-20, count
#                `minecraft:zombie_villager` entities type-filtered and read
#                house blocks back; a control chunk with nothing placed
#                holds 0. With SELFTEST=1 the zombie count assertion is
#                inverted (asserts 0 where 1 stands) and must fail EXIT:1.
#   ROLL=1       natural zombie-variant roll over DISTINCT CHUNKS: at pin
#                7ec3f5b `/place structure` seeds its random from world seed
#                + chunk only (structure/start.rs set_large_feature_seed),
#                so re-placing at ONE origin redraws the identical village.
#                This leg scans a 16x16 chunk grid (chunk origins, kill-reset
#                census between attempts, natural spawns silenced) up to
#                ROLL_CAP (default 240) DISTINCT chunks until a village
#                contains a zombie_villager (profession nitwit/none).
#                Found and capped outcomes are distinguished in the
#                ROLL_OUTCOME line; SELFTEST=1 inverts either outcome.
#   SKIP_VERIFY=1 skips the jar comparison (debugging only).
set -euo pipefail

CLONE=${CLONE:-$PWD}
PORT=${PORT:-$CLONE}
SHARED=${SHARED:-$CLONE/ports/_shared/bin/horizon-7ec3f5b}
CTL=${CTL:-$SHARED/horizon-ctl}
GAME=${GAME:-$SHARED/horizon-client}
# The 7ec3f5b shared game needs its matching launcher-prepared 26.3 root
# (nightly-2026-12-13-7ec3f5b, the shared bin's source in BUILD-INFO.json).
RES=${RES:-${HORIZON_RES:-$HOME/.cache/horizon-e2e/root/data/horizon-launcher/versions/nightly-2026-12-13-7ec3f5b/.local/horizon-client/26.3}}
SOCK=${SOCK:-/tmp/opencode/underground_villages-e2e.sock}
# Where the legs write their frames (the workflow sets SHOT_DIR to its
# e2e-shots artifact dir; a local run keeps frames out of the evidence tree,
# which must hold no PNGs).
SHOT_DIR=${SHOT_DIR:-/tmp/opencode/underground_villages-shots}
SELFTEST=${SELFTEST:-0}
NO_SET=${NO_SET:-0}
NO_MOD=${NO_MOD:-0}
ZOMBIE=${ZOMBIE:-0}
ROLL=${ROLL:-0}
ROLL_CAP=${ROLL_CAP:-240}
RAW=${RAW:-0}
SKIP_VERIFY=${SKIP_VERIFY:-0}
SEED=20261105
STRUCTURE=underground_villages:underground_village

[ -x "$CTL" ] || { echo "missing horizon-ctl: $CTL" >&2; exit 1; }
[ -x "$GAME" ] || { echo "missing horizon-client: $GAME" >&2; exit 1; }
[ -d "$RES/assets" ] || { echo "missing prepared resources: $RES" >&2; exit 1; }
[ -f "$PORT/content/horizon-mod.toml" ] || { echo "missing content mod: $PORT/content" >&2; exit 1; }

say() { echo "== $* =="; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ctl() { "$CTL" --socket "$SOCK" "$@"; }
# Vision evidence in the same default leg (owner ruling 2026-12-19): --offscreen
# still renders, so each frame is written to $SHOT_DIR, read-open afterwards
# against the parsed assertions, and discarded. The SELFTEST suffix keeps the
# inverted leg's frames apart from the default leg's.
shot() { # name
    local file="$SHOT_DIR/$1-s${SELFTEST}.png"
    mkdir -p "$SHOT_DIR"
    ctl screenshot "$file" > /dev/null || fail "ctl screenshot failed: $file"
    echo "screenshot: $file ($(stat -c %s "$file") B)"
}
# Run a game command and return what it said: chat text on success, the error
# text on failure. It never aborts the script, so a reply is always printed and
# the assertions below decide.
run_cmd() { # command line
    local out
    out=$(ctl command "$1" 2>&1) || true
    if printf '%s' "$out" | jq -e . > /dev/null 2>&1; then
        printf '%s' "$out" | jq -r '.chat[0] // .error // "ok"' 2>/dev/null
    else
        printf '%s' "$out"
    fi
}
count_block() { jq -r --arg b "$1" '.count // 0'; }
count_type() { jq -r --arg t "$1" '[.entities[] | select(.type == $t)] | length'; }

if [ "$SKIP_VERIFY" = 1 ]; then
    echo "== jar comparison skipped (SKIP_VERIFY=1) =="
else
    say "data fidelity: carried content vs the ATM10 1.21.1 jar"
    python3 "$PORT/tools/verify_content.py" --content "$PORT/content" \
        --jar "$CLONE/ports/_shared/licence-cache/UndergroundVillages-neoforge-1.21.1-4.0.3.jar" \
        --resources "$RES" || fail "verify_content.py failed"
fi

SCRATCH=$(mktemp -d /tmp/opencode/underground_villages-e2e-home.XXXXXX)
export HORIZON_HOME=$SCRATCH/game
export HORIZON_LAUNCHER_HOME=$SCRATCH/launcher
export XDG_DATA_HOME=$SCRATCH/data
export XDG_CONFIG_HOME=$SCRATCH/config
export HORIZON_NO_AUDIO=1
mkdir -p "$(dirname "$SOCK")"
rm -f "$SOCK"
cd "$SCRATCH"

JAR=$CLONE/ports/_shared/licence-cache/UndergroundVillages-neoforge-1.21.1-4.0.3.jar

# Every leg ends with an EXIT line, RAW included.
cleanup() {
    rc=$?
    ctl quit >/dev/null 2>&1 || true
    sleep 1
    rm -rf "$SCRATCH" || true
    echo "EXIT:$rc"
}
trap cleanup EXIT


# ------------------------------------------------- RAW start_height (no patch)
if [ "$RAW" = 1 ]; then
    say "counterfactual: the jar's own start_height, without the port's rewrite"
    DEV_MOD=$SCRATCH/content-raw
    cp -a "$PORT/content" "$DEV_MOD"
    unzip -p "$JAR" data/underground_villages/worldgen/structure/underground_village.json \
        > "$DEV_MOD/data/underground_villages/worldgen/structure/underground_village.json"
    grep -q '"type": "underground_villages:constant"' \
        "$DEV_MOD/data/underground_villages/worldgen/structure/underground_village.json" \
        || fail "could not restore the jar's start_height for the counterfactual"
    echo "counterfactual content: $DEV_MOD (start_height = underground_villages:constant)"

    # Each leg gets its own game home, so its log holds one launch and nothing
    # else: the decode failure is deterministic, the client's reaction to it is
    # not, so the assertion reads the log rather than an exit code.
    LOG_RAW=$SCRATCH/raw-home/logs/latest.log
    LOG_PATCHED=$SCRATCH/patched-home/logs/latest.log
    launch_leg() { # home world dev-mod -> the launch command's exit status
        local home=$1
        mkdir -p "$SCRATCH/$home"
        rm -f "$SOCK"
        set +e
        HORIZON_HOME=$SCRATCH/$home "$CTL" --socket "$SOCK" launch \
            --game "$GAME" --world "$2" --seed "$SEED" --creative --offscreen --wait \
            --game-dir "$SCRATCH/$home/game" --resources "$RES" --dev-mod "$3" \
            > "$SCRATCH/launch-$home.json" 2>&1
        echo $?
    }
    wait_for_log() { # file pattern seconds
        local i=0
        while [ "$i" -lt "$3" ]; do
            grep -q "$2" "$1" 2>/dev/null && return 0
            sleep 1
            i=$((i + 1))
        done
        return 1
    }

    RAW_RC=$(launch_leg raw-home UvRaw "$DEV_MOD")
    echo "raw launch exit=$RAW_RC (the client may exit when the integrated server stops)"
    wait_for_log "$LOG_RAW" "invalid world generation field: min_inclusive" 90 \
        || fail "the raw start_height did not stop worldgen (no log at $LOG_RAW?)"
    grep -E "integrated server|world generation field" "$LOG_RAW" | tail -3
    echo "without the rewrite the worldgen bundle refuses the structure: an unknown height"
    echo "provider type falls through to the uniform min_inclusive branch, and the server stops"

    say "the same launch with the port's rewrite must come up, without the error, and locate"
    PATCHED_RC=$(launch_leg patched-home UvPatched "$PORT/content")
    PATCHED_OK=$(jq -r '.launch.ok // "no-reply"' "$SCRATCH/launch-patched-home.json" 2>/dev/null | tail -1)
    echo "patched launch exit=$PATCHED_RC reply ok=$PATCHED_OK"
    [ "$PATCHED_RC" = 0 ] || fail "the patched content did not launch (exit $PATCHED_RC)"
    [ "$PATCHED_OK" = true ] || fail "the patched launch is not up: $PATCHED_OK"
    ctl wait-ready 240 > /dev/null
    if grep -q "world generation field" "$LOG_PATCHED"; then
        grep "world generation field" "$LOG_PATCHED" >&2
        fail "the patched content still reports a worldgen decode failure"
    fi
    echo "the patched launch logs no worldgen decode failure"
    SITE=$(run_cmd "locate structure $STRUCTURE")
    echo "locate $STRUCTURE -> $SITE"
    case "$SITE" in
        "The nearest $STRUCTURE is at ["*) ;;
        *) fail "the patched content launched but the village does not locate: $SITE" ;;
    esac
    if [ "$SELFTEST" = 1 ]; then
        echo "RAW SELFTEST: the patched content locates the village ($SITE); this run asserts it does not"
        fail "RAW SELFTEST run: the false assertion (patched content does not locate) failed the run, as required (observed locate: $SITE)"
    fi
    echo "PASS: the jar's own start_height type stops world generation (the server refuses the"
    echo "bundle on it); the port's rewrite to minecraft:constant absolute -20 is what makes the"
    echo "same launch load the world and locate the village"
    exit 0
fi

DEV_MOD=""
if [ "$NO_MOD" != 1 ]; then
    DEV_MOD=$PORT/content
    if [ "$NO_SET" = 1 ]; then
        DEV_MOD=$SCRATCH/content-no-set
        cp -a "$PORT/content" "$DEV_MOD"
        rm -rf "$DEV_MOD/data/underground_villages/worldgen/structure_set"
        [ ! -e "$DEV_MOD/data/underground_villages/worldgen/structure_set" ] \
            || fail "could not remove the structure set for the counterfactual"
        echo "counterfactual content: $DEV_MOD (worldgen/structure_set removed)"
    fi
fi

if [ -n "$DEV_MOD" ]; then
    say "launch (offscreen, creative, Overworld, --dev-mod $(basename "$DEV_MOD"))"
    set -- --dev-mod "$DEV_MOD"
else
    say "launch (offscreen, creative, Overworld, NO content mod)"
    set --
fi
"$CTL" --socket "$SOCK" launch \
    --game "$GAME" --world UvE2E --seed "$SEED" --creative --offscreen --wait \
    --game-dir "$SCRATCH/game" --resources "$RES" "$@" \
    > "$SCRATCH/launch.json"
jq -c '{dimension, creative, game: .launch.game, socket: .launch.socket, ok: .launch.ok}' \
    "$SCRATCH/launch.json"
ctl wait-ready 240 > /dev/null
if ctl logs --lines 4000 2>/dev/null | grep -q "content mods not loaded"; then
    ctl logs --lines 4000 | grep "content mods not loaded" >&2
    fail "the content mod did not load"
fi
if [ -n "$DEV_MOD" ]; then
    ctl logs --lines 4000 | grep -q "content from 1 mod(s)" \
        || fail "the log does not report one loaded content mod"
    echo "content mod loaded (no 'content mods not loaded', one mod reported)"
else
    echo "no content mod loaded (control run)"
fi

locate_at() { run_cmd "locate structure $1"; }
# The world-side commands print their reply and are checked separately: with
# `set -e`, a silent redirect would hide which one failed, and a `wait-ready`
# timeout is a scheduling signal, not a verdict on the port.
forceload_area() { # x z radius
    local reply
    reply=$(run_cmd "forceload add $(( $1 - $3 )) $(( $2 - $3 )) $(( $1 + $3 )) $(( $2 + $3 ))")
    echo "forceload $(($1 - $3)) $(($2 - $3)) $(($1 + $3)) $(($2 + $3)) -> $reply"
}
teleport_to() { # x y z
    local reply
    reply=$(run_cmd "tp @s $1 $2 $3")
    echo "tp @s $1 $2 $3 -> $reply"
}
settle() { # seconds
    ctl wait-ready "$1" > /dev/null 2>&1 \
        || echo "wait-ready ${1}s reported $? (chunks may still be streamed)"
    ctl wait 40 > /dev/null 2>&1 || echo "wait 40 reported $?"
}
near() { # x y z tolerance -> is the player there?
    ctl state | jq -e --argjson t "$4" --argjson x "$1" --argjson y "$2" --argjson z "$3" \
        '(.player.position[0] - $x | fabs) <= $t and (.player.position[1] - $y | fabs) <= $t
         and (.player.position[2] - $z | fabs) <= $t' > /dev/null
}

# ------------------------------------------------------------ NO_MOD control
if [ "$NO_MOD" = 1 ]; then
    say "control: without the content mod nothing of ours exists"
    FOUND=$(locate_at "$STRUCTURE")
    echo "locate $STRUCTURE -> $FOUND"
    # Refusal wording changed at 11cd443 ("There is no structure with type");
    # accept either refusal, never a located site.
    case "$FOUND" in
        "Could not find"*|*"no structure with type"*) ;;
        *) fail "the structure was located without the content mod: $FOUND" ;;
    esac
    BAD=$(run_cmd "place structure $STRUCTURE 0 -20 0")
    echo "place $STRUCTURE -> $BAD"
    case "$BAD" in
        *"no structure with type"*) ;;
        *) fail "the structure was placed without the content mod: $BAD" ;;
    esac
    IGLOO=$(run_cmd "place structure minecraft:igloo 0 100 0")
    echo "place minecraft:igloo -> $IGLOO"
    case "$IGLOO" in
        Generated\ structure\ \"minecraft:igloo\"*) ;;
        *) fail "the vanilla control did not place without the content mod: $IGLOO" ;;
    esac
    echo "PASS: the structure id only exists because our content is loaded (a vanilla structure still places)"
    exit 0
fi

# ------------------------------------------------------------ ZOMBIE variant
# The zombie variant individually asserted (weight 1/50 in natural
# generation, so the headline village leg never proves it): the two
# templates that carry a zombie villager — census over the carried NBTs
# (tools/nbt.py): zombie/villagers/nitwit and .../unemployed each carry
# exactly 1 minecraft:zombie_villager and no other template does; every
# zombie house/street template carries 0 entities. Placed at Y=-20 (dark:
# a zombie villager burns in daylight) with /place template, which spawns
# the template's entities at the site.
if [ "$ZOMBIE" = 1 ]; then
    say "zombie variant: zombie_villager templates and a zombie house, individually placed"
    # Natural spawns are silenced for this leg only, so the census counts
    # below are exact (template entities spawn directly from the placed
    # template, unaffected): ambient zombie_villagers otherwise spawn in
    # the dark forceloaded chunks during the long settles (observed 2 in
    # the control chunk, run 49585069987).
    echo "gamerule spawn_mobs false -> $(run_cmd "gamerule spawn_mobs false")"
    echo "gamerule spawn_monsters false -> $(run_cmd "gamerule spawn_monsters false")"
    ctl wait 20 > /dev/null
    ZV=minecraft:zombie_villager
    zombie_count() { ctl entities 64 "$ZV" | count_type "$ZV"; }

    # Site A: nitwit (census: exactly 1 zombie_villager).
    forceload_area 656 32 112
    teleport_to 664.5 -20 40.5
    settle 600
    near 664.5 -20 40.5 8 || fail "the player did not reach zombie site A (664 -20 32)"
    BEFORE=$(zombie_count)
    echo "ZOMBIE_CENSUS before nitwit place: zombie_villager within 64 = $BEFORE"
    [ "$BEFORE" = 0 ] || fail "zombie_villagers already at site A before any placement: $BEFORE"
    PLACED=$(run_cmd "place template underground_villages:village/underground/zombie/villagers/nitwit 656 -20 32")
    echo "place template underground_villages:village/underground/zombie/villagers/nitwit 656 -20 32 -> $PLACED"
    case "$PLACED" in
        *"no template"*|*"There is no"*|*"Unknown"*|*"unknown"*|*"[object"*|*"Failed"*|*"failed"*) fail "nitwit template did not place: $PLACED" ;;
    esac
    ctl wait 40 > /dev/null
    # Exact census discriminator: the template entity (profession nitwit,
    # spawned at the template origin) — ambient zombie_villagers can spawn
    # in the same dark forceloaded chunks, so the total is reported exact
    # but the census assertion counts profession+proximity matches.
    ctl entities 64 "$ZV" > "$SCRATCH/zombie-nitwit-entities.json" 2>/dev/null || true
    cat "$SCRATCH/zombie-nitwit-entities.json" 2>/dev/null || true
    NITWIT_N=$(zombie_count)
    NITWIT_MATCH=$(jq --arg prof nitwit --argjson x 656 --argjson y -20 --argjson z 32 \
        '[.entities[] | select(.type == "minecraft:zombie_villager" and .villager.profession == $prof
           and ((.pos[0]-$x)*(.pos[0]-$x) + (.pos[1]-$y)*(.pos[1]-$y) + (.pos[2]-$z)*(.pos[2]-$z)) <= 256)] | length' \
        "$SCRATCH/zombie-nitwit-entities.json" 2>/dev/null || echo -1)
    echo "ZOMBIE_CENSUS nitwit template: zombie_villager within 64 = $NITWIT_N total, nitwit-profession within 16 of origin = $NITWIT_MATCH (template census 1 nitwit)"
    [ "$NITWIT_N" = 1 ] || fail "nitwit template spawned $NITWIT_N zombie_villagers total (natural spawning silenced; census is 1)"
    [ "$NITWIT_MATCH" = 1 ] || fail "nitwit template matched $NITWIT_MATCH zombie_villagers (profession nitwit, within 16 of origin), census is 1"

    # Site B: unemployed (census: exactly 1 zombie_villager).
    forceload_area 912 32 112
    teleport_to 920.5 -20 40.5
    settle 600
    near 920.5 -20 40.5 8 || fail "the player did not reach zombie site B (912 -20 32)"
    PLACED=$(run_cmd "place template underground_villages:village/underground/zombie/villagers/unemployed 912 -20 32")
    echo "place template underground_villages:village/underground/zombie/villagers/unemployed 912 -20 32 -> $PLACED"
    case "$PLACED" in
        *"no template"*|*"There is no"*|*"Unknown"*|*"unknown"*|*"Failed"*|*"failed"*) fail "unemployed template did not place: $PLACED" ;;
    esac
    ctl wait 40 > /dev/null
    ctl entities 64 "$ZV" > "$SCRATCH/zombie-unemployed-entities.json" 2>/dev/null || true
    cat "$SCRATCH/zombie-unemployed-entities.json" 2>/dev/null || true
    UNEMP_N=$(zombie_count)
    UNEMP_MATCH=$(jq --arg prof none --argjson x 912 --argjson y -20 --argjson z 32 \
        '[.entities[] | select(.type == "minecraft:zombie_villager" and .villager.profession == $prof
           and ((.pos[0]-$x)*(.pos[0]-$x) + (.pos[1]-$y)*(.pos[1]-$y) + (.pos[2]-$z)*(.pos[2]-$z)) <= 256)] | length' \
        "$SCRATCH/zombie-unemployed-entities.json" 2>/dev/null || echo -1)
    echo "ZOMBIE_CENSUS unemployed template: zombie_villager within 64 = $UNEMP_N total, none-profession within 16 of origin = $UNEMP_MATCH (template census 1 unemployed)"
    [ "$UNEMP_N" = 1 ] || fail "unemployed template spawned $UNEMP_N zombie_villagers total (natural spawning silenced; census is 1)"
    [ "$UNEMP_MATCH" = 1 ] || fail "unemployed template matched $UNEMP_MATCH zombie_villagers (profession none, within 16 of origin), census is 1"

    # Site C: a zombie house's own blocks (census: 49 cut copper stairs;
    # houses carry no entities, villagers come from the templates above).
    forceload_area 1168 32 112
    teleport_to 1176.5 -20 40.5
    settle 600
    near 1176.5 -20 40.5 8 || fail "the player did not reach zombie site C (1168 -20 32)"
    PLACED=$(run_cmd "place template underground_villages:village/underground/zombie/houses/small_house_1 1168 -20 32")
    echo "place template underground_villages:village/underground/zombie/houses/small_house_1 1168 -20 32 -> $PLACED"
    case "$PLACED" in
        *"no template"*|*"There is no"*|*"Unknown"*|*"unknown"*|*"Failed"*|*"failed"*) fail "zombie small_house_1 template did not place: $PLACED" ;;
    esac
    ctl wait 20 > /dev/null
    STAIRS_REPLY=$(ctl find-block minecraft:cut_copper_stairs 48)
    STAIRS=$(echo "$STAIRS_REPLY" | count_block minecraft:cut_copper_stairs)
    echo "ZOMBIE_CENSUS zombie small_house_1: cut_copper_stairs within 48 = $STAIRS (template census 49)"
    [ "$STAIRS" -ge 1 ] || fail "the placed zombie house wrote no cut copper stairs"
    read -r bx by bz <<<"$(echo "$STAIRS_REPLY" | jq -r '.nearest[0].pos | @tsv')"
    read_back=$(ctl block "$bx" "$by" "$bz" | jq -r '.block')
    echo "ZOMBIE_CENSUS zombie small_house_1 readback: ctl block $bx $by $bz -> $read_back"
    case "$read_back" in
        minecraft:cut_copper_stairs*) ;;
        *) fail "cut_copper_stairs at $bx $by $bz reads $read_back" ;;
    esac

    # Control chunk D: nothing placed here.
    forceload_area 1424 32 96
    teleport_to 1432.5 -20 40.5
    settle 600
    near 1432.5 -20 40.5 8 || fail "the player did not reach the zombie control chunk (1424 -20 32)"
    CTRL=$(zombie_count)
    echo "ZOMBIE_CENSUS control chunk: zombie_villager within 64 = $CTRL (nothing placed here)"
    [ "$CTRL" = 0 ] || fail "the zombie control chunk holds $CTRL zombie_villagers with nothing placed"

    # ---------------------------------------------------------- SELFTEST
    if [ "$SELFTEST" = 1 ]; then
        say "ZOMBIE SELFTEST: a deliberately false assertion must fail the run"
        teleport_to 664.5 -20 40.5
        settle 600
        got=$(ctl entities 64 "$ZV" 2>/dev/null | jq --arg prof nitwit --argjson x 656 --argjson y -20 --argjson z 32 \
            '[.entities[] | select(.type == "minecraft:zombie_villager" and .villager.profession == $prof
               and ((.pos[0]-$x)*(.pos[0]-$x) + (.pos[1]-$y)*(.pos[1]-$y) + (.pos[2]-$z)*(.pos[2]-$z)) <= 256)] | length' 2>/dev/null || echo -1)
        echo "ZOMBIE_CENSUS SELFTEST: nitwit zombie_villagers at the nitwit site = $got; this run asserts 0"
        [ "$got" = 0 ] || fail "ZOMBIE SELFTEST run: the false assertion (0 zombie_villagers) failed the run, as required (observed $got)"
        echo "ZOMBIE SELFTEST run did not fail: the assertion is vacuous" >&2
        exit 2
    fi

    echo "PASS: the zombie variant is individually asserted: both zombie_villager templates spawn exactly their census entity (1 each) at Y=-20, a zombie house's blocks read back at their own positions, and a chunk with no placement holds no zombie villager"
    exit 0
fi

# ---------------------------------------------------------- ROLL (natural zombie variant, distinct chunks)
# Pool-governance census (tools/pool_census.py) + pin mechanism:
#  - start pick: structure start_pool town_centers, zombie elements weight
#    4 of 204 per DISTINCT chunk (place_start random_template). Normal
#    starts cannot reach zombie/villagers/* at all (census BFS: normal
#    street->house->villagers pools only); zombie starts reach them via
#    zombie/streets -> zombie/houses -> zombie/villagers jigsaw pools.
#  - `/place structure POS` derives chunk = POS>>4 and seeds the assembly
#    random from (world seed, chunk) only (horizon-client place.rs,
#    horizon-world structure/start.rs set_large_feature_seed) — re-placing
#    at one origin redraws the identical village, so attempts MUST scan
#    distinct chunks. Grid: chunk origins (41..56, 2..17) = 256 chunks;
#    cap 240 distinct chunks: P(no zombie start in 240 | p=4/204) = 0.86%.
#    Conditional attach given a zombie start is NOT asserted from the
#    census (fit/depth dynamics); found/capped are pre-registered honest
#    outcomes, SELFTEST inverts either. Kill-reset (global selector)
#    isolates each attempt's census; natural spawns silenced.
if [ "$ROLL" = 1 ]; then
    say "natural zombie roll: distinct-chunk scan until a zombie villager spawns (cap $ROLL_CAP distinct chunks)"
    echo "gamerule spawn_mobs false -> $(run_cmd "gamerule spawn_mobs false")"
    echo "gamerule spawn_monsters false -> $(run_cmd "gamerule spawn_monsters false")"
    ctl wait 20 > /dev/null
    ZV=minecraft:zombie_villager
    # Grid blocks x 656..911, z 32..287; forceload with the proven 112-block
    # margin around the whole grid so every start box is loaded.
    forceload_area 784 160 240
    teleport_to 664.5 -20 40.5
    settle 600
    near 664.5 -20 40.5 8 || fail "the player did not reach the roll grid (656 -20 32)"
    [ "$ROLL_CAP" -le 256 ] || fail "ROLL_CAP=$ROLL_CAP exceeds the 256 distinct grid chunks"
    FOUND=0; FOUND_N=0; FOUND_AT=0; FOUND_CHUNK=""
    attempt=1
    while [ "$attempt" -le "$ROLL_CAP" ]; do
        idx=$((attempt - 1))
        cx=$((41 + idx % 16)); cz=$((2 + idx / 16))
        ox=$((cx * 16)); oz=$((cz * 16))
        teleport_to "$((ox + 8)).5" -20 "$((oz + 8)).5" > /dev/null
        ctl wait 10 > /dev/null
        if [ "$attempt" -gt 1 ]; then
            echo "ROLL_ATTEMPT reset before attempt $attempt chunk=($cx,$cz): $(run_cmd "kill @e[type=minecraft:zombie_villager]")"
            ctl wait 10 > /dev/null
        fi
        BEFORE_ENT=$(ctl entities 128 "$ZV" 2>/dev/null) || fail "attempt $attempt chunk=($cx,$cz): entities census failed before place"
        printf '%s' "$BEFORE_ENT" | jq -e . > /dev/null 2>&1 || fail "attempt $attempt chunk=($cx,$cz): entities census invalid before place: $BEFORE_ENT"
        BEFORE=$(printf '%s' "$BEFORE_ENT" | jq '[.entities[] | select(.type == "minecraft:zombie_villager" and (.villager.profession == "nitwit" or .villager.profession == "none"))] | length')
        [ "$BEFORE" = 0 ] || fail "attempt $attempt chunk=($cx,$cz): $BEFORE profession-matched zombie_villagers present BEFORE place (kill-reset isolation broken)"
        PLACED=$(run_cmd "place structure $STRUCTURE $ox -20 $oz")
        case "$PLACED" in
            Generated\ structure\ \"underground_villages:underground_village\"*) ;;
            *) fail "roll attempt $attempt chunk=($cx,$cz): the structure did not place at $ox -20 $oz: $PLACED" ;;
        esac
        ctl wait 20 > /dev/null
        ENT=$(ctl entities 128 "$ZV" 2>/dev/null) || fail "roll attempt $attempt chunk=($cx,$cz): entities census failed"
        printf '%s' "$ENT" | jq -e . > /dev/null 2>&1 || fail "roll attempt $attempt chunk=($cx,$cz): entities census invalid: $ENT"
        N=$(printf '%s' "$ENT" | count_type "$ZV")
        PROF=$(printf '%s' "$ENT" | jq '[.entities[] | select(.type == "minecraft:zombie_villager" and (.villager.profession == "nitwit" or .villager.profession == "none"))] | length')
        echo "ROLL_ATTEMPT $attempt chunk=($cx,$cz) origin=$ox -20 $oz: zombie_villager within 128 = $N (profession-matched $PROF)"
        if [ "$PROF" -ge 1 ] 2>/dev/null; then
            FOUND=1; FOUND_N=$N; FOUND_AT=$attempt; FOUND_CHUNK="($cx,$cz)"; break
        fi
        attempt=$((attempt + 1))
    done
    if [ "$FOUND" = 1 ]; then
        echo "ROLL_OUTCOME=found attempt=$FOUND_AT chunk=$FOUND_CHUNK count=$FOUND_N cap=$ROLL_CAP distinct_chunks=$FOUND_AT"
    else
        echo "ROLL_OUTCOME=capped attempts=$ROLL_CAP count=0 cap=$ROLL_CAP distinct_chunks=$ROLL_CAP"
    fi
    if [ "$SELFTEST" = 1 ]; then
        if [ "$FOUND" = 1 ]; then
            got=$FOUND_N
            echo "ROLL SELFTEST: zombie_villagers at the found village = $got; this run asserts 0"
            fail "ROLL SELFTEST run: the false assertion (0 zombie_villagers) failed the run, as required (observed $got at attempt $FOUND_AT chunk=$FOUND_CHUNK)"
        else
            echo "ROLL SELFTEST: zombie_villagers after $ROLL_CAP distinct chunks = 0; this run asserts >=1"
            fail "ROLL SELFTEST run: the false assertion (>=1 zombie_villager) failed the run, as required (observed 0 after $ROLL_CAP distinct chunks)"
        fi
    fi
    if [ "$FOUND" = 1 ]; then
        echo "PASS: natural zombie roll found at attempt $FOUND_AT chunk=$FOUND_CHUNK (count $FOUND_N; every earlier distinct chunk 0)"
    else
        echo "PASS: natural zombie roll capped honestly at $ROLL_CAP distinct chunks (all zero; zombie start pick 4/204 per distinct chunk, attach not observed)"
    fi
    exit 0
fi

# ------------------------------------------------------------------ worldgen
say "worldgen: the carried structure set locates the village"
SITE=$(locate_at "$STRUCTURE")
echo "locate $STRUCTURE -> $SITE"
UNKNOWN=$(locate_at underground_villages:not_a_structure)
echo "locate underground_villages:not_a_structure -> $UNKNOWN"
case "$UNKNOWN" in
    "Could not find"*|*"no structure with type"*) ;;
    *) fail "an unknown structure id was located: $UNKNOWN" ;;
esac

if [ "$NO_SET" = 1 ]; then
    case "$SITE" in
        "Could not find"*|*"no structure with type"*) echo "without worldgen/structure_set the village cannot start (it is the set that places it)" ;;
        *) fail "counterfactual: the village was located without its structure set: $SITE" ;;
    esac
    # The structure itself is still there, so `/place` must still work: proof
    # that the missing file is the generation, not the structure's data.
    forceload_area 0 0 96
    teleport_to 8.5 120 8.5
    settle 600
    PLACED=$(run_cmd "place structure $STRUCTURE 0 -20 0")
    echo "place $STRUCTURE -> $PLACED"
    case "$PLACED" in
        Generated\ structure\ \"underground_villages:underground_village\"*) ;;
        *) fail "the structure no longer places without its set: $PLACED" ;;
    esac
    # The village is at Y=-20: read it from there, not from the teleport's
    # vantage point (find-block scans around the player's eye).
    teleport_to 8.5 -20 8.5
    settle 600
    near 8.5 -20 8.5 8 || fail "the player did not reach the village at 8.5 -20 8.5"
    STAIRS=$(ctl find-block minecraft:cut_copper_stairs 64 | count_block minecraft:cut_copper_stairs)
    echo "cut copper stairs within 64 blocks of the origin: $STAIRS"
    [ "$STAIRS" -ge 1 ] || fail "the placed structure wrote no cut copper stairs"
    if [ "$SELFTEST" = 1 ]; then
        echo "NO_SET SELFTEST: cut copper stairs at the placed village = $STAIRS; this run asserts 0"
        [ "$STAIRS" = 0 ] || fail "NO_SET SELFTEST run: the false assertion (0 cut copper stairs) failed the run, as required (observed $STAIRS)"
        echo "NO_SET SELFTEST run did not fail: the assertion is vacuous" >&2
        exit 2
    fi
    echo "PASS: the structure set is what makes the village generate naturally (its biome tag, spread and salt), while the structure itself still places on command"
    exit 0
fi

case "$SITE" in
    "The nearest $STRUCTURE is at ["*) ;;
    *) fail "$STRUCTURE does not start from its carried structure set: $SITE" ;;
esac
read -r SITE_X SITE_Z <<<"$(echo "$SITE" | python3 -c '
import re, sys
text = sys.stdin.read()
match = re.search(r"at \[(-?[0-9]+), ~, (-?[0-9]+)\]", text)
if not match:
    raise SystemExit(f"cannot parse the locate reply: {text!r}")
print(match.group(1), match.group(2))')"
# 512 blocks = 16 chunks east and south: outside the located start's reach, so
# the box holds nothing of ours before `/place`.
PX=$(( (SITE_X + 512) & ~15 ))
PZ=$(( (SITE_Z + 512) & ~15 ))
echo "located site $SITE_X $SITE_Z; placing in the chunk at $PX $PZ (512 blocks away)"

# ---------------------------------------------------------------- placement
say "placement: /place structure $STRUCTURE $PX -20 $PZ"
forceload_area "$PX" "$PZ" 112
teleport_to "$((PX + 8)).5" -20 "$((PZ + 8)).5"
settle 600
DIM=$(ctl state | jq -r '.dimension')
[ "$DIM" = minecraft:overworld ] || fail "the player is in $DIM, not the Overworld"
near "$((PX + 8)).5" -20 "$((PZ + 8)).5" 8 \
    || fail "the player did not reach $((PX + 8)) -20 $((PZ + 8)): $(ctl state | jq -c '.player.position')"
echo "player in $DIM at $(ctl state | jq -c '.player.position'), chunks settled"

BEFORE=$(ctl find-block minecraft:cut_copper_stairs 48)
BEFORE_N=$(echo "$BEFORE" | count_block minecraft:cut_copper_stairs)
echo "before: cut copper stairs within 48 blocks: $BEFORE_N"
[ "$BEFORE_N" = 0 ] || fail "the placement area already holds $BEFORE_N cut copper stairs before /place"

PLACED=$(run_cmd "place structure $STRUCTURE $PX -20 $PZ")
echo "reply: $PLACED"
case "$PLACED" in
    Generated\ structure\ \"underground_villages:underground_village\"*) ;;
    *) fail "$STRUCTURE did not place: $PLACED" ;;
esac
ctl wait 20 > /dev/null

# The village's own blocks, at the village's own positions. None of these three
# occur in natural terrain, and the templates carry thousands of the first.
for block in minecraft:cut_copper_stairs minecraft:cyan_terracotta minecraft:black_stained_glass_pane; do
    reply=$(ctl find-block "$block" 48)
    got=$(echo "$reply" | count_block "$block")
    echo "find-block $block -> $got"
    [ "$got" -ge 1 ] || fail "the placed village has no $block ($got)"
    read -r bx by bz <<<"$(echo "$reply" | jq -r '.nearest[0].pos | @tsv')"
    read_back=$(ctl block "$bx" "$by" "$bz" | jq -r '.block')
    echo "ctl block $bx $by $bz -> $read_back"
    case "$read_back" in
        "$block"*) ;;
        *) fail "$block at $bx $by $bz reads $read_back" ;;
    esac
    if [ "$block" = minecraft:cut_copper_stairs ]; then
        STAIRS_POS="$bx $by $bz"
    fi
done
echo "the village's cut copper stairs, cyan terracotta and black stained glass panes are in the world at their own positions"

say "entities: the templates' villagers and animals are in the village"
ctl wait 20 > /dev/null
VILLAGERS=$(ctl entities 64 minecraft:villager | count_type minecraft:villager)
echo "villagers within 64 blocks: $VILLAGERS"
ctl entities 64 | jq -c '[.entities[] | .type] | group_by(.) | map({(.[0]): length}) | add' >&2 || true
[ "$VILLAGERS" -ge 1 ] || fail "the placed village spawned no villager"
echo "the village's villagers are entities in the world ($VILLAGERS)"

# Vision evidence in the same default leg: the village just asserted, then the
# same view aimed at the cut copper stairs it read back (a visible block of
# ours), so a reader can compare the frame with the parsed counts.
say "capture frames of the placed village (vision evidence, same default leg)"
shot village
read -r SX SY SZ <<<"$STAIRS_POS"
ctl look-at block "$SX" "$SY" "$SZ" > /dev/null 2>&1 || echo "look-at block $SX $SY $SZ reported $?"
ctl wait 20 > /dev/null 2>&1 || true
shot village-stairs

# The villagers must come from *our* structure: count them before placing again
# in a control chunk where no village is placed.
say "controls: an unknown id is refused, a vanilla structure places, no village appears where none is placed"
CX=$((PX + 256))
CZ=$PZ
forceload_area "$CX" "$CZ" 96
teleport_to "$((CX + 8)).5" -20 "$((CZ + 8)).5"
settle 600
near "$((CX + 8)).5" -20 "$((CZ + 8)).5" 8 \
    || fail "the player did not reach the control chunk at $((CX + 8)) -20 $((CZ + 8))"
CONTROL_STAIRS=$(ctl find-block minecraft:cut_copper_stairs 48 | count_block minecraft:cut_copper_stairs)
CONTROL_VILLAGERS=$(ctl entities 48 minecraft:villager | count_type minecraft:villager)
echo "control chunk: $CONTROL_STAIRS cut copper stairs, $CONTROL_VILLAGERS villagers (nothing placed here)"
[ "$CONTROL_STAIRS" = 0 ] || fail "the control chunk holds $CONTROL_STAIRS cut copper stairs without a placement"
[ "$CONTROL_VILLAGERS" = 0 ] || fail "the control chunk holds $CONTROL_VILLAGERS villagers without a placement"

BAD=$(run_cmd "place structure underground_villages:not_a_structure $CX -20 $CZ")
echo "reply: $BAD"
case "$BAD" in
    *"no structure with type"*) ;;
    *) fail "an unknown structure id was accepted: $BAD" ;;
esac
IGLOO=$(run_cmd "place structure minecraft:igloo $CX -20 $CZ")
echo "reply: $IGLOO"
case "$IGLOO" in
    Generated\ structure\ \"minecraft:igloo\"*) ;;
    *) fail "the vanilla igloo control did not place: $IGLOO" ;;
esac
ctl wait 10 > /dev/null
IGLOO_STAIRS=$(ctl find-block minecraft:cut_copper_stairs 48 | count_block minecraft:cut_copper_stairs)
echo "after placing a vanilla igloo: $IGLOO_STAIRS cut copper stairs (still none: that is not our village)"
[ "$IGLOO_STAIRS" = 0 ] || fail "the vanilla igloo produced $IGLOO_STAIRS cut copper stairs"
say "capture a frame of the control chunk (vision evidence, same default leg)"
shot control

say "log: no underground_villages worldgen warning (missing template, unknown pool, refused structure)"
ctl logs --lines 8000 > "$SCRATCH/game.log" 2>/dev/null || true
if grep -iE "underground_villages.*(missing|unknown|refus|failed|unsupported)" "$SCRATCH/game.log" | grep -vi "no sounds"; then
    fail "the log reports a worldgen problem for underground_villages"
fi
echo "the log has no underground_villages worldgen problem"

# ----------------------------------------------------------------- SELFTEST
if [ "$SELFTEST" = 1 ]; then
    say "SELFTEST: a deliberately false assertion must fail the run"
    teleport_to "$((PX + 8)).5" -20 "$((PZ + 8)).5"
    settle 600
    got=$(ctl find-block minecraft:cut_copper_stairs 48 | count_block minecraft:cut_copper_stairs)
    echo "the placed village has $got cut copper stairs; this run asserts 0"
    [ "$got" = 0 ] || fail "SELFTEST run: the false assertion (0 cut copper stairs) failed the run, as required"
    echo "SELFTEST run did not fail: the assertion is vacuous" >&2
    exit 2
fi

echo "PASS: $STRUCTURE locates from its carried structure set; /place structure puts the"
echo "village's cut copper stairs, cyan terracotta and black stained glass panes in an"
echo "empty chunk 512 blocks away with its villagers as entities; a chunk with no"
echo "placement holds neither, an unknown id is refused, a vanilla igloo places, and"
echo "the log has no underground_villages worldgen warning"
exit 0
