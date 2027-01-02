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

.PHONY: vk-scenes editor-check kind-scenes new voidmcp samples studio-check odin-version all build shmup demo puzzle void3d templar3d templar_valley edserver shared check test starter-menu-test clean run run-demo run-puzzle run-void3d run-void3d-vk run-templar3d run-templar_valley onfoot-fixture vk-shaders vkport vk-port-check vk-parity templates-check fbx-check blender-check plugins plugin-check

all: build

build: shmup demo puzzle void3d templar3d templar_valley

shmup: odin-version
	$(ODIN) build examples/shmup -collection:voidengine=src -out:$(OUT_DIR)/shmup -debug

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

# Vulkan SPIR-V. With glslc every shader is compiled into a git-ignored folder that void3d prefers, so a
# build never touches the committed .spv files; without glslc void3d uses the committed ones. After a shader
# change, refresh the committed files on purpose: make vk-shaders VK_SPV_OUT=examples/void3d/assets/shaders
# built/ is emptied first and filled only once every shader has compiled (in a temporary folder beside it), so a
# failed build, a removed glslc or a refresh never leaves old or partial shaders that win over the committed ones.
VK_SPV_COMMITTED := examples/void3d/assets/shaders
VK_SPV_OUT ?= $(VK_SPV_COMMITTED)/built
# only .spv files and then empty folders: never a recursive delete
VK_SPV_DROP_BUILT = rm -f examples/void3d/assets/shaders/built/*.spv examples/void3d/assets/shaders/built.*/*.spv; \
	rmdir examples/void3d/assets/shaders/built examples/void3d/assets/shaders/built.* 2>/dev/null || true
