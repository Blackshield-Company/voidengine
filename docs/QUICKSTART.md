# Quickstart

From a clean machine to a running sample, your own game and a bug report. Linux and Windows. Everything here is
checked from a fresh clone; deeper docs are linked at the end of each section. The full tester matrix and issue
template are in [TESTING.md](../TESTING.md); what changed in this build is in [CHANGELOG.md](../CHANGELOG.md).

## 1. Clone

```sh
git clone https://github.com/Blackshield-Company/voidengine
cd voidengine
```

## 2. Install the pinned Odin and the system libraries

The engine is pinned to the Odin release in [`.odin-version`](../.odin-version) (**`dev-2026-10`**). Use exactly that
release: every `make` build checks it first and stops with the download link if `odin version` differs
(`ODIN_STRICT=0` builds anyway, unsupported). Full details, checksums and the
from-source fallback: [TOOLCHAIN.md](TOOLCHAIN.md).

**Linux** (x86_64):

```sh
# system packages: SDL2 (+ image, mixer), clang (Odin links with it), make, git
sudo pacman -S sdl2 sdl2_image sdl2_mixer clang make git curl                          # Arch
sudo apt install libsdl2-dev libsdl2-image-dev libsdl2-mixer-dev clang make git curl    # Debian / Ubuntu
sudo dnf install SDL2-devel SDL2_image-devel SDL2_mixer-devel clang make git curl       # Fedora

# Odin, prebuilt release
curl -LO https://github.com/odin-lang/Odin/releases/download/dev-2026-10/odin-linux-amd64-dev-2026-10.tar.gz
echo "c3c8b095621fd0c75f7f73e3a0829f1b4d45324225f20ba11ed8dc4da310a8ab  odin-linux-amd64-dev-2026-10.tar.gz" | sha256sum -c
mkdir -p ~/tools && tar -xzf odin-linux-amd64-dev-2026-10.tar.gz -C ~/tools
if [ -e ~/tools/odin ]; then
  echo '~/tools/odin already exists and was left alone: use it if it matches the pin, or move it aside and run the mv below'
else
  mv ~/tools/odin-linux-amd64-nightly+2026-10-06 ~/tools/odin
fi
export PATH="$HOME/tools/odin:$PATH"                    # also add this to your shell profile
bash "$(odin root)/vendor/cgltf/src/build_cgltf.sh"     # once: builds cgltf.a, which every engine build links
make odin-version                                       # -> odin dev-2026-10-nightly:84bc3fc (pinned dev-2026-10)
```

Optional: `glslc` (shaderc) only to rebuild Vulkan SPIR-V (the committed `.spv` files are used otherwise); Blender
and Python 3 + Pillow only for the asset tools.

**Windows** (x64): install [Git for Windows](https://git-scm.com/download/win) (its Git Bash runs the scripts) and
the Visual Studio Build Tools with the "Desktop development with C++" workload (MSVC linker + Windows SDK). Download
`odin-windows-amd64-dev-2026-10.zip` from the [dev-2026-10 release](https://github.com/odin-lang/Odin/releases/tag/dev-2026-10),
unzip it and put the folder on `PATH`. The zip already has SDL2, SDL2_image, SDL2_mixer and cgltf for Windows;
nothing else to build. There is no `make` on Windows; use the commands below in Git Bash.

## 3. Build and test

Linux:

```sh
make check      # odin check every package (prints the Odin version first)
make test       # engine tests, headless
make samples    # genre samples, built and run headless on two seeds each (no window)
make            # the classic examples: shmup, demo, puzzle, void3d, templar3d, templar_valley
```

`make samples` needs no desktop window, but its offscreen 3D captures still need working OpenGL drivers.

`templar_valley` builds without its assets but needs them to run. Fetch them once (CC0 downloads, checked against
`assets.lock`; the second script needs Python's Pillow):

```sh
python3 examples/templar_valley/tools/fetch_assets.py
python3 examples/templar_valley/tools/pack_ground.py
make run-templar_valley
```

Windows (Git Bash):

```sh
bash tools/windows/ci-build.sh   # what CI runs: check every package, build examples, samples, tools into build-win/
odin test tests/                 # engine tests
```

## 4. Run a sample

```sh
make run-puzzle                                  # match-3, opens a window (Linux)
/tmp/voidengine-samples/tactics3d --seed 1      # after `make samples`: one headless battle, prints its stats
```

On Windows: `build-win/puzzle.exe` after `ci-build.sh` (it copies the SDL DLLs there). For an exe you build
yourself, copy `vendor/sdl2/*.dll`, `vendor/sdl2/image/*.dll` and `vendor/sdl2/mixer/*.dll` from `odin root` next
to it.

## 5. Create a new game

One entry point, from the engine folder:

```sh
make new NAME=mygame KIND=2d      # 2D platformer starter in ../mygame;  KIND=3d for the 3D one
cd ../mygame
make smoke    # build and run the simulation headless: prints "SMOKE mygame ... OK"
make shot     # one frame to shot.bmp (2D) / shot.ppm (3D, offscreen), no window
make run      # play
```

`DIR=path` puts it elsewhere, `TITLE="My Game"` sets the window title. The game lives outside the engine in its own
folder (with its own `git init`) and points at it with `VOIDENGINE` in its Makefile. `make new` wraps
`tools/new-game.sh`, which also has genre starters (`KIND=tactics`, `KIND=crpg`, ...): see
[GETTING-STARTED.md](GETTING-STARTED.md); a guided first game: [TUTORIAL.md](TUTORIAL.md).

On Windows (no make), in Git Bash: `sh tools/new-game.sh mygame --kind 2d --dir ../mygame`, then in `../mygame`
`odin build . -collection:voidengine=../voidengine/src -out:mygame.exe` and `./mygame.exe --smoke 600`.

## 6. Studio (optional editor)

Needs Node.js 22+ and Rust stable; on Linux also the Tauri system libraries (Arch: `webkit2gtk-4.1 gtk3
libappindicator-gtk3 librsvg base-devel openssl`; Debian/Ubuntu: `libwebkit2gtk-4.1-dev build-essential
libssl-dev libayatana-appindicator3-dev librsvg2-dev libxdo-dev`).

```sh
cd studio
npm ci
npm run build                     # front end type-check + bundle
cd .. && make studio-check        # type-check + lint
cd studio && npm run tauri:dev    # opens the editor window
```

## 7. Report a bug

1. Check [KNOWN-GAPS.md](KNOWN-GAPS.md): it may already be listed.
2. Get a report file. Every game built on the engine (templates, starters, samples) writes
   **`voidengine-report-<time>.txt`** with the engine version and commit, the Odin version it was built with, OS,
   CPU, GPU, the command line and the last 128 log lines:
   - **on a crash** (panic, failed assert, bounds check, segfault): automatically, and it prints
     `crash report written: <path>`;
   - **on demand:** run the game with `--dump-report` (writes one and exits; `SDL_VIDEODRIVER=offscreen` keeps it
     from opening a window), or play with `VOIDENGINE_REPORT=1` to get one when the game exits.

   Reports go to the working directory (`VOIDENGINE_REPORT_DIR` to choose, the temp directory as a fallback);
   `VOIDENGINE_REPORT=0` turns the crash hook off. In your own code: `ve.report_log` / `ve.report_logger` add
   lines to the log tail (`src/core/report.odin`).
3. Open an issue at <https://github.com/Blackshield-Company/voidengine/issues/new/choose> (bug, crash or feature
   form) and attach the file. The forms also ask for `odin version`, OS and GPU, the engine commit
   (`git rev-parse --short HEAD`) and the steps.
