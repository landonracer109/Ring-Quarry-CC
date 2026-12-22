# Simulator

Runs the real programs of this repository, unchanged, in a made-up world with
simulated time: CC: Tweaked 1.120.2 on Minecraft 1.21.1. It needs LuaJIT.

## Running the tests

On Windows, in **Git Bash**, from the repository folder:

```bash
JOBS=8 LUAJIT=/c/luajit/luajit.exe bash sim/suite.sh
```

- `JOBS`: how many scenarios at once. Without it: all cores.
- `LUAJIT`: where LuaJIT is. Without it: `luajit` from the PATH.
- `KEEP=1`: keeps the logs of failed scenarios in `sim/out/`.
- `SIM_TIMEOUT=1800`: real seconds before a scenario counts as hung.

It prints only failures, then `N of M failed, P passed`. Other modes:

| | |
|---|---|
| `bash sim/suite.sh quick` | everything but the restart and crash sweeps |
| `bash sim/suite.sh sweeps` | only those sweeps |
| `bash sim/suite.sh load` | one 16-lane run at full depth, with its load numbers |
| `bash sim/suite.sh list` | shows the scenarios |

One scenario by hand (copy the line from a failure), then look at `sim/out/`:

```bash
cd sim && SIM_OUT=out/ SIM_EVENTS=crash@500 luajit ccsim.lua 4 24 1
```

`out/quarry.log` is the main computer's log, `out/sim.log` everything,
`out/monitor_*.txt` the dashboard. `SIM_TRACE=lane2` logs each move and dig of
one turtle, `SIM_STATS=1` prints the load.

Arguments: lanes (also the chunk size: 4 = a small, quick quarry), depth, rings.
All `SIM_...` settings are at the top of `ccsim.lua` and where they're used.

## No more parts build

The finished programs in the main folder are edited directly. The old
`sim/parts` build (which patched together the 1.63 programs) is gone.

## What it models

From the CC: Tweaked source at tag `v1.21.1-1.120.2`:

- `inspect`, `getItemDetail`, `peripheral.hasType`, `textutils` (repeated tables are
  an error), `settings`, `http`; only functions that version has.
- The order of a move's checks and its error texts. Turtles go through water and
  lava. A move into an unloaded chunk fails.
- Looking or digging into an unloaded chunk would load it: the run **fails**.
- Where dug and sucked items land; what a full inventory drops (the run fails).
- A diamond pickaxe destroys too-hard blocks without a drop (the run fails).
- Ender modems without a range; GPS computers count as senders too.
- Bedrock that's uneven in the 5 lowest layers, deepslate, gravel and sand that
  fall, caves, water, lava, stone that forms next to lava, modded ores.
- Restarts of one computer, leaving and rejoining, and two kinds of crashes: the
  whole world back to its last save, or (like today's Minecraft) every chunk to its
  own last save and the clock up to 5 minutes back. Files never go back.
- Lost messages, a player's force-loaded chunks that go away and come back.

After a run it looks for every block a lane could have reached with a separate
search, so a skipped block fails the run, also after a crash.
The server limits it enforces are in the main README.

## What it doesn't model

Chunk borders that are only half loaded, turtles lost or doubled by a crash, item
stack sizes other than 64, server lag, players, and mobs that move.
