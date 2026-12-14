# Dusk Chapel on Void Engine.
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../..
ODIN ?= odin
BLENDER ?= blender
NAME := dusk_chapel
VERSION ?= $(shell git describe --tags --always 2>/dev/null || echo dev)
FLAGS := -collection:voidengine=$(VOIDENGINE)/src
SMOKE_STEPS := 2400
# FROM=DIR: copy assets from a local mirror (same layout) before downloading
FETCH_FROM := $(if $(FROM),--from $(FROM),)

.PHONY: build release check smoke run assets bake shots package package-windows clean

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

# Headless: an autopilot plays the slice and checks it, plus a save/load replay.
smoke: build
	./$(NAME) --smoke $(SMOKE_STEPS)

run: build
	./$(NAME)

# Fetch (and verify) the CC0 assets, then build the chapel in Blender when missing.
assets:
	python3 tools/fetch_assets.py $(FETCH_FROM)
	[ -f assets/generated/church.glb ] || $(BLENDER) -b --factory-startup --python tools/gen_chapel.py
	$(MAKE) bake

# Bake the lighting the level places (bake_volume, reflection_probe and
# bake_lighting nodes in scenes/level.vscene.json) into assets/generated/bake
# with the engine's bake tool; only what is missing or stale is baked.
# `make bake BAKE_FLAGS=--force` bakes everything again, --check only checks.
bake: odin-version
	$(ODIN) build $(VOIDENGINE)/tools/bake -out:bake-tool -o:speed
	./bake-tool scenes/level.vscene.json $(BAKE_FLAGS)

# One frame per moment of the slice into shots/ (opens a window).
shots: build
	mkdir -p shots
	for at in start fight altar relic; do ./$(NAME) --shot shots/$$at.ppm --at $$at; done

# Hot reload (Linux, hot.odin): the game code as game.so, which the running
# game (--hot) reloads when it changes. `make hot` builds both and plays;
# edit, then `make game.so` in another terminal.
.PHONY: game.so hot reload-check hot-check
game.so: odin-version
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:game.so -debug

hot: build game.so
	./$(NAME) --hot

# Headless proof: two builds of the code (HOT_CODE_VERSION 1 and 2), swapped
# halfway through an autopilot run, must end where a straight run ends.
reload-check: build
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:reload-a.so -define:HOT_CODE_VERSION=1
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:reload-b.so -define:HOT_CODE_VERSION=2
	./$(NAME) --reload-check ./reload-a.so ./reload-b.so

# Windowed proof (offscreen unless SDL_VIDEODRIVER is set): the autopilot on
# build 1, switch to build 2 mid-fight, keep window, GPU state and simulation.
hot-check: reload-check
	mkdir -p shots
	SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./$(NAME) --size 1280x720 --hot-check ./reload-a.so ./reload-b.so shots/hot-check.ppm

# PACK=1: one assets/data.vpak instead of loose files (engine docs/PACKAGING.md).
# Linux package: dist/$(NAME)-$(VERSION)-linux-x86_64.tar.gz (engine tools/package.sh)
package:
	sh $(VOIDENGINE)/tools/package.sh --name $(NAME) --version $(VERSION) --engine $(VOIDENGINE) --check --smoke-steps $(SMOKE_STEPS) $(if $(PACK),--pack)

# Windows x64 zip, cross-built on Linux (engine tools/windows/package-windows.sh);
# reruns the autopilot smoke from the unpacked zip under Wine when wine is installed.
package-windows:
	sh $(VOIDENGINE)/tools/package.sh --windows --name $(NAME) --title "Dusk Chapel" --version $(VERSION) --engine $(VOIDENGINE) --smoke-steps $(SMOKE_STEPS) $(if $(shell command -v wine),--check) $(if $(PACK),--pack)

clean:
	rm -rf $(NAME) bake-tool dist shots game.so reload-a.so reload-b.so

# Studio opens this folder as a project and runs `make edserver` for its
# document server (the engine's tools/edserver); scene and prefab paths are
# then relative to this folder, as the game reads them.
.PHONY: edserver
edserver: odin-version
	$(ODIN) build $(VOIDENGINE)/tools/edserver -out:edserver
