# VoidEngine Makefile
# Built with Odin + SDL2

ODIN := odin
OUT_DIR := .

# Pinned toolchain (docs/TOOLCHAIN.md): the Odin release tag in .odin-version is the
# single source of truth. Every build target checks the compiler first
# (tools/odin-version.sh): a different Odin stops with what was found, the pin,
# where to download it and how to override. ODIN_STRICT=0 turns that error into a
# warning (newer compilers usually build through the shims, results are not
# comparable); CI stays strict.
ODIN_PIN := $(shell cat $(dir $(lastword $(MAKEFILE_LIST))).odin-version 2>/dev/null)
ODIN_STRICT ?= 1

.PHONY: new voidmcp samples studio-check odin-version all build shmup demo puzzle void3d templar3d templar_valley edserver shared check test clean run run-demo run-puzzle run-void3d run-void3d-vk run-templar3d run-templar_valley onfoot-fixture vk-shaders vkport vk-port-check templates-check fbx-check blender-check plugins plugin-check

all: build

build: shmup demo puzzle void3d templar3d templar_valley

shmup: odin-version
	$(ODIN) build examples/shmup -out:$(OUT_DIR)/shmup -debug

demo: odin-version
	$(ODIN) build examples/demo -out:$(OUT_DIR)/demo -debug

puzzle: odin-version
	$(ODIN) build examples/puzzle -collection:voidengine=src -out:$(OUT_DIR)/puzzle -debug

void3d: odin-version vk-shaders
	$(ODIN) build examples/void3d -out:$(OUT_DIR)/void3d -debug

templar3d: odin-version
	$(ODIN) build examples/templar3d -out:$(OUT_DIR)/templar3d -debug

templar_valley: odin-version
	$(ODIN) build examples/templar_valley -out:$(OUT_DIR)/templar_valley -o:speed

vk-shaders:
	@mkdir -p examples/void3d/assets/shaders
	@cd src/core/shaders && if command -v glslc >/dev/null 2>&1; then \
		for f in vk_*.vert vk_*.frag; do \
			stage=vert; [ "$${f##*.}" = "frag" ] && stage=frag; \
			glslc -fshader-stage=$$stage $$f -o ../../../examples/void3d/assets/shaders/$$f.spv || exit 1; \
		done; \
	else \
		for f in vk_*.vert vk_*.frag; do \
			if [ ! -f "../../../examples/void3d/assets/shaders/$$f.spv" ]; then \
				echo "error: missing ../../../examples/void3d/assets/shaders/$$f.spv; install glslc to rebuild it" >&2; \
				exit 1; \
			fi; \
		done; \
		echo "glslc not found; using existing SPIR-V shaders"; \
	fi

# headless editor document server for the studio (docs/EDITOR-PROTOCOL.md)
edserver: odin-version
	$(ODIN) build tools/edserver -out:$(OUT_DIR)/edserver -debug

# Asset packs (src/core/asset_pack.odin): vpak build OUT ROOT DIR... / verify / list
vpak: odin-version
	$(ODIN) build tools/vpak -out:$(OUT_DIR)/vpak -o:speed

# MCP server (docs/ai/MCP.md): stdio, or --http PORT on 127.0.0.1
voidmcp: odin-version
	$(ODIN) build tools/voidmcp -out:$(OUT_DIR)/voidmcp -debug

# Vulkan port groundwork (docs/VULKAN-PORT.md): ./vkport --caps lists what the
# port needs from each device (headless); vk-port-check ports every gl3d
# shader to Vulkan GLSL and compiles it with glslc.
vkport: odin-version
	$(ODIN) build tools/vkport -out:$(OUT_DIR)/vkport

vk-port-check: vkport
	@sh tools/vk-port-check.sh $(OUT_DIR)/vkport

# New game for outside developers (docs/QUICKSTART.md): a minimal starter that
# builds against this engine, created outside it (default ../NAME).
#   make new NAME=mygame KIND=2d|3d [DIR=path] [TITLE="My Game"] [NOGIT=1]
# KIND defaults to 2d; any tools/new-game.sh --kind (genre starters) works too.
KIND ?= 2d
new: odin-version
	@if [ -z "$(NAME)" ]; then echo 'usage: make new NAME=mygame KIND=2d|3d [DIR=../mygame] [TITLE="My Game"]' >&2; exit 2; fi
	@sh tools/new-game.sh "$(NAME)" --kind "$(KIND)" --dir "$(if $(DIR),$(DIR),../$(NAME))" $(if $(TITLE),--title "$(TITLE)") $(if $(NOGIT),--no-git)
	@echo "  make shot renders one frame to an image without a window"

