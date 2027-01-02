# __TITLE__ on Void Engine.
# VOIDENGINE points at the engine checkout (default: a sibling folder); the
# engine is imported as the `voidengine` collection: import ve "voidengine:core".
VOIDENGINE ?= ../voidengine
ODIN ?= odin
NAME := __NAME__
VERSION ?= $(shell git describe --tags --always 2>/dev/null || echo dev)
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

smoke: build
	./$(NAME) --smoke 600

# one frame from the 3D renderer offscreen (no visible window) to shot.ppm
shot: build
	SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./$(NAME) --shot shot.ppm --size 960x540

run: build
	./$(NAME)

# PACK=1: one assets/data.vpak instead of loose files (engine docs/PACKAGING.md).
# Linux package: dist/$(NAME)-$(VERSION)-linux-x86_64.tar.gz (engine tools/package.sh)
package:
	sh $(VOIDENGINE)/tools/package.sh --name $(NAME) --version $(VERSION) --engine $(VOIDENGINE) --check $(if $(PACK),--pack)

# Windows x64 package, cross-built on Linux: dist/$(NAME)-$(VERSION)-windows-x86_64.zip
# (engine tools/windows/package-windows.sh; pinned deps are fetched once into
# ~/.cache/voidengine/win-deps). With Wine installed it also runs the smoke
# from the unpacked zip under Wine.
package-windows:
	sh $(VOIDENGINE)/tools/package.sh --windows --name $(NAME) --title "__TITLE__" --version $(VERSION) --engine $(VOIDENGINE) $(if $(shell command -v wine),--check) $(if $(PACK),--pack)

# Hot reload (Linux, hot.odin): the game code as game.so, which the running
# game (--hot) reloads when it changes. `make hot` builds both and plays;
# edit, then `make game.so` in another terminal.
.PHONY: game.so hot reload-check hot-check
game.so: odin-version
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:game.so -debug

hot: build game.so
	./$(NAME) --hot

# Headless proof: two builds of the code (HOT_CODE_VERSION 1 and 2), swapped
# halfway through a run, must end where a straight run ends.
reload-check: build
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:reload-a.so -define:HOT_CODE_VERSION=1
	$(ODIN) build . $(FLAGS) -build-mode:shared -out:reload-b.so -define:HOT_CODE_VERSION=2
	./$(NAME) --reload-check ./reload-a.so ./reload-b.so

# Windowed proof (offscreen unless SDL_VIDEODRIVER is set): play on build 1,
# switch to build 2 mid-run, keep the window, GPU resources and state, shoot.
hot-check: reload-check
	SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./$(NAME) --size 960x540 --hot-check ./reload-a.so ./reload-b.so hot-check.ppm

clean:
	rm -rf $(NAME) $(NAME).exe dist shot.ppm game.so reload-a.so reload-b.so hot-check.ppm

# Studio opens this folder as a project and runs `make edserver` for its
# document server (the engine's tools/edserver); scene and prefab paths are
# then relative to this folder, as the game reads them.
.PHONY: edserver
edserver: odin-version
	$(ODIN) build $(VOIDENGINE)/tools/edserver -out:edserver
