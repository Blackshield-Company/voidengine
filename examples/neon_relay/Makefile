# Neon Relay on Void Engine.
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../..
ODIN ?= odin
NAME := neon_relay
VERSION ?= $(shell git describe --tags --always 2>/dev/null || echo dev)
FLAGS := -collection:voidengine=$(VOIDENGINE)/src
SMOKE_STEPS := 1800

.PHONY: build release check smoke run shots package package-windows clean

build:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -debug

release:
	$(ODIN) build . $(FLAGS) -out:$(NAME) -o:speed

check:
	$(ODIN) check . $(FLAGS) -no-entry-point

# Headless: the autopilot plays the whole slice (fight, climb, data core) and checks
# invariants plus a save/load replay.
smoke: build
	./$(NAME) --smoke $(SMOKE_STEPS)

run: build
	./$(NAME)

# One frame per moment of the slice into shots/ (software renderer, no window).
shots: build
	mkdir -p shots
	for at in start fight core; do ./$(NAME) --shot shots/$$at.bmp --at $$at; done

# PACK=1: one assets/data.vpak instead of loose files (engine docs/PACKAGING.md).
# Linux package: dist/$(NAME)-$(VERSION)-linux-x86_64.tar.gz (engine tools/package.sh)
package:
	sh $(VOIDENGINE)/tools/package.sh --name $(NAME) --version $(VERSION) --engine $(VOIDENGINE) --check --smoke-steps $(SMOKE_STEPS) $(if $(PACK),--pack)

# Windows x64 zip, cross-built on Linux (engine tools/windows/package-windows.sh);
# reruns the autopilot smoke from the unpacked zip under Wine when wine is installed.
package-windows:
	sh $(VOIDENGINE)/tools/package.sh --windows --name $(NAME) --title "Neon Relay" --version $(VERSION) --engine $(VOIDENGINE) --smoke-steps $(SMOKE_STEPS) $(if $(shell command -v wine),--check) $(if $(PACK),--pack)

clean:
	rm -rf $(NAME) dist shots

# Studio opens this folder as a project and runs `make edserver` for its
# document server (the engine's tools/edserver); scene and prefab paths are
# then relative to this folder, as the game reads them.
.PHONY: edserver
edserver:
	$(ODIN) build $(VOIDENGINE)/tools/edserver -out:edserver
