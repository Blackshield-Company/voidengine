# __TITLE__ on Void Engine (a 2D genre starter: tools/new-game.sh --kind __KIND__).
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../voidengine
ODIN ?= odin
NAME := __NAME__
FLAGS := -collection:voidengine=$(VOIDENGINE)/src

# The engine's pinned Odin (.odin-version) is checked before every build: a
# different compiler stops with what it found, the pin, the download link and
# the override (ODIN_STRICT=0 builds anyway, unsupported).
ODIN_STRICT ?= 1
.DEFAULT_GOAL := build
.PHONY: odin-version
odin-version:
	@test -f "$(VOIDENGINE)/tools/odin-version.sh" || { echo "error: VOIDENGINE=$(VOIDENGINE) is not a Void Engine checkout (no tools/odin-version.sh); run make VOIDENGINE=/path/to/voidengine ..." >&2; exit 1; }
	@ODIN="$(ODIN)" ODIN_STRICT=$(ODIN_STRICT) sh "$(VOIDENGINE)/tools/odin-version.sh" > /dev/null

build: odin-version
	$(ODIN) build . $(FLAGS) -out:$(NAME) -debug

release: odin-version
	$(ODIN) build . $(FLAGS) -out:$(NAME) -o:speed

check: odin-version
	$(ODIN) check . $(FLAGS) -no-entry-point

# headless: the built-in autopilot plays on two seeds and checks the game's invariants
smoke: build
	./$(NAME) --seed 1
	./$(NAME) --seed 2

# one frame rendered offscreen (software renderer)
shot: build
	./$(NAME) --seed 1 --shot shot.bmp

run: build
	./$(NAME)

clean:
	rm -f $(NAME) $(NAME).exe *.bmp

# Studio opens this folder as a project and runs `make edserver` for its
# document server (the engine's tools/edserver); scenes/main.vscene.json is
# this starter's editor scene (docs/HANDOFF.md).
.PHONY: edserver
edserver: odin-version
	$(ODIN) build $(VOIDENGINE)/tools/edserver -out:edserver
