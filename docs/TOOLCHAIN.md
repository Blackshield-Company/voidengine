# Toolchain

## Pinned Odin version

Void Engine is pinned to the official Odin release **`dev-2026-10`** (commit `84bc3fc`). The repo-root file
[`.odin-version`](../.odin-version) holds that tag and is the single source of truth: the Makefile, CI and the
Windows cross-build inputs (`tools/windows/deps.lock`) all read or are checked against it. Test counts, fixture
telemetry and FPS numbers in the docs and pass notes were all produced with it, so a result from another compiler is
not comparable until it is re-run on the pin.

`odin version` prints the tag with a suffix and the commit. Both of these count as the pin:

| Install | `odin version` |
|---|---|
| prebuilt release download | `odin version dev-2026-10-nightly:84bc3fc` |
| built from source at the tag | `odin version dev-2026-10:84bc3fc21` |

Every build goes through `tools/odin-version.sh` first, which compares the compiler on `PATH` (or
`make ODIN=/path/to/odin`) with `.odin-version`: in the engine Makefile `make check`, `make test`, `make samples`,
`make new`, `make templates-check` and every build target, in a game made with `make new` / `tools/new-game.sh`
`make build`, `release`, `check` (and so `smoke`, `shot`, `run`), and `tools/package.sh` / `package-windows`.

- A different version (or no `odin` at all) is an **error** before anything compiles. It prints what it found
  (version and path), the pin, the release download link, `make ODIN=/path/to/odin` and the override:

  ```
  error: Void Engine needs the pinned Odin compiler, dev-2026-10
    found:    odin dev-2026-12-nightly:aaaaaaa (/usr/local/bin/odin)
    pinned:   dev-2026-10 (the engine's .odin-version; builds, tests and CI use exactly this release)
    get it:   https://github.com/odin-lang/Odin/releases/tag/dev-2026-10
    ...
    override: build with this compiler anyway (unsupported, results not comparable): ODIN_STRICT=0 make ...
  ```
- `ODIN_STRICT=0` (`make check ODIN_STRICT=0`, or `ODIN_STRICT=0 make ...`) turns it into a one-line **warning**
  and builds anyway: newer compilers usually build through the shims below, but test counts and numbers are not
  comparable and such builds are unsupported.
- `make odin-version` runs the check on its own. CI runs it strict (`tools/odin-version.sh --strict` ignores
  `ODIN_STRICT`).

### CI

`.github/workflows/ci.yml` reads `.odin-version` and passes it to `laytan/setup-odin` as `release:`, so every job
install exactly the pinned release (never `latest`):

- **Linux** (`ubuntu-latest`): SDL2 + glslc from apt, the pinned release, cgltf built from Odin's vendor sources,
  strict version check, `make`.
- **Windows** (`windows-latest`, Git Bash, no make): the pinned Windows release, which ships the SDL2 import
  libraries and DLLs and `cgltf.lib` in `vendor/`. `tools/windows/ci-build.sh` checks the version strictly, runs
  `odin check` on every engine package, builds the 2D/3D examples, the genre samples, the tools, the plugin DLL and
  a 2D and a 3D game made with `tools/new-game.sh` into `build-win/`. The committed SPIR-V is used (no glslc). Then
  the engine tests (`odin test tests/`), a required step. Tests that write files use their own folder under the OS
  temp directory (`test_tmpdir` in `tests/test_tmpdir.odin`), never a hard-coded `/tmp`. Then a native smoke,
  `tools/windows/smoke.sh`: every genre sample and both new-game starters run headless from `build-win/` (2D samples
  also write a shot through the software renderer); logs and shots are uploaded as the `windows-smoke` artifact.
- **Windows packages** (`ubuntu-latest`): `make package-windows` cross-builds the Neon Relay slice and a 2D game made
  with `make new` into Windows x64 zips (pinned SDL, Odin Windows release and zig from `tools/windows/deps.lock`)
  and uploads them as the `windows-packages` artifact, for testers on Windows. No Wine on the runner; the
  Wine run of the zip happens locally (the commit gate, `make package-windows` with Wine installed).

To bump the pin: change `.odin-version`, the `odin_windows` line in `tools/windows/deps.lock` (URL and sha256 of the
same release), re-run the gate, and update the numbers that change.

