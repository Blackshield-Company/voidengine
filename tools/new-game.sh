#!/bin/sh
# Create a new game repository from the engine's templates.
#
#   tools/new-game.sh NAME [--kind KIND] [--dir DIR] [--title "Title"] [--no-git]
#
# KIND: 3d, 2d (platformer) or tutorial2d (templates/), or a 2D genre starter
# copied from its sample under examples/ (templates/starter2d adds the
# Makefile): topdown (action / RPG), twinstick, tactics, novel (visual novel), cards (card battler), racer (top-down racing), metroidvania, puzzle (match-3), roguelike, fighter, shmup (vertical shooter), rhythm (four-lane rhythm game), physpuzzle (physics puzzle), fourx (4X on a generated hex map), farm (farming / life sim with seasons and weather).
# 3D genre starters (templates/starter3d adds the Makefile): tactics3d (squad tactics with cover), crpg (party RPG), campaign (mercenary campaign),
# fps (arena shooter), racer3d (3D lap racing), rts (real-time strategy skirmish), sports (five-a-side football), physics (rigid-body target game), stealth (third-person stealth yard), flight (flight and space course), horde (3D horde survival), city (3D city builder), openworld (open-world action on a streamed island), survival (survival crafting on an island), space (space trading between stations), extraction (loot and extract on an island, a persistent stash), voxel (a block sandbox: dig, build, light the beacon), arena (destructible vehicle arena: last car standing), modkit (a small wave game made to be modded: data, scripts and an example mod in mods/).
# Online starters (docs/ONLINE.md; START_ONLINE set in the copy): fpsonline (the arena shooter client-server on
# 127.0.0.1: prediction, interpolation, sealed UDP), rtsonline (the skirmish in lockstep over UDP: orders as turns,
# a desync detector), and the 2D moba, autobattler and coop (always online: a listen server, your client and bot
# clients, server-authoritative; the auto battler turn based, its battles replayed on the clients from a seed; coop
# three players on one team against waves, --couch for a second local player).
# A sample with a README.md (controls, loop, win and lose rule) has it appended to the starter's README.
#
# tutorial2d is the 2D template with docs/TUTORIAL.md already done (pickups, a
# hazard, health, HUD and sound): the 2D files with templates/tutorial2d on top.
#
# NAME is the package and executable name ([a-z][a-z0-9_]*). The game is
# created in DIR (default ./NAME), outside the engine, and imports the engine
# as the `voidengine` collection; its Makefile points VOIDENGINE at this
# engine checkout: a relative path when DIR is inside the folder that holds
# the engine (e.g. a sibling, ../voidengine), else the absolute path.
# A genre starter gets the new game's identity in place of the sample's: the
# package, the TITLE constant (--title, default NAME), the window app id, the
# per-user data folder (ve.game_data_dir(..., NAME): its own saves and
# settings) and the usage text. Then:
#   cd DIR && make smoke && make run
set -eu
ENGINE=$(cd "$(dirname "$0")/.." && pwd)
NAME=""; KIND=3d; DIR=""; TITLE=""; GIT=1; OVERLAY=""; SAMPLE=""; ONLINE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --kind) KIND=$2; shift 2 ;;
        --dir) DIR=$2; shift 2 ;;
        --title) TITLE=$2; shift 2 ;;
        --no-git) GIT=0; shift ;;
        -*) echo "new-game: unknown flag $1" >&2; exit 2 ;;
        *) NAME=$1; shift ;;
    esac
done
case "$NAME" in
    ""|*[!a-z0-9_]*|[0-9_]*) echo "usage: new-game.sh NAME (lowercase letters, digits, _) [--kind KIND] [--dir DIR] [--title T] [--no-git]
  KIND: 3d (default), 2d, tutorial2d; 2D starters: topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter shmup rhythm physpuzzle fourx farm towerdef colony moba autobattler coop;
        3D starters: tactics3d crpg campaign fps racer3d rts sports physics stealth flight horde city fpsonline rtsonline openworld survival space extraction voxel arena modkit" >&2; exit 2 ;;
