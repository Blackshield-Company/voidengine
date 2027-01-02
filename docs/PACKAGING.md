# Packaging a game

Games made from the engine templates (`tools/new-game.sh`) ship with two Makefile targets. Both build a release
executable, copy `assets/` (and `scenes/` when present), README / LICENSE / ASSETS and the engine licence, and
write a reproducible archive with a `.sha256` beside it.

| Target | Output | Script |
|---|---|---|
| `make package` | `dist/NAME-VERSION-linux-x86_64.tar.gz` | `tools/package.sh` |
| `make package-windows` | `dist/NAME-VERSION-windows-x86_64.zip` | `tools/windows/package-windows.sh` (or `package.sh --windows`) |

`VERSION` is `git describe --tags --always` (or `dev`). Both scripts take `--check`, which unpacks the archive into
a temporary folder and runs `NAME --smoke N` from `/`, so a package that cannot find its own files fails on your
machine instead of a player's. `--smoke-steps N` sets N (default 120; the slices use their full autopilot run).

## One data file: `PACK=1`

`make package PACK=1` (and `make package-windows PACK=1`, or `--pack` on either script) ships `assets/` and
`scenes/` as one `assets/data.vpak` instead of loose files. Nothing changes in the game: `ve.game_enter_dir`
mounts the pack when it finds it, and the engine's loaders (models, textures, sprites, sounds, music, scenes,
tile maps, HDR skies) read through `ve.asset_read`, which looks in mounted packs first and then on disk. Game
code that reads its own files should use `ve.asset_read` too.

The format (`src/core/asset_pack.odin`) is a sorted index with each file's FNV-1a hash, stored uncompressed (PNG,
OGG and GLB are already compressed) and read with one seek per file. Builds are byte-identical for the same input.
The `vpak` tool (`make vpak`) builds, verifies and lists packs:

```sh
./vpak build out.vpak GAME_ROOT assets scenes
./vpak verify out.vpak
./vpak list out.vpak
```

## Linux

The executable links the system SDL2, SDL2_mixer and SDL2_image (standard on desktop Linux).

## Windows (cross-built on Linux)

No Windows machine or MSVC is needed:

1. Odin compiles the game to Windows objects (`-target:windows_amd64 -build-mode:obj`), with `ODIN_ROOT` set to
   Odin's own Windows release of the same tag (its `vendor/` tree matches the Windows target).
2. cgltf is compiled from that tree's source with `zig cc` (the shipped `cgltf.lib` is an MSVC build).
3. zig's MinGW lld links everything against the import libraries in SDL's official `-VC` development zips, plus a
   version resource (title, version) and `windows/icon.ico` if the game has one.
4. Link timestamps are zeroed (`pe-normalize.py`), so rebuilding the same commit gives the same `.exe`.
5. The zip holds the `.exe`, `SDL2.dll`, `SDL2_image.dll`, `SDL2_mixer.dll`, `THIRD_PARTY_NOTICES.txt` and the
   licence texts in `licenses/`, with fixed timestamps and sorted entries.

`--dev` builds a console-subsystem `-dev` package (unoptimized, stdout visible); the default is a GUI-subsystem
release build. With `--check` (the Makefile adds it when `wine` is on the PATH) the game's smoke runs from the
unpacked zip under Wine, in a throwaway prefix inside the deps cache.

### Inputs

`tools/windows/deps.lock` pins every input by URL and sha256: the three SDL `-VC` zips, Odin's Windows release
(same tag as the compiler in docs/TOOLCHAIN.md) and zig. `tools/windows/fetch-deps.sh` downloads them once into
`${VE_WIN_DEPS:-~/.cache/voidengine/win-deps}` (about 1 GB unpacked), verifies each checksum and refuses a mismatch.
Nothing from the cache is committed; games share it. To bump a pin, change the URL and sha256 together and
update `THIRD_PARTY_NOTICES.txt` and `licenses/` (see `licenses/PROVENANCE.txt`).

### Not covered yet

- Code signing: the `.exe` is unsigned, so Windows SmartScreen warns on first run.
- Runs are verified under Wine (smoke, and a rendered frame of the 3D template); a check on real Windows
  hardware is still to do.
- macOS packages.
