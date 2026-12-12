Files the game loads at run time:

- `fetched/`: CC0 downloads, `python3 ../tools/fetch_assets.py` (verified against ../assets.lock); not committed.
- `generated/`: the chapel, `blender -b --factory-startup --python ../tools/gen_chapel.py`; not committed.

`make assets` from the game root does both. Record any new third-party file in ../ASSETS.md and ../assets.lock.
