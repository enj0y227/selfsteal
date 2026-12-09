#!/usr/bin/env bash
# Validates the REAL manifest.json that ships in this repo and is served to
# installer/lib/template_loader.sh by default (installer/templates/manifest.json).
# Unlike test_template_loader.sh / test_integration_local_repo.sh, this suite
# does not use a fixture repo - it checks the actual content that end users
# will fetch, specifically the ordering and shape added for BLOCKWORLD and
# CHESS ARENA (space-frontier stays template #1, blockworld #2, chess-arena
# #3, see installer/docs/COMPATIBILITY.md for why ids can't be numeric).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
MANIFEST="$ROOT_DIR/installer/templates/manifest.json"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

suite "real manifest.json — structure and ordering"

assert_file_exists "$MANIFEST" "installer/templates/manifest.json exists"

if ! command -v jq >/dev/null 2>&1; then
    printf '  \033[1;33mSKIP\033[0m  jq not installed - cannot validate real manifest.json content\n'
    tests_summary_and_exit
    exit $?
fi

assert_success "manifest.json is valid JSON" jq empty "$MANIFEST"

template_count=$(jq '.templates | length' "$MANIFEST")
assert_eq "$template_count" "3" "manifest lists exactly 3 templates"

id1=$(jq -r '.templates[0].id' "$MANIFEST")
id2=$(jq -r '.templates[1].id' "$MANIFEST")
id3=$(jq -r '.templates[2].id' "$MANIFEST")
assert_eq "$id1" "space-frontier" "template #1 (index 0) is space-frontier"
assert_eq "$id2" "blockworld" "template #2 (index 1) is blockworld"
assert_eq "$id3" "chess-arena" "template #3 (index 2) is chess-arena"

enabled1=$(jq -r '.templates[0].enabled' "$MANIFEST")
enabled2=$(jq -r '.templates[1].enabled' "$MANIFEST")
enabled3=$(jq -r '.templates[2].enabled' "$MANIFEST")
assert_eq "$enabled1" "true" "space-frontier is enabled"
assert_eq "$enabled2" "true" "blockworld is enabled"
assert_eq "$enabled3" "true" "chess-arena is enabled"

# COMPATIBILITY.md: manifest ids must never be purely numeric (that space is
# reserved for the legacy 1-11 selection) - re-check it here against the real
# file, not just the fixtures, since this is the content actually served.
for id in "$id1" "$id2" "$id3"; do
    assert_failure "id '$id' is not purely numeric" bash -c "[[ '$id' =~ ^[0-9]+\$ ]]"
done

path1=$(jq -r '.templates[0].path' "$MANIFEST")
path2=$(jq -r '.templates[1].path' "$MANIFEST")
path3=$(jq -r '.templates[2].path' "$MANIFEST")
assert_dir_exists "$ROOT_DIR/$path1" "space-frontier path resolves to an existing directory"
assert_dir_exists "$ROOT_DIR/$path2" "blockworld path resolves to an existing directory"
assert_dir_exists "$ROOT_DIR/$path3" "chess-arena path resolves to an existing directory"
assert_file_exists "$ROOT_DIR/$path1/index.html" "space-frontier/index.html exists"
assert_file_exists "$ROOT_DIR/$path2/index.html" "blockworld/index.html exists"
assert_file_exists "$ROOT_DIR/$path3/index.html" "chess-arena/index.html exists"

for id in "$id1" "$id2" "$id3"; do
    this_path=$(jq -r --arg id "$id" '.templates[] | select(.id==$id) | .path' "$MANIFEST")
    assert_failure "path for '$id' does not contain '..'" bash -c "[[ '$this_path' == *..* ]]"
done

suite "blockworld — third-party attribution and branding"

BLOCKWORLD_DIR="$ROOT_DIR/$path2"
assert_file_exists "$BLOCKWORLD_DIR/THIRD_PARTY.md" "blockworld/THIRD_PARTY.md exists"
assert_success "THIRD_PARTY.md mentions MIT" grep -q "MIT" "$BLOCKWORLD_DIR/THIRD_PARTY.md"
assert_success "THIRD_PARTY.md mentions the upstream project (Voxelcraft)" grep -qi "voxelcraft" "$BLOCKWORLD_DIR/THIRD_PARTY.md"

# "Minecraft" is allowed to appear deep in <script> as a technical detail of
# optional third-party resource-pack loading (that zip format's own fixed
# folder layout, e.g. assets/minecraft/textures/...) - it is never rendered
# to a visitor. What must stay Minecraft-free is the actual markup (title,
# menus, panels, CSS) a player sees, i.e. everything before the first
# <script> tag.
markup_only=$(awk '/<script/{exit} {print}' "$BLOCKWORLD_DIR/index.html")
assert_failure "visible markup (before <script>) does not mention Minecraft" \
    bash -c "grep -qi 'minecraft' <<< \"\$1\"" _ "$markup_only"

assert_success "blockworld/index.html has its own BLOCKWORLD title" \
    grep -q "<title>BLOCKWORLD" "$BLOCKWORLD_DIR/index.html"

for section in "info-news" "info-servers" "info-stats"; do
    assert_success "blockworld/index.html has a '$section' panel" grep -q "id=\"$section\"" "$BLOCKWORLD_DIR/index.html"
done
demo_badges=$(grep -o 'class="demo-badge">TEST DATA' "$BLOCKWORLD_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$demo_badges" "3" "News/Servers/Statistics are each marked with a TEST DATA badge (3 badges)"

# No absolute-root resource references (so the page keeps working when
# Caddy serves it from a template subpath rather than the site root).
assert_failure "blockworld/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$BLOCKWORLD_DIR/index.html"

suite "chess-arena — self-contained, own engine, demo sections"

CHESS_DIR="$ROOT_DIR/$path3"
assert_success "chess-arena/index.html has its own CHESS ARENA title" \
    grep -q "<title>CHESS ARENA" "$CHESS_DIR/index.html"

# No build step, no backend, no CDN/network dependency at all - fully
# self-contained (unlike blockworld, which needs Three.js/JSZip from a CDN).
assert_failure "chess-arena/index.html has no external <script src=...> (no CDN dependency)" \
    grep -qE '<script[^>]+src=' "$CHESS_DIR/index.html"
assert_failure "chess-arena/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$CHESS_DIR/index.html"
assert_failure "chess-arena has no package.json / node_modules (static site, no Node backend)" \
    bash -c "[ -f '$CHESS_DIR/package.json' ] || [ -d '$CHESS_DIR/node_modules' ]"

for section in "view-online" "view-tournaments" "view-leaderboard" "view-news"; do
    assert_success "chess-arena/index.html has a '$section' section" grep -q "id=\"$section\"" "$CHESS_DIR/index.html"
done
chess_badges=$(grep -o 'badge-test' "$CHESS_DIR/index.html" | wc -l | tr -d ' ')
assert_success "Online/Tournaments/Leaderboard/News are marked TEST DATA (several badges present)" \
    bash -c '[ "$1" -ge 4 ]' _ "$chess_badges"

# Core FIDE-rule mechanics must be implemented in the engine, not stubbed.
for fn in "castleK" "castleQ" "'ep'" "promotion" "checkmate" "stalemate" "threefold repetition" "fifty-move rule"; do
    assert_success "chess-arena/index.html engine references '$fn'" grep -qF "$fn" "$CHESS_DIR/index.html"
done

tests_summary_and_exit