# Game templates (docs/GAME-READY.md): create a 3D and a 2D game outside the
# engine with tools/new-game.sh, type-check, smoke them headless, render the
# 2D one without a window and the 3D one offscreen, and package the 3D one (run from
# the unpacked archive). The two base games come from `make new`, as outside devs make them.
TEMPLATES_OUT ?= /tmp/voidengine-templates
templates-check: odin-version
	@rm -rf $(TEMPLATES_OUT) && mkdir -p $(TEMPLATES_OUT)
	@$(MAKE) -s new NAME=tpl3d KIND=3d DIR=$(TEMPLATES_OUT)/tpl3d TITLE="Template 3D" NOGIT=1 >/dev/null
	@$(MAKE) -s new NAME=tpl2d KIND=2d DIR=$(TEMPLATES_OUT)/tpl2d TITLE="Template 2D" NOGIT=1 >/dev/null
	@sh tools/new-game.sh tut2d --kind tutorial2d --dir $(TEMPLATES_OUT)/tut2d --title "Tutorial 2D" --no-git >/dev/null
	@set -e; for g in tpl3d tpl2d tut2d; do \
		$(MAKE) -s -C $(TEMPLATES_OUT)/$$g check smoke VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/$$g.log 2>&1 || { cat $(TEMPLATES_OUT)/$$g.log; exit 1; }; \
		grep '^SMOKE' $(TEMPLATES_OUT)/$$g.log; \
	done
	@$(MAKE) -s -C $(TEMPLATES_OUT)/tpl3d hot-check VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/hot.log 2>&1 || { cat $(TEMPLATES_OUT)/hot.log; exit 1; }
	@grep -E '^(RELOAD|HOT) ' $(TEMPLATES_OUT)/hot.log
	@cd $(TEMPLATES_OUT)/tpl2d && ./tpl2d --shot $(TEMPLATES_OUT)/tpl2d.bmp && echo "templates-check: 2D shot $(TEMPLATES_OUT)/tpl2d.bmp"
	@$(MAKE) -s -C $(TEMPLATES_OUT)/tpl3d shot VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/tpl3d-shot.log 2>&1 || { cat $(TEMPLATES_OUT)/tpl3d-shot.log; exit 1; }
	@test -s $(TEMPLATES_OUT)/tpl3d/shot.ppm && echo "templates-check: 3D shot $(TEMPLATES_OUT)/tpl3d/shot.ppm (offscreen)"
	@set -e; for k in $(STARTERS2D); do \
		sh tools/new-game.sh st_$$k --kind $$k --dir $(TEMPLATES_OUT)/st_$$k --title "Starter $$k" --no-git >/dev/null; \
		$(MAKE) -s -C $(TEMPLATES_OUT)/st_$$k check smoke shot VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/st_$$k.log 2>&1 || { cat $(TEMPLATES_OUT)/st_$$k.log; exit 1; }; \
		grep -E '^[A-Z]+ seed=1 ' $(TEMPLATES_OUT)/st_$$k.log | head -1; \
	done
	@cd $(TEMPLATES_OUT)/st_topdown && for m in title pause controls; do ./st_topdown --seed 1 --at start --menu $$m --shot menu-$$m.bmp > /dev/null && test -s menu-$$m.bmp; done && echo "templates-check: topdown starter menus (title, pause, controls) shot"
	@set -e; for k in $(STARTERS3D); do \
		sh tools/new-game.sh st_$$k --kind $$k --dir $(TEMPLATES_OUT)/st_$$k --title "Starter $$k" --no-git >/dev/null; \
		$(MAKE) -s -C $(TEMPLATES_OUT)/st_$$k check smoke shot VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/st_$$k.log 2>&1 || { cat $(TEMPLATES_OUT)/st_$$k.log; exit 1; }; \
		test -s $(TEMPLATES_OUT)/st_$$k/shot.ppm; \
		grep -E '^[A-Z0-9]+ seed=1 ' $(TEMPLATES_OUT)/st_$$k.log | head -1; \
	done
	@cd $(TEMPLATES_OUT)/tpl3d && sh $(CURDIR)/tools/package.sh --name tpl3d --version check --engine $(CURDIR) --check --pack > $(TEMPLATES_OUT)/package.log 2>&1 || { cat $(TEMPLATES_OUT)/package.log; exit 1; }
	@tail -1 $(TEMPLATES_OUT)/package.log
	@echo "templates-check: OK"

shared: odin-version
	$(ODIN) build src/core -build-mode:shared -out:$(OUT_DIR)/voidengine.so -debug

odin-version:
	@ODIN="$(ODIN)" ODIN_STRICT=$(ODIN_STRICT) sh tools/odin-version.sh