esac
case "$KIND" in
    3d) SRC=$ENGINE/templates/game ;;
    2d) SRC=$ENGINE/templates/game2d ;;
    tutorial2d) SRC=$ENGINE/templates/game2d; OVERLAY=$ENGINE/templates/tutorial2d ;;
    topdown) SRC=$ENGINE/templates/starter2d; SAMPLE=topdown_rpg ;;
    twinstick) SRC=$ENGINE/templates/starter2d; SAMPLE=twinstick ;;
    tactics) SRC=$ENGINE/templates/starter2d; SAMPLE=tactics ;;
    novel) SRC=$ENGINE/templates/starter2d; SAMPLE=visual_novel ;;
    cards) SRC=$ENGINE/templates/starter2d; SAMPLE=card_battle ;;
    racer) SRC=$ENGINE/templates/starter2d; SAMPLE=topdown_racer ;;
    metroidvania) SRC=$ENGINE/templates/starter2d; SAMPLE=metroidvania ;;
    puzzle) SRC=$ENGINE/templates/starter2d; SAMPLE=puzzle ;;
    roguelike) SRC=$ENGINE/templates/starter2d; SAMPLE=roguelike ;;
    fighter) SRC=$ENGINE/templates/starter2d; SAMPLE=fighter ;;
    shmup) SRC=$ENGINE/templates/starter2d; SAMPLE=shmup ;;
    rhythm) SRC=$ENGINE/templates/starter2d; SAMPLE=rhythm ;;
    physpuzzle) SRC=$ENGINE/templates/starter2d; SAMPLE=physpuzzle ;;
    fourx) SRC=$ENGINE/templates/starter2d; SAMPLE=fourx ;;
    farm) SRC=$ENGINE/templates/starter2d; SAMPLE=farm ;;
    towerdef) SRC=$ENGINE/templates/starter2d; SAMPLE=towerdef ;;
    colony) SRC=$ENGINE/templates/starter2d; SAMPLE=colony ;;
    moba) SRC=$ENGINE/templates/starter2d; SAMPLE=moba ;; # always online: a listen server and two clients on 127.0.0.1
    autobattler) SRC=$ENGINE/templates/starter2d; SAMPLE=autobattler ;; # always online, turn based over reliable messages
    coop) SRC=$ENGINE/templates/starter2d; SAMPLE=coop ;; # always online: a listen server and three clients, one team
    tactics3d) SRC=$ENGINE/templates/starter3d; SAMPLE=tactics3d ;;
    crpg) SRC=$ENGINE/templates/starter3d; SAMPLE=crpg3d ;;
    campaign) SRC=$ENGINE/templates/starter3d; SAMPLE=campaign3d ;;
    fps) SRC=$ENGINE/templates/starter3d; SAMPLE=fps_arena ;;
    racer3d) SRC=$ENGINE/templates/starter3d; SAMPLE=kart_racer ;;
    rts) SRC=$ENGINE/templates/starter3d; SAMPLE=rts_skirmish ;;
    sports) SRC=$ENGINE/templates/starter3d; SAMPLE=futsal ;;
    physics) SRC=$ENGINE/templates/starter3d; SAMPLE=physics3d ;;
    stealth) SRC=$ENGINE/templates/starter3d; SAMPLE=stealth_yard ;;
    flight) SRC=$ENGINE/templates/starter3d; SAMPLE=flight ;;
    horde) SRC=$ENGINE/templates/starter3d; SAMPLE=horde ;;
    city) SRC=$ENGINE/templates/starter3d; SAMPLE=city ;;
    fpsonline) SRC=$ENGINE/templates/starter3d; SAMPLE=fps_arena; ONLINE=1 ;;
    rtsonline) SRC=$ENGINE/templates/starter3d; SAMPLE=rts_skirmish; ONLINE=1 ;;
    openworld) SRC=$ENGINE/templates/starter3d; SAMPLE=wilds ;;
    survival) SRC=$ENGINE/templates/starter3d; SAMPLE=castaway ;;
    space) SRC=$ENGINE/templates/starter3d; SAMPLE=starlane ;;
    extraction) SRC=$ENGINE/templates/starter3d; SAMPLE=ashfall ;;
    voxel) SRC=$ENGINE/templates/starter3d; SAMPLE=beacon_isle ;;
    arena) SRC=$ENGINE/templates/starter3d; SAMPLE=wreckyard ;;
    modkit) SRC=$ENGINE/templates/starter3d; SAMPLE=modkit ;;
    *) echo "new-game: --kind is 3d, 2d, tutorial2d a 2D starter: topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter shmup rhythm physpuzzle fourx farm towerdef colony moba autobattler coop, or a 3D starter: tactics3d crpg campaign fps racer3d rts sports physics stealth flight horde city fpsonline rtsonline openworld survival space extraction voxel arena modkit" >&2; exit 2 ;;
esac
# the animated character (CC0), kept once in the engine: assets/character.glb in
# the new game, with its source and licence in ASSETS.md
CHARACTER=""
case "$KIND" in 3d|fps|fpsonline|stealth|openworld) CHARACTER=$ENGINE/examples/templar3d/assets/quaternius_king.glb ;; esac
if [ -n "$CHARACTER" ] && [ ! -f "$CHARACTER" ]; then # before anything is created: a rerun needs an empty folder
    echo "new-game: the $KIND kind needs $CHARACTER, which this engine checkout does not have (restore it with git checkout)" >&2; exit 1