On Linux, `bash tools/windows/ci-build.sh --cross` compiles the same Windows package list to Windows objects
(`-target:windows_amd64`, with Odin's Windows release from `tools/windows/fetch-deps.sh` as `ODIN_ROOT`). `odin check`
cannot cross-target Windows, so that mode only builds. `bash tools/windows/test-wine.sh` cross-builds the engine
test suite the same way, links it with zig and runs it under Wine from the engine root (needs `wine` and `clang`),
which reproduces the Windows CI test step locally.

## Compatibility shims (dev-2026-12 and later)

Main's newer compilers changed one library type the engine touches. The code picks the access at compile time, so
the same source builds on the pin and on dev-2026-12:

| Change | Where | Shim |
|---|---|---|
| `core:image` `Image.pixels` went from a `bytes.Buffer` (read via `.buf`) to a `[dynamic]u8` | `src/core/gl3d.odin` (texture load), `src/core/vk3d.odin` (texture load), `src/core/r3d_model.odin` (glTF images), `src/core/ui_image.odin` (UI images), `tools/voidmcp/lib/imagecheck.odin` (`png_load`) | `when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf")` picks `.buf[:]` or `[:]` |

Rules for new code:

- Write against the pin. If a newer compiler breaks something, add a `when`-based shim like the one above (never a
  build-time flag), list it in this table, and keep both paths compiling.
- Do not use language or library features that only exist after the pin.

## Installing the pin

### Prebuilt release (recommended)

Download the release for your platform from <https://github.com/odin-lang/Odin/releases/tag/dev-2026-10>:

| Platform | Asset | sha256 |
|---|---|---|
| Linux x86_64 | `odin-linux-amd64-dev-2026-10.tar.gz` | `c3c8b095621fd0c75f7f73e3a0829f1b4d45324225f20ba11ed8dc4da310a8ab` |
| Windows x64 | `odin-windows-amd64-dev-2026-10.zip` | `b6b2e426a8b6f147b74ec7e18bef8df27cf40fe16193159df7ca09a0cc0c2011` |
| macOS arm64 | `odin-macos-arm64-dev-2026-10.tar.gz` | `b276c6ac87c3eea17446a6ca9080089b6e9f492057fb773591775ee49d92a1cf` |

Linux:

```sh
curl -LO https://github.com/odin-lang/Odin/releases/download/dev-2026-10/odin-linux-amd64-dev-2026-10.tar.gz
echo "c3c8b095621fd0c75f7f73e3a0829f1b4d45324225f20ba11ed8dc4da310a8ab  odin-linux-amd64-dev-2026-10.tar.gz" | sha256sum -c
mkdir -p ~/tools && tar -xzf odin-linux-amd64-dev-2026-10.tar.gz -C ~/tools
if [ -e ~/tools/odin ]; then echo '~/tools/odin already exists; use it if it matches the pin, or move it aside first'; exit 1; fi
mv ~/tools/odin-linux-amd64-nightly+2026-10-06 ~/tools/odin
export PATH="$HOME/tools/odin:$PATH"       # add to your shell profile
bash "$(odin root)/vendor/cgltf/src/build_cgltf.sh"   # the glTF loader links cgltf; needs a C compiler
odin version                               # -> odin version dev-2026-10-nightly:84bc3fc
```

The Linux tarball has no prebuilt `cgltf.a`; the `build_cgltf.sh` line builds it once (without it every 3D build
fails at link time with a missing `cgltf.a`). The release also needs `clang` on `PATH` as the linker.

Windows: unzip `odin-windows-amd64-dev-2026-10.zip`, put the folder on `PATH`, and install the Visual Studio Build
Tools (the "Desktop development with C++" workload: MSVC linker and Windows SDK). The zip already has the SDL2
libraries and DLLs and `cgltf.lib`; copy `vendor\sdl2\*.dll`, `vendor\sdl2\image\*.dll` and
`vendor\sdl2\mixer\*.dll` next to your `.exe` to run it.

### From source (fallback)

```sh
git clone https://github.com/odin-lang/Odin odin && cd odin
git checkout dev-2026-10                  # commit 84bc3fc
make release-native                       # needs clang/llvm
bash vendor/cgltf/src/build_cgltf.sh      # the glTF loader links cgltf
./odin version                            # -> odin version dev-2026-10:84bc3fc21
```

Put that `odin` first on `PATH` (or run `make ODIN=/path/to/odin ...`).

## SDL2 over SDL3 (sdl2-compat)

Several Linux distributions now ship SDL2 as **sdl2-compat** (2.32.x, a thin layer over SDL3); `pkg-config
--modversion sdl2` prints e.g. `2.32.74` and `libSDL3.so` is installed beside it. The engine runs on it unchanged,
with one rendering difference in SDL's software renderer (the renderer the engine's headless `--shot` paths use:
`SDL.CreateSoftwareRenderer` on a surface):

- **Symptom:** with a render scale (`SDL.RenderSetScale`, or a logical size larger than 1:1) a texture drawn
  *flipped or rotated* (`RenderCopyEx` / `RenderCopyExF` with a flip or an angle) is rasterised at the unscaled
  (logical) resolution and then scaled up, so a texture whose texels are smaller than one logical unit loses
  detail: an 8x8 checker drawn into 4x4 units at scale 2 comes out smeared toward a flat colour, while the same draw
  with `RenderCopyF`, or `RenderCopyEx` with no flip and angle 0, is pixel-exact. Window builds on a GPU renderer
  do not show it, so shots and the game window disagree.
- **Not engine code:** a standalone SDL program reproduces it (sdl2-compat 2.32.74 over SDL3 3.4.x).
- **Engine draws that are safe:** `pixel_sprite_draw` (whole-number sprite scales, so every texel covers at least one
  logical unit; flipped and plain draws match a pre-mirrored texture exactly), light2d and post2d (no flips or
  angles). Affected: game code drawing high-resolution textures at less than one texel per unit with a flip or an
  angle under a render scale (e.g. a 64 px sprite drawn 32 units wide at scale 2).
- **Workarounds:** bake mirrored (and, for a few angles, rotated) copies of such textures once at start-up and draw
  them with `RenderCopyF`; or draw those sprites without a render scale (scale the coordinates yourself) so texels
  and pixels map 1:1; or keep texels at least one logical unit (draw at the texture's size or larger). Soft things
  (smoke, arcs, blood) can stay on `RenderCopyEx`.

## Other tools

| Tool | Used for | Notes |
|---|---|---|
| SDL2, SDL2_image, SDL2_mixer, SDL2_ttf | every example | system packages (sdl2-compat over SDL3 works; see above) |
| `glslc` (shaderc) | Vulkan SPIR-V (`make vk-shaders`) | without it the committed `.spv` files are used |
| Python 3 + Pillow | `examples/templar_valley/tools` asset fetch/pack | a venv is fine |
| Node.js 22+, npm (lockfile: `npm ci`) | `studio/` front end | |
| Rust stable + cargo | `studio/src-tauri` | |
| gitleaks | secret scan in the commit gate | optional |