check: odin-version
	$(ODIN) check src/core -no-entry-point
	$(ODIN) check examples/shmup -no-entry-point
	$(ODIN) check examples/demo -no-entry-point
	$(ODIN) check examples/puzzle -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/ui_demo -no-entry-point
	$(ODIN) check examples/fighter -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/rts_skirmish -no-entry-point
	$(ODIN) check examples/kart_racer -no-entry-point
	$(ODIN) check examples/fps_arena -no-entry-point
	$(ODIN) check examples/mmo_server -no-entry-point
	$(ODIN) check examples/futsal -no-entry-point
	$(ODIN) check examples/void3d -no-entry-point
	$(ODIN) check examples/templar3d -no-entry-point
	$(ODIN) check examples/templar_valley -no-entry-point
	$(ODIN) check examples/templar_valley/onfoot -no-entry-point
	$(ODIN) check examples/physics3d -no-entry-point
	$(ODIN) check tools/edserver -no-entry-point
	$(ODIN) check tools/voidmcp -no-entry-point
	$(ODIN) check tools/vkport -no-entry-point
	$(ODIN) check tools/vpak -no-entry-point
	$(ODIN) check tools/fbxcheck -no-entry-point
	$(ODIN) check tools/gltfcheck -no-entry-point
	$(ODIN) check tools/bake -no-entry-point
	$(ODIN) check tools/plugincheck -no-entry-point
	@set -e; for s in $(SAMPLES2D) $(SAMPLES3D); do $(ODIN) check examples/$$s -collection:voidengine=src -no-entry-point; done
	$(ODIN) check examples/plugins/templar_tools -no-entry-point

test: odin-version
	@echo "Running engine tests..."
	$(ODIN) test tests/ -out:$(OUT_DIR)/voidengine-test

# Genre samples (GENRES.md G8): build each, run it headless on two seeds; each
# exits non-zero when one of its invariants breaks (rerun determinism, nobody in
# walls, peers == offline replay, ...). Shots go to $(SAMPLES_OUT).
SAMPLES := fighter rts_skirmish kart_racer fps_arena mmo_server futsal
# 2D genre starters (docs/GENRES.md "2D coverage"): import the engine as the
# `voidengine` collection so tools/new-game.sh --kind can copy them out.
SAMPLES2D := topdown_rpg twinstick tactics visual_novel card_battle topdown_racer metroidvania puzzle roguelike
STARTERS2D := topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter
# 3D genre samples (docs/GENRES.md "3D tactics and CRPG"): headless on two seeds,
# plus one frame from the 3D renderer offscreen; starters from templates/starter3d.
SAMPLES3D := tactics3d crpg3d campaign3d
STARTERS3D := tactics3d crpg campaign
SAMPLES_OUT ?= /tmp/voidengine-samples
samples: odin-version
	@mkdir -p $(SAMPLES_OUT)
	@set -e; for s in $(SAMPLES); do \
		$(ODIN) build examples/$$s -collection:engine=src -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed --shot $(SAMPLES_OUT)/$$s-$$seed.bmp; done; \
	done; \
	$(SAMPLES_OUT)/fighter --udp --seed 3 --shot $(SAMPLES_OUT)/fighter-udp-3.bmp; \
	$(ODIN) build examples/physics3d -out:$(SAMPLES_OUT)/physics3d; \
	$(SAMPLES_OUT)/physics3d --check; \
	for s in $(SAMPLES2D); do \
		$(ODIN) build examples/$$s -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed --shot $(SAMPLES_OUT)/$$s-$$seed.bmp; done; \
	done; \
	for s in $(SAMPLES3D); do \
		$(ODIN) build examples/$$s -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed; done; \
		SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} $(SAMPLES_OUT)/$$s --seed 1 --shot $(SAMPLES_OUT)/$$s-1.ppm --size 640x360 > $(SAMPLES_OUT)/$$s-shot.log 2>&1 || { cat $(SAMPLES_OUT)/$$s-shot.log; exit 1; }; \
		test -s $(SAMPLES_OUT)/$$s-1.ppm; \
	done

# FBX pipeline (docs/MIXAMO.md), needs Blender: the CC0 King's Walk becomes a
# Mixamo-shaped FBX with root travel, tools/fbx-to-gltf.sh converts it with and
# without --in-place, tools/fbxcheck compares both with the clip exported
# straight to glTF (rotations) and checks the root travel.
BLENDER ?= blender
FBX_OUT ?= /tmp/voidengine-fbx-check
FBX_KING := examples/templar3d/assets/quaternius_king.glb
fbx-check: odin-version
	@mkdir -p $(FBX_OUT)/glb
	@$(BLENDER) -b --factory-startup --python tools/blender/mixamo_like_fbx.py -- $(FBX_KING) Walk \
		$(FBX_OUT)/Walking.fbx --travel 1.5 --ref $(FBX_OUT)/ref.glb 2>&1 | grep -E '^MIXAMO-LIKE|Error'
	@cp $(FBX_OUT)/Walking.fbx $(FBX_OUT)/Walking_moving.fbx
	@BLENDER=$(BLENDER) sh tools/fbx-to-gltf.sh --in-place --out $(FBX_OUT)/glb $(FBX_OUT)/Walking.fbx
	@BLENDER=$(BLENDER) sh tools/fbx-to-gltf.sh --out $(FBX_OUT)/glb $(FBX_OUT)/Walking_moving.fbx
	@$(ODIN) build tools/fbxcheck -out:$(FBX_OUT)/fbxcheck
	@$(FBX_OUT)/fbxcheck $(FBX_KING) $(FBX_OUT)/ref.glb $(FBX_OUT)/glb/Walking.glb --in-place
	@$(FBX_OUT)/fbxcheck $(FBX_KING) $(FBX_OUT)/ref.glb $(FBX_OUT)/glb/Walking_moving.glb

