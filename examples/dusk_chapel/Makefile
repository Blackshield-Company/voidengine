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

.PHONY: build release check smoke run assets shots package package-windows clean

build:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -debug

release:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -o:speed

check:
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

# One frame per moment of the slice into shots/ (opens a window).
shots: build
	mkdir -p shots
	for at in start fight altar relic; do ./$(NAME) --shot shots/$$at.ppm --at $$at; done

# PACK=1: one assets/data.vpak instead of loose files (engine docs/PACKAGING.md).
# Linux package: dist/$(NAME)-$(VERSION)-linux-x86_64.tar.gz (engine tools/package.sh)
package:
	sh $(VOIDENGINE)/tools/package.sh --name $(NAME) --version $(VERSION) --engine $(VOIDENGINE) --check --smoke-steps $(SMOKE_STEPS) $(if $(PACK),--pack)

# Windows x64 zip, cross-built on Linux (engine tools/windows/package-windows.sh);
# reruns the autopilot smoke from the unpacked zip under Wine when wine is installed.
package-windows:
	sh $(VOIDENGINE)/tools/package.sh --windows --name $(NAME) --title "Dusk Chapel" --version $(VERSION) --engine $(VOIDENGINE) --smoke-steps $(SMOKE_STEPS) $(if $(shell command -v wine),--check) $(if $(PACK),--pack)

clean:
	rm -rf $(NAME) dist shots

# Studio opens this folder as a project and runs `make edserver` for its
# document server (the engine's tools/edserver); scene and prefab paths are
# then relative to this folder, as the game reads them.
.PHONY: edserver
edserver:
	$(ODIN) build $(VOIDENGINE)/tools/edserver -out:edserver