fi
[ -n "$DIR" ] || DIR=./$NAME
[ -n "$TITLE" ] || TITLE=$NAME
if [ -e "$DIR" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    echo "new-game: $DIR exists and is not empty" >&2; exit 1
fi
mkdir -p "$DIR"
DIR=$(cd "$DIR" && pwd)
cp -R "$SRC"/. "$DIR"/
[ -n "$OVERLAY" ] && cp -R "$OVERLAY"/. "$DIR"/
# titles may hold any text but the sed delimiter and backslashes
ESC_TITLE=$(printf '%s' "$TITLE" | sed 's/[|\\&]/\\&/g')
ODQ_TITLE=$(printf '%s' "$ESC_TITLE" | sed 's/"/\\\\"/g') # inside an Odin string literal
if [ -n "$SAMPLE" ]; then # genre starter: the sample's sources with the new game's identity
    cp "$ENGINE/examples/$SAMPLE"/*.odin "$DIR"/
    [ -d "$ENGINE/examples/$SAMPLE/scenes" ] && cp -R "$ENGINE/examples/$SAMPLE/scenes" "$DIR"/ # data the sources #load (tactics3d: intro.vseq.json)
    [ -d "$ENGINE/examples/$SAMPLE/data" ] && cp -R "$ENGINE/examples/$SAMPLE/data" "$DIR"/ # data the sources #load (topdown: data/abilities.json, rhythm: data/chart.json)
    [ -d "$ENGINE/examples/$SAMPLE/mods" ] && cp -R "$ENGINE/examples/$SAMPLE/mods" "$DIR"/ # runtime mods read from disk (modkit: mods/ember_rules, docs/MODDING.md)
    sed -i -e "s|^package $SAMPLE\$|package $NAME|" \
        -e "s|^TITLE :: \"[^\"]*\"|TITLE :: \"$ODQ_TITLE\"|" \
        -e "s|title = \"Void Engine $SAMPLE\"|title = \"$ODQ_TITLE\"|" \
        -e "s|^\([[:space:]]*title = \)\"VoidEngine [^\"]*\",\$|\1\"$ODQ_TITLE\",|" \
        -e "s|\"$SAMPLE\"|\"$NAME\"|g" -e "s|\"voidengine-$SAMPLE\"|\"$NAME\"|g" \
        -e "s|usage: $SAMPLE |usage: $NAME |" -e "s|^//   $SAMPLE |//   $NAME |" \
        "$DIR"/*.odin
    if [ $ONLINE = 1 ]; then sed -i "s|^START_ONLINE :: false|START_ONLINE :: true|" "$DIR"/*.odin; fi # plays online from the start
    if [ -f "$ENGINE/examples/$SAMPLE/README.md" ]; then # this starter's controls, loop and win / lose rule
        { echo; cat "$ENGINE/examples/$SAMPLE/README.md"; } >> "$DIR/README.md"
        OLD_TITLE=$(sed -n 's/^TITLE :: "\([^"]*\)".*/\1/p' "$ENGINE/examples/$SAMPLE"/*.odin | head -1 | sed 's/[|\\&.*^$[]/\\&/g')
        sed -i -e "s|\b$SAMPLE\b|$NAME|g" "$DIR/README.md"
        if [ -n "$OLD_TITLE" ]; then sed -i -e "s|$OLD_TITLE|$ESC_TITLE|g" "$DIR/README.md"; fi
    fi
fi
if [ -n "$CHARACTER" ]; then
    mkdir -p "$DIR/assets"
    cp "$CHARACTER" "$DIR/assets/character.glb"
    [ -f "$DIR/ASSETS.md" ] || cp "$ENGINE/templates/game/ASSETS.md" "$DIR/ASSETS.md"
fi
[ -f "$DIR/AGENTS.md" ] || cp "$ENGINE/templates/game/AGENTS.md" "$DIR/AGENTS.md" # starters bring their own
# the kind's editor scene (Studio opens it; make kind-scenes in the engine builds them)
if [ -f "$ENGINE/templates/scenes/$KIND.vscene.json" ] && [ ! -f "$DIR/scenes/main.vscene.json" ]; then
    mkdir -p "$DIR/scenes"
    cp "$ENGINE/templates/scenes/$KIND.vscene.json" "$DIR/scenes/main.vscene.json"
    sed -i "s|\(\"key\":\"game_flow.title\",\"type\":\"string\",\"value\":\)\"[^\"]*\"|\1\"$ODQ_TITLE\"|" "$DIR/scenes/main.vscene.json"
fi
mv "$DIR/gitignore.template" "$DIR/.gitignore"
# relative only inside the engine's parent folder (siblings, ../../engine);
# anywhere else (another disk, /tmp, another user's tree) the absolute path
PARENT=$(dirname "$ENGINE")
REL=$ENGINE
case "$DIR/" in
    "$PARENT"/*) REL=$(realpath --relative-to="$DIR" "$ENGINE" 2>/dev/null || echo "$ENGINE") ;;
esac
case "$REL" in ../../../*) REL=$ENGINE ;; esac # deep: absolute
find "$DIR" -type f \( -name '*.odin' -o -name 'Makefile' -o -name '*.md' -o -name '.gitignore' \) | while read -r f; do
    sed -i -e "s|__NAME__|$NAME|g" -e "s|__TITLE__|$ESC_TITLE|g" -e "s|__KIND__|$KIND|g" "$f"
done
sed -i "s|^VOIDENGINE ?= .*|VOIDENGINE ?= $REL|" "$DIR/Makefile"
if [ $GIT = 1 ] && command -v git >/dev/null 2>&1; then
    git -C "$DIR" init -q
fi
echo "new-game: $KIND game '$NAME' in $DIR (engine: $REL)"
echo "  cd $DIR && make smoke && make run"