# glTF round trip through Blender (docs/BLENDER.md), needs Blender: the King
# goes to a .blend and back out with a scripted material edit, the Knight
# straight through; tools/gltfcheck finds both pose and look like the
# originals (bar the edit), and must catch an undeclared geometry change.
RT_OUT ?= /tmp/voidengine-blender-check
RT_KNIGHT := examples/templar3d/assets/kaykit_knight.glb
blender-check: odin-version
	@mkdir -p $(RT_OUT)
	@BLENDER=$(BLENDER) sh tools/gltf-roundtrip.sh to-blend $(FBX_KING) $(RT_OUT)/king.blend
	@GLTF_EDIT_MATERIAL=Blue GLTF_EDIT_COLOR=0.30,0.03,0.03 BLENDER=$(BLENDER) sh tools/gltf-roundtrip.sh \
		to-gltf $(RT_OUT)/king.blend $(RT_OUT)/king_red.glb --edit tools/blender/edits/tint_material.py
	@BLENDER=$(BLENDER) sh tools/gltf-roundtrip.sh roundtrip $(RT_KNIGHT) $(RT_OUT)/knight.glb
	@BLENDER=$(BLENDER) sh tools/gltf-roundtrip.sh roundtrip $(FBX_KING) $(RT_OUT)/king_lifted.glb \
		--edit tools/blender/edits/raise_mesh.py
	@$(ODIN) build tools/gltfcheck -out:$(RT_OUT)/gltfcheck
	@$(RT_OUT)/gltfcheck $(FBX_KING) $(RT_OUT)/king_red.glb --material Blue=0.30,0.03,0.03
	@$(RT_OUT)/gltfcheck $(RT_KNIGHT) $(RT_OUT)/knight.glb
	@if $(RT_OUT)/gltfcheck $(FBX_KING) $(RT_OUT)/king_lifted.glb > $(RT_OUT)/lifted.log; then \
		echo "GLTFCHECK negative FAIL: a lifted mesh passed"; exit 1; \
	else echo "GLTFCHECK negative OK: $$(grep -c mismatch $(RT_OUT)/lifted.log) mismatches on the lifted mesh"; fi

# Editor plugins (docs/EDITOR-PLUGINS.md): the example plugin's library next to
# its manifest, then tools/plugincheck runs its commands through the editor
# protocol as Studio does (one undo step each, failure undone, reload on change).
plugins: odin-version
	$(ODIN) build examples/plugins/templar_tools -build-mode:shared -out:examples/plugins/templar_tools.so

PLUGIN_OUT ?= /tmp/voidengine-plugin-check
plugin-check: plugins
	@mkdir -p $(PLUGIN_OUT)
	@$(ODIN) build tools/plugincheck -out:$(PLUGIN_OUT)/plugincheck
	@$(PLUGIN_OUT)/plugincheck

# Studio (TypeScript) type-check + lint, offline once `npm ci` has run in studio/.
studio-check:
	@if [ -x studio/node_modules/.bin/tsc ]; then \
		cd studio && ./node_modules/.bin/tsc -p tsconfig.app.json --noEmit && ./node_modules/.bin/tsc -p tsconfig.node.json --noEmit && ./node_modules/.bin/oxlint && echo "studio-check: clean"; \
	else echo "studio-check: run 'npm ci' in studio/ first (lockfile pinned)"; fi

clean:
	rm -f shmup demo puzzle void3d templar3d templar_valley edserver voidmcp vkport voidengine.so voidengine-test $(SAMPLES) $(SAMPLES2D)

run: shmup
	./shmup

run-demo: demo
	./demo

run-puzzle: puzzle
	./puzzle

run-void3d: void3d
	./void3d --backend gl

run-templar3d: templar3d
	./templar3d

run-templar_valley: templar_valley
	./templar_valley

# 3D-3 on-foot T-PARITY routes, headless (valley route needs fetched assets)
onfoot-fixture: templar_valley
	./templar_valley --fixture all

run-void3d-vk: void3d
	./void3d --backend vk

bench-void3d: void3d
	./void3d --backend gl --bench 600
	./void3d --backend vk --bench 600
