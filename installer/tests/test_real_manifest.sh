#!/usr/bin/env bash
# Validates the REAL manifest.json that ships in this repo and is served to
# installer/lib/template_loader.sh by default (installer/templates/manifest.json).
# Unlike test_template_loader.sh / test_integration_local_repo.sh, this suite
# does not use a fixture repo - it checks the actual content that end users
# will fetch, specifically the ordering and shape added for BLOCKWORLD,
# CHESS ARENA, CHECKERS ARENA, SLITHER ARENA, NEON RACING and TOWER DEFENSE
# (space-frontier stays template #1, blockworld #2, chess-arena #3,
# checkers-arena #4, slither-arena #5, neon-racing #6, tower-defense #7, see
# installer/docs/COMPATIBILITY.md for why ids can't be numeric).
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
assert_eq "$template_count" "9" "manifest lists exactly 9 templates"

# Expected order is load-bearing (requirement: space-frontier #1, blockworld
# #2, chess-arena #3, checkers-arena #4, slither-arena #5, neon-racing #6,
# tower-defense #7) - driven by an array so adding an 8th template later only
# touches this one line, not N near-duplicate blocks.
expected_ids=(space-frontier blockworld chess-arena checkers-arena slither-arena neon-racing tower-defense storywave moment)
declare -A tpl_path
for i in "${!expected_ids[@]}"; do
    id_at_index=$(jq -r ".templates[$i].id" "$MANIFEST")
    assert_eq "$id_at_index" "${expected_ids[$i]}" "template #$((i+1)) (index $i) is ${expected_ids[$i]}"

    enabled_at_index=$(jq -r ".templates[$i].enabled" "$MANIFEST")
    assert_eq "$enabled_at_index" "true" "${expected_ids[$i]} is enabled"

    # COMPATIBILITY.md: manifest ids must never be purely numeric (that space
    # is reserved for the legacy 1-11 selection) - re-check it here against
    # the real file, not just the fixtures, since this is what's served.
    assert_failure "id '${expected_ids[$i]}' is not purely numeric" bash -c "[[ '$id_at_index' =~ ^[0-9]+\$ ]]"

    this_path=$(jq -r --arg id "${expected_ids[$i]}" '.templates[] | select(.id==$id) | .path' "$MANIFEST")
    tpl_path["${expected_ids[$i]}"]="$this_path"
    assert_dir_exists "$ROOT_DIR/$this_path" "${expected_ids[$i]} path resolves to an existing directory"
    assert_file_exists "$ROOT_DIR/$this_path/index.html" "${expected_ids[$i]}/index.html exists"
    assert_failure "path for '${expected_ids[$i]}' does not contain '..'" bash -c "[[ '$this_path' == *..* ]]"