vk-shaders:
	@$(VK_SPV_DROP_BUILT)
	@if command -v glslc >/dev/null 2>&1; then \
		tmp=$$(mktemp -d examples/void3d/assets/shaders/built.XXXXXX) || exit 1; \
		trap 'rm -f "$$tmp"/*.spv; rmdir "$$tmp"' EXIT; trap 'exit 1' HUP INT TERM; \
		for f in src/core/shaders/vk_*.vert src/core/shaders/vk_*.frag; do \
			glslc $$f -o "$$tmp/$${f##*/}.spv" || exit 1; \
		done; \
		mkdir -p "$(VK_SPV_OUT)" && mv -f "$$tmp"/*.spv "$(VK_SPV_OUT)/"; \
	else \
		for f in src/core/shaders/vk_*.vert src/core/shaders/vk_*.frag; do \
			if [ ! -f "$(VK_SPV_COMMITTED)/$${f##*/}.spv" ]; then \
				echo "error: missing $(VK_SPV_COMMITTED)/$${f##*/}.spv; install glslc to rebuild it" >&2; \
				exit 1; \
			fi; \
		done; \
		echo "glslc not found; using existing SPIR-V shaders"; \
	fi

# headless editor document server for the studio (docs/EDITOR-PROTOCOL.md)
edserver: odin-version
	$(ODIN) build tools/edserver -out:$(OUT_DIR)/edserver -debug

# Editor scenes of every project kind (templates/scenes/<kind>.vscene.json,
# copied by tools/new-game.sh to scenes/main.vscene.json); built from
# src/core/editor_components.odin, tests/test_editor_components.odin keeps them current.
kind-scenes: edserver
	./edserver --kind-scenes templates/scenes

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

# Vulkan port M1 parity: the empty templar_valley frame (sky + tonemap) on
# both backends, offscreen, compared within 2/255. VE_VK_VALIDATION=1 adds the
# validation layers (the run fails on any error).
vk-parity: templar_valley
	@mkdir -p $(OUT_DIR)/.vk-parity
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --empty-frame $(OUT_DIR)/.vk-parity/gl.png --backend gl --size 1280x720
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --empty-frame $(OUT_DIR)/.vk-parity/vk.png --backend vk --size 1280x720
	python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl.png $(OUT_DIR)/.vk-parity/vk.png
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --mesh-frame $(OUT_DIR)/.vk-parity/gl-mesh.png --backend gl --size 1280x720
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --mesh-frame $(OUT_DIR)/.vk-parity/vk-mesh.png --backend vk --size 1280x720
	python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-mesh.png $(OUT_DIR)/.vk-parity/vk-mesh.png --diff $(OUT_DIR)/.vk-parity/diff-mesh.png --outliers 64
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --skin-frame $(OUT_DIR)/.vk-parity/gl-skin.png --backend gl --size 1280x720
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --skin-frame $(OUT_DIR)/.vk-parity/vk-skin.png --backend vk --size 1280x720
	python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-skin.png $(OUT_DIR)/.vk-parity/vk-skin.png --diff $(OUT_DIR)/.vk-parity/diff-skin.png --outliers 64
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --terrain-frame $(OUT_DIR)/.vk-parity/gl-terrain.png --backend gl --size 1280x720
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --terrain-frame $(OUT_DIR)/.vk-parity/vk-terrain.png --backend vk --size 1280x720
	python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-terrain.png $(OUT_DIR)/.vk-parity/vk-terrain.png --diff $(OUT_DIR)/.vk-parity/diff-terrain.png --outliers 128
	@for k in mesh skin terrain; do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-post.png --frame-post --backend $$b --size 1280x720 || exit 1; \
		done; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-post.png $(OUT_DIR)/.vk-parity/vk-$$k-post.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-post.png --outliers 192 || exit 1; \
	done
	@for k in empty mesh skin terrain; do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-cine.png --frame-taa --frame-post --frame-cine --backend $$b --size 1280x720 || exit 1; \
		done; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-cine.png $(OUT_DIR)/.vk-parity/vk-$$k-cine.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-cine.png --outliers 128 || exit 1; \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-taa.png --frame-taa --backend $$b --size 1280x720 || exit 1; \
		done; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-taa.png $(OUT_DIR)/.vk-parity/vk-$$k-taa.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-taa.png --outliers 256 || exit 1; \
	done
	@for k in empty mesh skin terrain; do \
		for m in spatial temporal; do \
			taa=; test $$m = temporal && taa=--frame-taa; \
			for b in gl vk; do \
				SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-$$m.png $$taa --frame-post --frame-upscale $$m --backend $$b --size 1280x720 || exit 1; \
			done; \
			python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-$$m.png $(OUT_DIR)/.vk-parity/vk-$$k-$$m.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-$$m.png --outliers 256 || exit 1; \
		done; \
	done
	@for k in mesh skin terrain; do \
		for taa in "" --frame-taa; do \
			for b in gl vk; do \
				SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-fog$$taa.png --frame-fog $$taa --backend $$b --size 1280x720 || exit 1; \
			done; \
			python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-fog$$taa.png $(OUT_DIR)/.vk-parity/vk-$$k-fog$$taa.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-fog$$taa.png --outliers 256 || exit 1; \
		done; \
	done
	@for k in empty terrain; do \
		for taa in "" --frame-taa; do \
			for b in gl vk; do \
				SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-clouds$$taa.png --frame-clouds $$taa --backend $$b --size 1280x720 || exit 1; \
			done; \
			python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-clouds$$taa.png $(OUT_DIR)/.vk-parity/vk-$$k-clouds$$taa.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-clouds$$taa.png --outliers 256 || exit 1; \
		done; \
	done
	@for k in mesh terrain; do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --$$k-frame $(OUT_DIR)/.vk-parity/$$b-$$k-ssr.png --frame-taa --frame-ssr --backend $$b --size 1280x720 || exit 1; \
		done; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$k-ssr.png $(OUT_DIR)/.vk-parity/vk-$$k-ssr.png --diff $(OUT_DIR)/.vk-parity/diff-$$k-ssr.png --outliers 1536 || exit 1; \
	done
	$(ODIN) build examples/world_lab -collection:voidengine=src -out:$(OUT_DIR)/.vk-parity/world_lab
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/.vk-parity/world_lab --stream-frame $(OUT_DIR)/.vk-parity/gl-stream.ppm --backend gl
	SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/.vk-parity/world_lab --stream-frame $(OUT_DIR)/.vk-parity/vk-stream.ppm --backend vk
	python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-stream.ppm $(OUT_DIR)/.vk-parity/vk-stream.ppm --diff $(OUT_DIR)/.vk-parity/diff-stream.png --outliers 128

# The M2 acceptance scenes: three look shots of the game itself, post off, on both backends
# (examples/templar_valley/vk_scene.odin). Needs the game's downloaded assets, so it is not part of the gate.
# The limit is a regression guard (edge and texture-filter pixels), not the 2/255 acceptance bar.
VK_SCENES := village-close forest-floor knight-close
# Acceptance (docs/VULKAN-PORT.md): at most 0.3 % of a 1280x720 frame over 2/255 against OpenGL, the Vulkan
# frame identical when rendered twice, and validation clean (the game exits 1 on any message).
VK_SCENE_OUTLIERS := 2765
# with every post pass and TAA on (--scene-post): 1%, agreed 2026-12-24, see docs/VULKAN-PORT.md
VK_SCENE_POST_OUTLIERS := 9216
vk-scenes: templar_valley
	@test -f examples/templar_valley/assets/generated/layer0_albedo.png || { echo "vk-scenes: no assets (examples/templar_valley/ASSETS.md)"; exit 1; }
	@mkdir -p $(OUT_DIR)/.vk-parity
	@for n in $(VK_SCENES); do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/$$b-$$n.png --tree-impostors --oct-impostors --backend $$b --size 1280x720 > $(OUT_DIR)/.vk-parity/$$b-$$n.log 2>&1 || { echo "vk-scenes: $$n failed on $$b"; tail -5 $(OUT_DIR)/.vk-parity/$$b-$$n.log; exit 1; }; \
		done; \
		grep 'Vulkan validation' $(OUT_DIR)/.vk-parity/vk-$$n.log; \
		echo "vk-scenes: $$n"; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$n.png $(OUT_DIR)/.vk-parity/vk-$$n.png --diff $(OUT_DIR)/.vk-parity/diff-$$n.png --outliers $(VK_SCENE_OUTLIERS) || exit 1; \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk2-$$n.png --tree-impostors --oct-impostors --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk2-$$n.log 2>&1 || { echo "vk-scenes: $$n failed on the second Vulkan run"; exit 1; }; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n.png $(OUT_DIR)/.vk-parity/vk2-$$n.png --max 0 --outliers 0 > /dev/null || { echo "vk-scenes: $$n is not repeatable on Vulkan"; exit 1; }; \
	done
	@for n in $(VK_SCENES); do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/$$b-$$n-post.png --tree-impostors --oct-impostors --scene-post --backend $$b --size 1280x720 > $(OUT_DIR)/.vk-parity/$$b-$$n-post.log 2>&1 || { echo "vk-scenes: $$n failed on $$b"; tail -5 $(OUT_DIR)/.vk-parity/$$b-$$n-post.log; exit 1; }; \
		done; \
		grep 'Vulkan validation' $(OUT_DIR)/.vk-parity/vk-$$n-post.log; \
		echo "vk-scenes: $$n, post passes on"; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$n-post.png $(OUT_DIR)/.vk-parity/vk-$$n-post.png --diff $(OUT_DIR)/.vk-parity/diff-$$n-post.png --outliers $(VK_SCENE_POST_OUTLIERS) || exit 1; \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk2-$$n-post.png --tree-impostors --oct-impostors --scene-post --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk2-$$n-post.log 2>&1 || { echo "vk-scenes: $$n failed on the second Vulkan run"; exit 1; }; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n-post.png $(OUT_DIR)/.vk-parity/vk2-$$n-post.png --max 0 --outliers 0 > /dev/null || { echo "vk-scenes: $$n is not repeatable on Vulkan"; exit 1; }; \
	done
	@# epic quality: reflections and screen-space GI too
	@for n in $(VK_SCENES); do \
		for b in gl vk; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/$$b-$$n-epic.png --tree-impostors --oct-impostors --scene-post --quality epic --backend $$b --size 1280x720 > $(OUT_DIR)/.vk-parity/$$b-$$n-epic.log 2>&1 || { echo "vk-scenes: $$n at epic quality failed on $$b"; exit 1; }; \
		done; \
		echo "vk-scenes: $$n, epic quality"; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/gl-$$n-epic.png $(OUT_DIR)/.vk-parity/vk-$$n-epic.png --diff $(OUT_DIR)/.vk-parity/diff-$$n-epic.png --outliers $(VK_SCENE_POST_OUTLIERS) || exit 1; \
	done
	@# the ray-query scene: camera rays stop where the picture was drawn
	@for n in $(VK_SCENES); do \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-rt.png --tree-impostors --oct-impostors --rt-check --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-rt.log 2>&1 || { grep vk3d_rt $(OUT_DIR)/.vk-parity/vk-$$n-rt.log; echo "vk-scenes: $$n: rays disagree with the picture"; exit 1; }; \
		echo "vk-scenes: $$n, rays"; grep vk3d_rt $(OUT_DIR)/.vk-parity/vk-$$n-rt.log; \
	done
	@# traced sun shadows: finer than the maps, so not the same picture, but close to it
	@for n in $(VK_SCENES); do \
		for m in "" --rt-shadows; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-sun$$m.png --tree-impostors --oct-impostors --quality epic $$m --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-sun$$m.log 2>&1 || { tail -5 $(OUT_DIR)/.vk-parity/vk-$$n-sun$$m.log; exit 1; }; \
		done; \
		echo "vk-scenes: $$n, traced sun shadows"; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n-sun.png $(OUT_DIR)/.vk-parity/vk-$$n-sun--rt-shadows.png --outliers 92160 || exit 1; \
	done
	@# traced reflections after rain, over the screen-space ones: a different picture, but not a very different one
	@for n in $(VK_SCENES); do \
		for m in "" --rt-reflections; do \
			SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-wet$$m.png --tree-impostors --oct-impostors --scene-post --quality epic --wet $$m --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-wet$$m.log 2>&1 || { tail -5 $(OUT_DIR)/.vk-parity/vk-$$n-wet$$m.log; exit 1; }; \
		done; \
		echo "vk-scenes: $$n, traced reflections"; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n-wet.png $(OUT_DIR)/.vk-parity/vk-$$n-wet--rt-reflections.png --outliers 92160 || exit 1; \
	done
	@# traced bounce light: against the CPU tracer in a small scene, then in the scenes
	@SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --rt-gi-check > $(OUT_DIR)/.vk-parity/vk-gi-check.log 2>&1 || { grep vk3d_ddgi $(OUT_DIR)/.vk-parity/vk-gi-check.log; echo "vk-scenes: the GPU's bounce light is not the CPU's"; exit 1; }; \
	grep vk3d_ddgi $(OUT_DIR)/.vk-parity/vk-gi-check.log
	@for n in $(VK_SCENES); do \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-all.png --tree-impostors --oct-impostors --scene-post --quality epic --wet --rt-gi --rt-reflections --rt-shadows --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-all.log 2>&1 || { tail -5 $(OUT_DIR)/.vk-parity/vk-$$n-all.log; exit 1; }; \
		echo "vk-scenes: $$n, everything traced"; \
	done
	@# occlusion culling: the same instances kept as on GL, and not a pixel changed
	@for n in $(VK_SCENES); do \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/gl-$$n-cull.png --tree-impostors --oct-impostors --gpu-cull --hiz-stats --backend gl --size 1280x720 > $(OUT_DIR)/.vk-parity/gl-$$n-cull.log 2>&1 || { echo "vk-scenes: $$n with --gpu-cull failed on gl"; exit 1; }; \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-cull.png --tree-impostors --oct-impostors --gpu-cull --hiz-stats --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-cull.log 2>&1 || { echo "vk-scenes: $$n with --gpu-cull failed on vk"; exit 1; }; \
		g=$$(grep -o '[0-9]* of [0-9]* instances drawn' $(OUT_DIR)/.vk-parity/gl-$$n-cull.log | head -1); \
		v=$$(grep -o '[0-9]* of [0-9]* instances drawn' $(OUT_DIR)/.vk-parity/vk-$$n-cull.log | head -1); \
		test -n "$$g" && test "$$g" = "$$v" || { echo "vk-scenes: $$n culls differently: GL $$g, Vulkan $$v"; exit 1; }; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n.png $(OUT_DIR)/.vk-parity/vk-$$n-cull.png --max 0 --outliers 0 > /dev/null || { echo "vk-scenes: $$n changes with culling on"; exit 1; }; \
		echo "vk-scenes: $$n with Hi-Z culling: $$v on both, same picture"; \
	done
	@# meshlet culling: as many draws as on GL. The picture may change only where
	@# surfaces share a depth: meshlets reorder a model's triangles
	@for n in $(VK_SCENES); do \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/gl-$$n-mesh.png --tree-impostors --oct-impostors --gpu-meshlets --hiz-stats --backend gl --size 1280x720 > $(OUT_DIR)/.vk-parity/gl-$$n-mesh.log 2>&1 || { echo "vk-scenes: $$n with --gpu-meshlets failed on gl"; exit 1; }; \
		SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/vk-$$n-mesh.png --tree-impostors --oct-impostors --gpu-meshlets --hiz-stats --backend vk --size 1280x720 > $(OUT_DIR)/.vk-parity/vk-$$n-mesh.log 2>&1 || { echo "vk-scenes: $$n with --gpu-meshlets failed on vk"; exit 1; }; \
		g=$$(grep -o '[0-9]* draws (merged runs) for [0-9]*' $(OUT_DIR)/.vk-parity/gl-$$n-mesh.log | head -1); \
		v=$$(grep -o '[0-9]* draws (merged runs) for [0-9]*' $(OUT_DIR)/.vk-parity/vk-$$n-mesh.log | head -1); \
		test -n "$$g" && test "$$g" = "$$v" || { echo "vk-scenes: $$n culls meshlets differently: GL $$g, Vulkan $$v"; exit 1; }; \
		python3 tools/vk-parity.py $(OUT_DIR)/.vk-parity/vk-$$n.png $(OUT_DIR)/.vk-parity/vk-$$n-mesh.png --outliers 32 > /dev/null || { echo "vk-scenes: $$n changes with meshlets on"; exit 1; }; \
		echo "vk-scenes: $$n with meshlets: $$v on both"; \
	done

# New game for outside developers (docs/QUICKSTART.md): a starter that builds
# against this engine, created outside it (default ../NAME).
#   make new NAME=mygame KIND=<kind> [DIR=path] [TITLE="My Game"] [NOGIT=1]
# KIND defaults to 2d; every kind of tools/new-game.sh --kind works (KINDS).
KIND ?= 2d
KINDS = 3d 2d tutorial2d $(STARTERS2D) $(STARTERS3D)
new: odin-version
	@if [ -z "$(NAME)" ]; then \
		echo 'usage: make new NAME=mygame [KIND=kind] [DIR=../mygame] [TITLE="My Game"] [NOGIT=1]' >&2; \
		echo '  KIND (default 2d): 3d (3D third-person template), 2d (2D platformer template), tutorial2d (the 2D tutorial, done),' >&2; \
		echo '        2D genre starters: $(STARTERS2D),' >&2; \
		echo '        3D genre starters: $(STARTERS3D)' >&2; \
		exit 2; fi
	@sh tools/new-game.sh "$(NAME)" --kind "$(KIND)" --dir "$(if $(DIR),$(DIR),../$(NAME))" $(if $(TITLE),--title "$(TITLE)") $(if $(NOGIT),--no-git)
	@echo "  make shot renders one frame to an image without a window"

# Game templates and starters (docs/GAME-READY.md): `make new` every kind
# (KINDS) outside the engine, as outside devs make them, then check, smoke
# (headless) and shot (2D without a window, 3D offscreen) each one with the
# game's own Makefile; the topdown starter's and the 2D template's menu pages
# are shot too, the 3D template is hot-reloaded and packaged (run from the
# unpacked archive). First the starter-menu-test suite (the real 2D template and
# topdown menus), which `make test` leaves out.
TEMPLATES_OUT ?= /tmp/voidengine-templates
templates-check: odin-version
	@$(MAKE) -s starter-menu-test > $(TEMPLATES_OUT)-starter-menu-test.log 2>&1 || { cat $(TEMPLATES_OUT)-starter-menu-test.log; echo "templates-check: starter-menu-test failed"; exit 1; }
	@echo "templates-check: starter-menu-test $$(grep -oE 'Finished [0-9]+ tests' $(TEMPLATES_OUT)-starter-menu-test.log)"
	@rm -rf $(TEMPLATES_OUT) && mkdir -p $(TEMPLATES_OUT)
	@set -e; n=0; for k in $(KINDS); do \
		g=k_$$k; \
		$(MAKE) -s new NAME=$$g KIND=$$k DIR=$(TEMPLATES_OUT)/$$g TITLE="Kind $$k" NOGIT=1 > $(TEMPLATES_OUT)/$$g-new.log 2>&1 || { cat $(TEMPLATES_OUT)/$$g-new.log; exit 1; }; \
		$(MAKE) -s -C $(TEMPLATES_OUT)/$$g check smoke shot VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/$$g.log 2>&1 || { echo "templates-check: KIND=$$k failed"; cat $(TEMPLATES_OUT)/$$g.log; exit 1; }; \
		shot=$$(ls $(TEMPLATES_OUT)/$$g/shot.bmp $(TEMPLATES_OUT)/$$g/shot.ppm 2>/dev/null | head -1); \
		test -s "$$shot" || { echo "templates-check: KIND=$$k wrote no shot"; exit 1; }; \
		echo "templates-check: KIND=$$k check smoke shot OK: $$(grep -E '^[A-Z][A-Z0-9]* ' $(TEMPLATES_OUT)/$$g.log | head -1 | cut -c1-110)"; \
		n=$$((n + 1)); \
	done; echo "templates-check: $$n kinds made with make new, checked, smoked and shot"
	@cd $(TEMPLATES_OUT)/k_topdown && for m in title pause controls; do ./k_topdown --seed 1 --at start --menu $$m --shot menu-$$m.bmp > /dev/null && test -s menu-$$m.bmp; done && echo "templates-check: topdown starter menus (title, pause, controls) shot"
	@cd $(TEMPLATES_OUT)/k_2d && for m in title pause settings controls; do ./k_2d --shot menu-$$m.bmp --menu $$m > /dev/null && test -s menu-$$m.bmp; done && echo "templates-check: 2d template menus (title, pause, settings, controls) shot"
	@cd $(TEMPLATES_OUT)/k_shmup && ./k_shmup --seed 1 --shot menu-title.bmp --menu title > /dev/null && ./k_shmup --seed 1 --shot result-win.bmp --result win > /dev/null && ./k_shmup --seed 1 --shot result-lose.bmp --result lose > /dev/null && test -s menu-title.bmp && test -s result-win.bmp && test -s result-lose.bmp && ./k_shmup --hell --seed 1 --shot hell.bmp --at phase2 > /dev/null && test -s hell.bmp && echo "templates-check: shmup starter title, result (win, lose) and bullet-hell phase 2 shot"
	@cd $(TEMPLATES_OUT)/k_roguelike && for a in "--menu title" "--result win" "--result lose" "--at floor2"; do ./k_roguelike --seed 1 --shot rl.bmp $$a > /dev/null && test -s rl.bmp && rm rl.bmp; done && echo "templates-check: roguelike starter title, result (win, lose) and floor 2 shot"
	@cd $(TEMPLATES_OUT)/k_physpuzzle && for a in "--menu title" "--result win" "--result lose" "--at build"; do ./k_physpuzzle --seed 1 --shot pp.bmp $$a > /dev/null && test -s pp.bmp && rm pp.bmp; done && echo "templates-check: physpuzzle starter title, result (win, lose) and build shot"
	@cd $(TEMPLATES_OUT)/k_fourx && for a in "--menu title" "--result win" "--result lose" "--turn 40"; do ./k_fourx --seed 1 --shot fx.bmp $$a > /dev/null && test -s fx.bmp && rm fx.bmp; done && echo "templates-check: fourx starter title, result (win, lose) and turn 40 shot"
	@cd $(TEMPLATES_OUT)/k_farm && for a in "--menu title" "--result win" "--result lose" "--day 4 --hour 20.5" "--day 9 --hour 9 --weather rain"; do ./k_farm --seed 1 --shot fm.bmp $$a > /dev/null && test -s fm.bmp && rm fm.bmp; done && echo "templates-check: farm starter title, result (win, lose), night and rain shot"
	@cd $(TEMPLATES_OUT)/k_towerdef && for a in "--menu title" "--result win" "--result lose" "--wave 12"; do ./k_towerdef --seed 1 --shot td.bmp $$a > /dev/null && test -s td.bmp && rm td.bmp; done && echo "templates-check: towerdef starter title, result (win, lose) and wave 12 shot"
	@cd $(TEMPLATES_OUT)/k_moba && for a in "--menu title" "--result win" "--result lose" "--time 120 --net-stats"; do ./k_moba --seed 1 --shot mb.bmp $$a > /dev/null && test -s mb.bmp && rm mb.bmp; done && echo "templates-check: moba starter title, result (win, lose) and a fight with the network panel shot"
	@cd $(TEMPLATES_OUT)/k_autobattler && for a in "--menu title" "--result win" "--result lose" "--round 6 --at shop" "--round 5 --net-stats"; do ./k_autobattler --seed 1 --shot ab.bmp $$a > /dev/null && test -s ab.bmp && rm ab.bmp; done && echo "templates-check: autobattler starter title, result (win, lose), shop and battle with the network panel shot"
	@cd $(TEMPLATES_OUT)/k_coop && for a in "--menu title" "--result win" "--result lose" "--time 60 --net-stats"; do ./k_coop --seed 1 --shot co.bmp $$a > /dev/null && test -s co.bmp && rm co.bmp; done && echo "templates-check: coop starter title, result (win, lose) and a wave with the network panel shot"
	@cd $(TEMPLATES_OUT)/k_colony && for a in "--menu title" "--result win" "--result lose" "--day 13 --hour 14 --weather snow"; do ./k_colony --seed 1 --shot co.bmp $$a > /dev/null && test -s co.bmp && rm co.bmp; done && echo "templates-check: colony starter title, result (win, lose) and winter snow shot"
	@cd $(TEMPLATES_OUT)/k_rhythm && for v in title results calibration; do ./k_rhythm --shot view-$$v.bmp --view $$v > /dev/null && test -s view-$$v.bmp; done && echo "templates-check: rhythm starter title, results and calibration shot"
	@set -e; for k in $(PHASE0_3D); do cd $(TEMPLATES_OUT)/k_$$k; \
		SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./k_$$k --seed 1 --shot menu-title.ppm --menu title --size 640x360 > /dev/null; \
		SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./k_$$k --seed 1 --shot result-win.ppm --result win --size 640x360 > /dev/null; \
		SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} ./k_$$k --seed 1 --shot result-lose.ppm --result lose --size 640x360 > /dev/null; \
		test -s menu-title.ppm && test -s result-win.ppm && test -s result-lose.ppm; \
	done; echo "templates-check: $(PHASE0_3D) starters title and result (win, lose) shot"
	@$(MAKE) -s -C $(TEMPLATES_OUT)/k_3d hot-check VOIDENGINE=$(CURDIR) > $(TEMPLATES_OUT)/hot.log 2>&1 || { cat $(TEMPLATES_OUT)/hot.log; exit 1; }
	@grep -E '^(RELOAD|HOT) ' $(TEMPLATES_OUT)/hot.log
	@cd $(TEMPLATES_OUT)/k_3d && sh $(CURDIR)/tools/package.sh --name k_3d --version check --engine $(CURDIR) --check --pack > $(TEMPLATES_OUT)/package.log 2>&1 || { cat $(TEMPLATES_OUT)/package.log; exit 1; }
	@tail -1 $(TEMPLATES_OUT)/package.log
	@$(MAKE) -s editor-check > $(TEMPLATES_OUT)-editor-check.log 2>&1 || { cat $(TEMPLATES_OUT)-editor-check.log; echo "templates-check: editor-check failed"; exit 1; }
	@tail -3 $(TEMPLATES_OUT)-editor-check.log
	@echo "templates-check: OK"

