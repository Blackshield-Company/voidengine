#!/bin/sh
# Create a new game repository from the engine's templates.
#
#   tools/new-game.sh NAME [--kind KIND] [--dir DIR] [--title "Title"] [--no-git]
#
# KIND: 3d, 2d (platformer) or tutorial2d (templates/), or a 2D genre starter
# copied from its sample under examples/ (templates/starter2d adds the
# Makefile): topdown (action / RPG), twinstick, tactics, novel (visual novel), cards (card battler), racer (top-down racing), metroidvania, puzzle (match-3), roguelike, fighter.
# 3D genre starters (templates/starter3d adds the Makefile): tactics3d (squad tactics with cover), crpg (party RPG), campaign (mercenary campaign).
#
# tutorial2d is the 2D template with docs/TUTORIAL.md already done (pickups, a
# hazard, health, HUD and sound): the 2D files with templates/tutorial2d on top.
#
# NAME is the package and executable name ([a-z][a-z0-9_]*). The game is
# created in DIR (default ./NAME), outside the engine, and imports the engine
# as the `voidengine` collection; its Makefile points VOIDENGINE at this
# engine checkout (relative path when possible). Then:
#   cd DIR && make smoke && make run
set -eu
ENGINE=$(cd "$(dirname "$0")/.." && pwd)
NAME=""; KIND=3d; DIR=""; TITLE=""; GIT=1; OVERLAY=""; SAMPLE=""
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
    ""|*[!a-z0-9_]*|[0-9_]*) echo "usage: new-game.sh NAME (lowercase letters, digits, _) [--kind 3d|2d|tutorial2d] [--dir DIR] [--title T] [--no-git]" >&2; exit 2 ;;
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
    tactics3d) SRC=$ENGINE/templates/starter3d; SAMPLE=tactics3d ;;
    crpg) SRC=$ENGINE/templates/starter3d; SAMPLE=crpg3d ;;
    campaign) SRC=$ENGINE/templates/starter3d; SAMPLE=campaign3d ;;
    *) echo "new-game: --kind is 3d, 2d, tutorial2d a 2D starter: topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter, or a 3D starter: tactics3d crpg campaign" >&2; exit 2 ;;
esac
[ -n "$DIR" ] || DIR=./$NAME
[ -n "$TITLE" ] || TITLE=$NAME
if [ -e "$DIR" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    echo "new-game: $DIR exists and is not empty" >&2; exit 1
fi
mkdir -p "$DIR"
DIR=$(cd "$DIR" && pwd)
cp -R "$SRC"/. "$DIR"/
[ -n "$OVERLAY" ] && cp -R "$OVERLAY"/. "$DIR"/
if [ -n "$SAMPLE" ]; then # genre starter: the sample's sources, its package renamed
    cp "$ENGINE/examples/$SAMPLE"/*.odin "$DIR"/
    sed -i "s|^package $SAMPLE\$|package $NAME|" "$DIR"/*.odin
fi
cp "$ENGINE/templates/game/AGENTS.md" "$DIR/AGENTS.md"
mv "$DIR/gitignore.template" "$DIR/.gitignore"
REL=$(realpath --relative-to="$DIR" "$ENGINE" 2>/dev/null || echo "$ENGINE")
case "$REL" in ../../../*) REL=$ENGINE ;; esac # far away: absolute
# titles may hold any text but the sed delimiter and backslashes
ESC_TITLE=$(printf '%s' "$TITLE" | sed 's/[|\\&]/\\&/g')
find "$DIR" -type f \( -name '*.odin' -o -name 'Makefile' -o -name '*.md' -o -name '.gitignore' \) | while read -r f; do
    sed -i -e "s|__NAME__|$NAME|g" -e "s|__TITLE__|$ESC_TITLE|g" -e "s|__KIND__|$KIND|g" "$f"
done
sed -i "s|^VOIDENGINE ?= .*|VOIDENGINE ?= $REL|" "$DIR/Makefile"
if [ $GIT = 1 ] && command -v git >/dev/null 2>&1; then
    git -C "$DIR" init -q
fi
echo "new-game: $KIND game '$NAME' in $DIR (engine: $REL)"
echo "  cd $DIR && make smoke && make run"
