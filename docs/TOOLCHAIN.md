# Toolchain

## Pinned Odin version

**`odin version dev-2026-10-nightly:84bc3fc`** is the one compiler every machine that builds, tests, benches or
gates Void Engine uses. Test counts, fixture telemetry and FPS numbers in the docs and pass notes were all produced
with it, so a result from another compiler is not comparable until it is re-run on the pin.

`make check` (and `make odin-version` on its own) prints a warning when `odin version` reports anything else. It is a
warning, not an error: the code is kept building on newer compilers too (below), and CI tracks the latest release.

## Compatibility shims (dev-2026-12 and later)

Main's newer compilers changed one library type the engine touches. The code picks the access at compile time, so
the same source builds on the pin and on dev-2026-12:

| Change | Where | Shim |
|---|---|---|
| `core:image` `Image.pixels` went from a `bytes.Buffer` (read via `.buf`) to a `[dynamic]u8` | `src/core/gl3d.odin` (texture load), `src/core/vk3d.odin` (texture load), `src/core/r3d_model.odin` (glTF images), `tools/voidmcp/lib/imagecheck.odin` (`png_load`) | `when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf")` picks `.buf[:]` or `[:]` |

Rules for new code:

- Write against the pin. If a newer compiler breaks something, add a `when`-based shim like the one above (never a
  build-time flag), list it in this table, and keep both paths compiling.
- Do not use language or library features that only exist after the pin.

## Installing the pin

Build Odin from source at the pinned commit:

```sh
git clone https://github.com/odin-lang/Odin odin && cd odin
git checkout 84bc3fc
make release-native           # needs clang/llvm
bash vendor/cgltf/src/build_cgltf.sh   # the glTF loader links cgltf
./odin version                # -> odin version dev-2026-10-nightly:84bc3fc
```

Put that `odin` first on `PATH` (or run `make ODIN=/path/to/odin ...`).

## Other tools

| Tool | Used for | Notes |
|---|---|---|
| SDL2, SDL2_image, SDL2_mixer, SDL2_ttf | every example | system packages |
| `glslc` (shaderc) | Vulkan SPIR-V (`make vk-shaders`) | without it the committed `.spv` files are used |
| Python 3 + Pillow | `examples/templar_valley/tools` asset fetch/pack | a venv is fine |
| Node.js 22+, npm (lockfile: `npm ci`) | `studio/` front end | |
| Rust stable + cargo | `studio/src-tauri` | |
| gitleaks | secret scan in the commit gate | optional |