# The editor side of every kind (docs/HANDOFF.md): `make new` each kind into
# $(EDITOR_OUT), then tools/editorcheck opens each as Studio does (the
# document server rooted at the game), loads its scenes/main.vscene.json,
# places, edits, moves, undoes and redoes a node of every component kind,
# saves, reloads and compares, reopens with the undo history; the real edserver
# binary loads every kind scene, one edserver undoes what another one saved, and a 2D and a 3D starter build their own edserver (make edserver).
# templates-check runs it.
EDITOR_OUT ?= /tmp/voidengine-editor-check
editor-check: edserver
	@rm -rf $(EDITOR_OUT) && mkdir -p $(EDITOR_OUT)
	@set -e; for k in $(KINDS); do $(MAKE) -s new NAME=k_$$k KIND=$$k DIR=$(EDITOR_OUT)/k_$$k TITLE="Kind $$k" NOGIT=1 > $(EDITOR_OUT)/k_$$k-new.log 2>&1 || { cat $(EDITOR_OUT)/k_$$k-new.log; exit 1; }; done
	@$(ODIN) build tools/editorcheck -out:$(EDITOR_OUT)/editorcheck
	@$(EDITOR_OUT)/editorcheck $(addprefix $(EDITOR_OUT)/k_,$(KINDS)) > $(EDITOR_OUT)/editorcheck.log || { cat $(EDITOR_OUT)/editorcheck.log; echo "editor-check: FAILED"; exit 1; }
	@cat $(EDITOR_OUT)/editorcheck.log
	@set -e; n=0; for k in $(KINDS); do \
		printf '%s\n%s\n' '{"id":1,"op":"hello","protocol":1}' '{"id":2,"op":"load","path":"scenes/main.vscene.json"}' | ./edserver --root $(EDITOR_OUT)/k_$$k | tail -1 | grep -q '^{"id":2,"ok":true' || { echo "editor-check: edserver cannot load k_$$k/scenes/main.vscene.json"; exit 1; }; \
		n=$$((n + 1)); done; echo "editor-check: edserver loaded $$n kind scenes"
	@set -e; d=$(EDITOR_OUT)/k_topdown; cp $$d/scenes/main.vscene.json $(EDITOR_OUT)/main.before; \
		printf '%s\n' '{"id":1,"op":"load","path":"scenes/main.vscene.json"}' '{"id":2,"op":"apply","issuer":"script","label":"Rename game","cmd":{"op":"rename","target":1,"name":"Renamed"}}' '{"id":3,"op":"save"}' | ./edserver --root $$d | tail -1 | grep -q '^{"id":3,"ok":true'; \
		printf '%s\n' '{"id":1,"op":"load","path":"scenes/main.vscene.json"}' '{"id":2,"op":"undo"}' '{"id":3,"op":"save"}' | ./edserver --root $$d > $(EDITOR_OUT)/reopen.log; \
		grep -q '"undo_label":"Rename game","redo_label":"","undo_issuer":"script"' $(EDITOR_OUT)/reopen.log && cmp -s $$d/scenes/main.vscene.json $(EDITOR_OUT)/main.before || { cat $(EDITOR_OUT)/reopen.log; echo "editor-check: a second edserver could not undo the first one's edit"; exit 1; }; \
		git init -q $(EDITOR_OUT)/ignore && cp $$d/.gitignore $(EDITOR_OUT)/ignore/ && git -C $(EDITOR_OUT)/ignore check-ignore -q .voidengine/history/x || { echo "editor-check: a new project does not ignore .voidengine/"; exit 1; }; \
		echo "editor-check: a second edserver undid the edit of the first (history on disk, git-ignored)"
	@for k in topdown voxel; do $(MAKE) -s -C $(EDITOR_OUT)/k_$$k edserver VOIDENGINE=$(CURDIR) > $(EDITOR_OUT)/k_$$k-edserver.log 2>&1 && test -x $(EDITOR_OUT)/k_$$k/edserver || { cat $(EDITOR_OUT)/k_$$k-edserver.log; exit 1; }; done; echo "editor-check: starters build their document server (topdown, voxel)"
	@echo "editor-check: OK ($$(grep -c '^EDITORCHECK .* OK$$' $(EDITOR_OUT)/editorcheck.log) kinds)"