done
path2="${tpl_path[blockworld]}"
path3="${tpl_path[chess-arena]}"
path4="${tpl_path[checkers-arena]}"
path5="${tpl_path[slither-arena]}"
path6="${tpl_path[neon-racing]}"
path7="${tpl_path[tower-defense]}"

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
demo_badges=$(grep -o 'class="demo-badge"' "$BLOCKWORLD_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$demo_badges" "0" "News/Servers/Statistics no longer show a TEST DATA badge"
assert_failure "blockworld/index.html does not claim to be a demo/showcase build" \
    grep -qiE 'showcase build|demo figures|TEST DATA|this build is a single-player' "$BLOCKWORLD_DIR/index.html"

# No absolute-root resource references (so the page keeps working when
# Caddy serves it from a template subpath rather than the site root).
assert_failure "blockworld/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$BLOCKWORLD_DIR/index.html"

suite "chess-arena — self-contained, own engine, online-style sections"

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
chess_badges=$(grep -o 'class="badge-test"' "$CHESS_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$chess_badges" "0" "Online/Tournaments/Leaderboard/News no longer show TEST badges"
assert_failure "chess-arena/index.html does not claim to be a showcase/demo build or mention Computer as the opponent" \
    grep -qiE 'showcase build|not real accounts|Play vs Computer|Computer is thinking|\(sample\)' "$CHESS_DIR/index.html"

# Core FIDE-rule mechanics must be implemented in the engine, not stubbed.
for fn in "castleK" "castleQ" "'ep'" "promotion" "checkmate" "stalemate" "threefold repetition" "fifty-move rule"; do
    assert_success "chess-arena/index.html engine references '$fn'" grep -qF "$fn" "$CHESS_DIR/index.html"
done

suite "checkers-arena — self-contained, own engine (Russian draughts), online-style sections"

CHECKERS_DIR="$ROOT_DIR/$path4"
assert_success "checkers-arena/index.html has its own CHECKERS ARENA title" \
    grep -q "<title>CHECKERS ARENA" "$CHECKERS_DIR/index.html"

# Single self-contained file, no build step, no backend, no CDN/network
# dependency at all - same "static, zero-dependency" bar as chess-arena.
assert_failure "checkers-arena/index.html has no external <script src=...> (no CDN dependency)" \
    grep -qE '<script[^>]+src=' "$CHECKERS_DIR/index.html"
assert_failure "checkers-arena/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$CHECKERS_DIR/index.html"
assert_failure "checkers-arena has no package.json / node_modules (static site, no Node backend)" \
    bash -c "[ -f '$CHECKERS_DIR/package.json' ] || [ -d '$CHECKERS_DIR/node_modules' ]"

for section in "view-online" "view-tournaments" "view-leaderboard" "view-news" "view-settings" "view-profile"; do
    assert_success "checkers-arena/index.html has a '$section' section" grep -q "id=\"$section\"" "$CHECKERS_DIR/index.html"
done
checkers_badges=$(grep -o 'class="badge-demo"' "$CHECKERS_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$checkers_badges" "0" "Online/Tournaments/Leaderboard/News no longer show DEMO badges"
assert_failure "checkers-arena/index.html does not claim to be a showcase/demo build or mention Computer as the opponent" \
    grep -qiE 'showcase build|not real accounts|Play vs Computer|Computer is thinking|\(sample\)|AI tier' "$CHECKERS_DIR/index.html"

# Core Russian-draughts-specific rule mechanics must be implemented in the
# engine, not stubbed - mandatory capture, back-capture, flying kings,
# multi-jump continuation, promotion, and the (non-chess) "no moves = loss".
for fn in "mandatory capture" "captureOptionsFor" "expandCaptureSequences" "hasFurtherCapture" "no legal moves" "no pieces left" "threefold repetition"; do
    assert_success "checkers-arena/index.html engine references '$fn'" grep -qF "$fn" "$CHECKERS_DIR/index.html"
done

suite "slither-arena — self-contained, own engine, bot AI, online-style sections"

SLITHER_DIR="$ROOT_DIR/$path5"
assert_success "slither-arena/index.html has its own SLITHER ARENA title" \
    grep -q "<title>SLITHER ARENA" "$SLITHER_DIR/index.html"

# Single self-contained file, no build step, no backend, no CDN/network
# dependency at all - same "static, zero-dependency" bar as the other
# from-scratch game templates in this repo.
assert_failure "slither-arena/index.html has no external <script src=...> (no CDN dependency)" \
    grep -qE '<script[^>]+src=' "$SLITHER_DIR/index.html"
assert_failure "slither-arena/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$SLITHER_DIR/index.html"
assert_failure "slither-arena has no package.json / node_modules (static site, no Node backend)" \
    bash -c "[ -f '$SLITHER_DIR/package.json' ] || [ -d '$SLITHER_DIR/node_modules' ]"

for section in "view-skins" "view-leaderboard" "view-statistics" "view-news" "view-settings" "view-profile"; do
    assert_success "slither-arena/index.html has a '$section' section" grep -q "id=\"$section\"" "$SLITHER_DIR/index.html"
done
slither_badges=$(grep -o 'class="badge-demo"' "$SLITHER_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$slither_badges" "0" "Leaderboard/News no longer show DEMO badges"
assert_failure "slither-arena/index.html does not claim to be a showcase/demo build or reveal Bot labels in the UI" \
    grep -qiE 'showcase build|not real players|\(sample\)|Bot count' "$SLITHER_DIR/index.html"

# At least 12 distinct skins, as required.
skin_count=$(grep -oE "name:\s*'[^']+'" "$SLITHER_DIR/index.html" | wc -l | tr -d ' ')
assert_success "slither-arena ships at least 12 skins" bash -c '[ "$1" -ge 12 ]' _ "$skin_count"

# Core arena mechanics must be implemented in the engine, not stubbed -
# spatial-grid collision acceleration, mandatory growth/boost mechanics, bot
# archetypes, and respawn, not just a visual mockup.
for fn in "gridQueryNear" "rebuildGrid" "checkHeadCollision" "BOOST_DRAIN_PER_SEC" "aiThink" "cautious" "aggressive" "explorer" "respawnBot" "dropOrbTrail"; do
    assert_success "slither-arena/index.html engine references '$fn'" grep -qF "$fn" "$SLITHER_DIR/index.html"
done

suite "neon-racing — self-contained, own physics/AI engine, 5 tracks, 8 cars, online-style sections"

NEON_DIR="$ROOT_DIR/$path6"
assert_success "neon-racing/index.html has its own NEON RACING title" \
    grep -q "<title>NEON RACING" "$NEON_DIR/index.html"

assert_failure "neon-racing/index.html has no external <script src=...> (no CDN dependency)" \
    grep -qE '<script[^>]+src=' "$NEON_DIR/index.html"
assert_failure "neon-racing/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$NEON_DIR/index.html"
assert_failure "neon-racing has no package.json / node_modules (static site, no Node backend)" \
    bash -c "[ -f '$NEON_DIR/package.json' ] || [ -d '$NEON_DIR/node_modules' ]"

for section in "view-garage" "view-leaderboard" "view-statistics" "view-news" "view-settings" "view-profile"; do
    assert_success "neon-racing/index.html has a '$section' section" grep -q "id=\"$section\"" "$NEON_DIR/index.html"
done
neon_badges=$(grep -o 'class="badge-demo"' "$NEON_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$neon_badges" "0" "Leaderboard/News no longer show DEMO badges"
assert_failure "neon-racing/index.html does not claim to be a showcase/demo build or say AI Rivals" \
    grep -qiE 'showcase build|not real players|\(sample\)|AI rival' "$NEON_DIR/index.html"

# At least 5 tracks and 8 cars, as required.
track_count=$(grep -oE "makeTrack\(" "$NEON_DIR/index.html" | wc -l | tr -d ' ')
assert_success "neon-racing ships at least 5 tracks" bash -c '[ "$1" -ge 5 ]' _ "$track_count"
for track in "NEON CITY" "DESERT RUN" "HARBOR CIRCUIT" "MOUNTAIN PASS" "NIGHT EXPRESS"; do
    assert_success "neon-racing has track '$track'" grep -qF "$track" "$NEON_DIR/index.html"
done
car_count=$(grep -oE "id:'[a-z]+',\s*name:'[A-Za-z]+'" "$NEON_DIR/index.html" | wc -l | tr -d ' ')
assert_success "neon-racing ships at least 8 cars" bash -c '[ "$1" -ge 8 ]' _ "$car_count"

# Core physics/AI/economy mechanics must be implemented, not stubbed.
for fn in "updateCarPhysics" "resolveTrackBoundary" "resolveCarCollision" "updateLapProgress" "aiDriveInput" "nearestTrackIndex" "DRIFT_SLIP_THRESHOLD" "saveGhost" "updateDriftScoring"; do
    assert_success "neon-racing/index.html engine references '$fn'" grep -qF "$fn" "$NEON_DIR/index.html"
done

suite "tower-defense — self-contained, own simulation engine, 3 maps, online-style sections"

TD_DIR="$ROOT_DIR/$path7"
assert_success "tower-defense/index.html has its own TOWER DEFENSE title" \
    grep -q "<title>TOWER DEFENSE" "$TD_DIR/index.html"

assert_failure "tower-defense/index.html has no external <script src=...> (no CDN dependency)" \
    grep -qE '<script[^>]+src=' "$TD_DIR/index.html"
assert_failure "tower-defense/index.html has no absolute '/'-rooted src= or href=" \
    grep -qE '(src|href)="/[^/]' "$TD_DIR/index.html"
assert_failure "tower-defense has no package.json / node_modules (static site, no Node backend)" \
    bash -c "[ -f '$TD_DIR/package.json' ] || [ -d '$TD_DIR/node_modules' ]"

for section in "view-home" "view-leaderboard" "view-statistics" "view-news" "view-settings" "view-profile"; do
    assert_success "tower-defense/index.html has a '$section' section" grep -q "id=\"$section\"" "$TD_DIR/index.html"
done
td_badges=$(grep -o 'class="badge-demo"' "$TD_DIR/index.html" | wc -l | tr -d ' ')
assert_eq "$td_badges" "0" "Leaderboard/News no longer show DEMO badges"
assert_failure "tower-defense/index.html does not claim to be a showcase/demo build" \
    grep -qiE 'showcase build|not real players|\(sample\)' "$TD_DIR/index.html"

# At least 4 tower types (each with 3 upgrade levels) and 5 enemy types, 3
# maps and 20 hand-authored waves, as required.
for tower in "laser" "missile" "tesla" "plasma"; do
    assert_success "tower-defense has tower type '$tower'" grep -qF "$tower:" "$TD_DIR/index.html"
done
for enemy in "scout:" "grunt:" "tank:" "swarm:" "boss:"; do
    assert_success "tower-defense has enemy type '$enemy'" grep -qF "$enemy" "$TD_DIR/index.html"
done
for map in "NEON CITY" "DESERT OUTPOST" "FROZEN FRONTIER"; do
    assert_success "tower-defense has map '$map'" grep -qF "$map" "$TD_DIR/index.html"
done
assert_success "tower-defense ships 20 hand-authored waves" grep -qF "const HAND_WAVES" "$TD_DIR/index.html"
hand_wave_count=$(grep -oE "waveEnemyList\(" "$TD_DIR/index.html" | wc -l | tr -d ' ')
assert_success "tower-defense HAND_WAVES has at least 20 entries" bash -c '[ "$1" -ge 20 ]' _ "$hand_wave_count"

# Core strategy mechanics must be implemented in the engine, not stubbed -
# targeting/firing, splash damage, chain lightning, armor, upgrades/sell,
# wave progression and an endless procedural-scaling mode, not just a tower
# showcase.
for fn in "pickTarget" "fireTower" "applyImpact" "enemyDamage" "upgradeTower" "sellTower" "startWave" "getWaveSpec" "gridQueryCircle" "resetGame"; do
    assert_success "tower-defense/index.html engine references '$fn'" grep -qF "$fn" "$TD_DIR/index.html"
done

tests_summary_and_exit