shared: odin-version
	$(ODIN) build src/core -build-mode:shared -out:$(OUT_DIR)/voidengine.so -debug

odin-version:
	@ODIN="$(ODIN)" ODIN_STRICT=$(ODIN_STRICT) sh tools/odin-version.sh

check: odin-version
	$(ODIN) check src/core -no-entry-point
	$(ODIN) check examples/demo -no-entry-point
	$(ODIN) check examples/puzzle -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/rhythm -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/ui_demo -no-entry-point
	$(ODIN) check examples/fighter -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/mmo_server -no-entry-point
	$(ODIN) check examples/void3d -no-entry-point
	$(ODIN) check examples/templar3d -no-entry-point
	$(ODIN) check examples/templar_valley -no-entry-point
	$(ODIN) check examples/templar_valley/onfoot -no-entry-point
	$(ODIN) check tools/edserver -no-entry-point
	$(ODIN) check tools/voidmcp -no-entry-point
	$(ODIN) check tools/vkport -no-entry-point
	$(ODIN) check tools/vpak -no-entry-point
	$(ODIN) check tools/fbxcheck -no-entry-point
	$(ODIN) check tools/gltfcheck -no-entry-point
	$(ODIN) check tools/bake -no-entry-point
	$(ODIN) check tools/plugincheck -no-entry-point
	$(ODIN) check tools/editorcheck -no-entry-point
	@set -e; for s in $(SAMPLES2D) $(SAMPLES3D); do $(ODIN) check examples/$$s -collection:voidengine=src -no-entry-point; done
	$(ODIN) check examples/pcg_lab -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/scale_lab -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/net_lab -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/world_lab -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/art_lab -collection:voidengine=src -no-entry-point
	$(ODIN) check examples/plugins/templar_tools -no-entry-point

test: odin-version
	@echo "Running engine tests..."
	$(ODIN) test tests/ -out:$(OUT_DIR)/voidengine-test

# Integration tests that import the real 2D template and topdown starter. Keep
# this separate so the direct native-CI `odin test tests/` command still works.
starter-menu-test: odin-version
	@echo "Running starter menu tests..."
	$(ODIN) test tests/starter_menus -collection:voidengine=src -out:$(OUT_DIR)/voidengine-starter-menu-test

# Genre samples (GENRES.md G8): build each, run it headless on two seeds; each
# exits non-zero when one of its invariants breaks (rerun determinism, nobody in
# walls, peers == offline replay, ...). Shots go to $(SAMPLES_OUT).
SAMPLES := fighter mmo_server
# 2D genre starters (docs/GENRES.md "2D coverage"): import the engine as the
# `voidengine` collection so tools/new-game.sh --kind can copy them out.
SAMPLES2D := topdown_rpg twinstick tactics visual_novel card_battle topdown_racer metroidvania puzzle roguelike shmup rhythm physpuzzle fourx farm towerdef colony moba autobattler coop
STARTERS2D := topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter shmup rhythm physpuzzle fourx farm towerdef colony moba autobattler coop
# 3D genre samples (docs/GENRES.md "3D tactics and CRPG"): headless on two seeds,
# plus one frame from the 3D renderer offscreen; starters from templates/starter3d.
# The campaign autopilot also runs once over seeds 1-60 (campaign3d --sweep):
# no company may lose hands to unpaid wages or desertion.
SAMPLES3D := tactics3d crpg3d campaign3d fps_arena kart_racer rts_skirmish futsal physics3d stealth_yard flight horde city wilds castaway starlane ashfall beacon_isle wreckyard modkit
STARTERS3D := tactics3d crpg campaign fps racer3d rts sports physics stealth flight horde city fpsonline rtsonline openworld survival space extraction voxel arena modkit
# Full-round 3D starters (docs/GENRES.md): templates-check shoots their title and result screens.
PHASE0_3D = fps racer3d rts sports physics stealth flight horde city fpsonline rtsonline openworld survival space extraction voxel arena modkit
SAMPLES_OUT ?= /tmp/voidengine-samples
samples: odin-version
	@mkdir -p $(SAMPLES_OUT)
	@set -e; for s in $(SAMPLES); do \
		$(ODIN) build examples/$$s -collection:engine=src -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed --shot $(SAMPLES_OUT)/$$s-$$seed.bmp; done; \
	done; \
	$(SAMPLES_OUT)/fighter --udp --seed 3 --shot $(SAMPLES_OUT)/fighter-udp-3.bmp; \
	for s in $(SAMPLES2D); do \
		$(ODIN) build examples/$$s -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed --shot $(SAMPLES_OUT)/$$s-$$seed.bmp; done; \
	done; \
	for s in $(SAMPLES3D); do \
		$(ODIN) build examples/$$s -collection:voidengine=src -out:$(SAMPLES_OUT)/$$s; \
		for seed in 1 2; do $(SAMPLES_OUT)/$$s --seed $$seed; done; \
		SDL_VIDEODRIVER=$${SDL_VIDEODRIVER:-offscreen} $(SAMPLES_OUT)/$$s --seed 1 --shot $(SAMPLES_OUT)/$$s-1.ppm --size 640x360 > $(SAMPLES_OUT)/$$s-shot.log 2>&1 || { cat $(SAMPLES_OUT)/$$s-shot.log; exit 1; }; \
		test -s $(SAMPLES_OUT)/$$s-1.ppm; \
	done; \
	$(SAMPLES_OUT)/fps_arena --online --seed 1; \
	$(SAMPLES_OUT)/rts_skirmish --online --seed 1; \
	$(SAMPLES_OUT)/moba --seed 1; \
	$(SAMPLES_OUT)/autobattler --seed 1; \
	$(SAMPLES_OUT)/coop --seed 1; \
	$(ODIN) build examples/net_lab -collection:voidengine=src -out:$(SAMPLES_OUT)/net_lab && $(SAMPLES_OUT)/net_lab --seed 1; \
	$(ODIN) build examples/world_lab -collection:voidengine=src -out:$(SAMPLES_OUT)/world_lab && $(SAMPLES_OUT)/world_lab --seed 1; \
	$(SAMPLES_OUT)/campaign3d --sweep 1 60 > $(SAMPLES_OUT)/campaign3d-sweep.log || { grep FAIL $(SAMPLES_OUT)/campaign3d-sweep.log; exit 1; }; \
	tail -1 $(SAMPLES_OUT)/campaign3d-sweep.log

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
	@$(VK_SPV_DROP_BUILT)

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

# GL against Vulkan on the valley scenes, uncapped: CPU and GPU both done. Run it on an idle machine.
BENCH_VALLEY = SDL_VIDEODRIVER=offscreen SDL_HINT_EGL_DEVICE=1 SDL_AUDIODRIVER=dummy $(OUT_DIR)/templar_valley --tree-impostors --oct-impostors --size 1280x720 --scene-bench 600
bench-valley: templar_valley
	@mkdir -p $(OUT_DIR)/.vk-parity
	@for n in $(VK_SCENES); do for b in gl vk; do \
		$(BENCH_VALLEY) --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/bench.png --backend $$b 2>&1 | grep 'scene bench' || exit 1; \
		$(BENCH_VALLEY) --scene-frame $$n $(abspath $(OUT_DIR))/.vk-parity/bench.png --backend $$b --scene-post --quality epic --gpu-meshlets 2>&1 | grep 'scene bench' | sed 's/scene bench/scene bench, epic,/' || exit 1; \
	done; done

bench-void3d: void3d
	./void3d --backend gl --bench 600
	./void3d --backend vk --bench 600
