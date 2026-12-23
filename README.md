# Ring Quarry for All the Mods 10

16 mining turtles that dig out whole chunks down to bedrock, in **rings
around a base chunk**: first the 8 chunks around it (ring 1), then the 16
around those (ring 2), and so on. A main computer runs the show and draws a
dashboard; a service turtle unloads and refuels the miners.

For **All the Mods 10** (Minecraft 1.21.1, CC: Tweaked 1.120.2). The version
for ComputerCraft 1.63 is on the `main` branch.

> **Not proven in game yet.** This version has only run in the simulator in
> `sim/`. See [What must be checked in game](#what-must-be-checked-in-game).

## How it works

- The **control chunk** holds the base. It's never mined.
- Each ring starts with the chunk north of the base and goes clockwise.
- Each miner has its own lane, 1 block wide, and digs 3 layers per pass.
  When all are done with a chunk, they go to the next one together.
- **It mines from the home row down.** Hills above the home row stay.
- **Bedrock** is recognised by name. Every lane digs around the uneven bottom
  and gets every block it can reach by digging ahead, up and down.
- **Junk** (stone, dirt, gravel...) goes in the trash can each miner carries.
  Everything not on the junk list is kept, unknown items too.
- **Left standing**: chests, spawners, machines, anything of ComputerCraft,
  unbreakable blocks, and ores a diamond pickaxe would destroy without a drop.
  The dashboard counts them; the file `quarry.skipped` on the main computer
  has every name and position.
- A chunk that **isn't loaded** is never taken for bedrock: the miner waits in
  front of it, says so in red, and goes on once it's loaded.
- **Leaving the world, rejoining, or a crash** needs no action from you. The
  turtles ask GPS where they are and carry on. After a crash they notice that
  the world is older than their notes and do the lost part again.
- **Attacking is off.** A miner waits for a mob in its way, and says so.

## What to craft

| How many | What |
|---|---|
| 16 | turtles with a **diamond pickaxe** and an **ender modem** (the miners) |
| 1 | turtle with an **ender modem**, no pickaxe (the service turtle) |
| 1 | **advanced computer** with an ender modem (the main computer) |
| 4 | computers with an ender modem (GPS) |
| 30 or more | **advanced monitors**, 6 wide x 5 high or bigger (8x6 is the largest) |
| 16 | **Trash Cans** (mod "Trash Cans", item `trashcans:item_trash_can`) |
| 2 | chests or barrels: one for the output, one for fuel |
| a stack | coal blocks, for the fuel chest |

Normal or advanced turtles both work. Use an output chest with a lot of room.

## Where everything goes

Pick the control chunk (F3+G shows chunk borders). Below, **X = 0 is its west
edge** (15 = east edge), **Z = 0 its north edge** (15 = south edge), and **Y is
the height of the home row**. Negative numbers are outside the chunk. On flat
ground, take the first block above the ground as Y.

| What | X | Y | Z |
|---|---|---|---|
| Miners, lane 0 to lane 15, all **facing north** | 0 to 15 | Y | **-1** |
| Service turtle, facing north | **-1** | Y | **0** |
| Output chest | -1 | Y+1 | 0 |
| Fuel chest | -1 | Y-1 | 0 |
| Keep empty: the service turtle drives here | 0 to 15 | Y | 0 |
| GPS computer A | 2 | Y+1 | 5 |
| GPS computer B | 13 | Y+1 | 5 |
| GPS computer C | 2 | Y+1 | 13 |
| GPS computer D | 7 | Y+6 | 9 |
| Main computer and monitor | anywhere from Z = 2 to 15 in the control chunk | | |

```
            north
   Z=-1    0 1 2 3 4 5 6 7 8 9 ... 15     <- miners (chunk north of the base)
   Z= 0  S . . . . . . . . . . ...  .     <- S = service turtle, rest empty
   Z= 1    |                        |
    ...    |     control chunk      |     <- main computer, monitor, GPS
   Z=15    |________________________|
```

- Lane 0 is the **west** end. It must stand in the south-west corner of its
  chunk; the main computer refuses to start if the row isn't right.
- The home row must be at least 24 blocks above Y = -64.
- The computer touches the monitor, or both have a wired modem and a cable.
- Don't put anything else next to the miners or in the ring chunks at or below
  Y. What's left there gets mined, except the "left standing" blocks above.

## Force-loading the chunks

The programs load no chunks. You do it once, with **FTB Chunks**:

| Mine up to | Chunks to force-load | Square |
|---|---|---|
| ring 1 | 9 | 3x3 |
| ring 2 | 25 | 5x5 |
| ring 3 | 49 | 7x7 |

The square has the control chunk in the middle, **and includes it**. The
dashboard shows the number too.

1. Open the FTB Chunks map and claim the whole square (drag over it).
2. Shift-drag over the same square to force-load it. Force-loaded chunks are
   marked on the map.

FTB Chunks normally allows **25 force-loaded chunks**: exactly ring 2. For more,
raise `max_force_loaded_chunks` (and `max_claimed_chunks`, normally 500) in
`ftbchunks-world.snbt`. It's in your world's `serverconfig` folder or in the
`config` folder of the modpack. Close the world before you edit it.

**Load all of it before you press START.** Minecraft keeps the chunks right
next to force-loaded ones half awake: a turtle can drive in there and freeze
without an error. It goes on when the chunk is loaded.

## Installing

Everything is pinned to one commit, `776d2500084f3abec3877be17bd2d93494b7192d`.

**1. The four GPS computers.** On each one run `edit startup` and type this one
line, with that computer's own world position (F3) in it. Save, then `reboot`.

```lua
shell.run("gps", "host", "100", "71", "-200")
```

**2. The main computer:**

```bash
wget https://raw.githubusercontent.com/landonracer109/Ring-Quarry-CC/776d2500084f3abec3877be17bd2d93494b7192d/ControlCPU c
```

```bash
c install 776d2500084f3abec3877be17bd2d93494b7192d
```

```bash
reboot
```

**3. Every turtle**, standing on its own spot. First:

```bash
wget https://raw.githubusercontent.com/landonracer109/Ring-Quarry-CC/776d2500084f3abec3877be17bd2d93494b7192d/Join join
```

Then on a miner, with its own lane number (0 is the west end):

```bash
join miner 0
```

Or on the service turtle:

```bash
join service
```

(Shorter: put a floppy in a disk drive next to the main computer, run
`copy join disk/join`, and run `disk/join miner 0` with the drive next to the turtle.)

The turtles get their programs from the main computer, now and at every boot.

**4. Last things:** one trash can in every miner (any slot), coal blocks in the
fuel chest. The dashboard should list 16 lanes as "registered".

**Updating later:** press **UPD** on the dashboard. It asks GitHub for the
newest commit of this branch, downloads that exact commit, and installs it when
no run is on. Your settings and `lists` stay.

## The first test: ring 1 in a creative world

1. Make a new **creative** single-player world with cheats on. Build the base as
   above. For a quick test put the home row at about Y = -36 in a room you dug
   out: 28 layers instead of about 130.
2. Force-load the 3x3 square.
3. Install everything. Check that the dashboard shows 16 lanes, the version `A1`
   in green, and "Rings 1-1".
4. Put a chest and a spawner in the ground north of the row, to see that they
   stay.
5. Press **START**. Watch the first chunk: nobody turns while mining, no items
   on the ground, trash cans come out and go back in.
6. In the middle of it: **leave the world and rejoin**. After about a minute and
   a half all of them must be working again.
7. Then kill the game in the task manager and start it again. Same check.
8. Un-force-load the next chunk before they get there. The lanes must say
   `NOT LOADED` in red (or freeze), and go on when you load it again.
9. Press **STOP** twice: they finish the pass and go home. **START** goes on
   where they stopped.
10. Compare a finished chunk with `quarry.skipped`
    (`edit quarry.skipped` on the main computer).

If something goes wrong, press **LOG**. It uploads all logs to paste.rs, a public
website, and shows the address. The logs hold coordinates.

**How long it takes** (simulated): from Y = 64, about 50 minutes per chunk, 6.5 hours
for ring 1. At 40 layers deep about 18 minutes per chunk.

## The dashboard

| Button (key) | What it does |
|---|---|
| START (Enter) | starts, or carries on with the first chunk that isn't finished |
| STOP (S) | touch twice: finish the current pass, then go home |
| RECALL | touch twice: everybody comes home now |
| SET (C) | rings, most chunks to use, attacking, start over |
| UPD (U) | touch twice: download the newest version |
| LOG (L) | every turtle uploads its log, then the main computer does |

Red means: look at it. `T` = has a trash can. `LEFT` = blocks left standing.
**START is refused** when a miner is missing or the row isn't straight, or when the
rings need more chunks than the limit in SET. The log says why.

Settings also work in the shell: `set quarry.rings 2`, `set quarry.max_chunks 25`,
`set quarry.attack true`; reboot the main computer after.

**Junk and never-dig lists:** run `edit lists` on the main computer. All names are
in that one file, the trash can's too. It counts from the next START.

## Running it on a server

The simulator **fails any run** that breaks one of these limits:

| Limit | |
|---|---|
| Radio, one computer | at most 1 message in any second (GPS computers too) |
| Radio, whole fleet | under 1 message a second on average |
| Broadcasts | only for first contact and to find each other after a restart |
| Idle or stopped | at most 5 messages in 10 minutes; no turtle commands, no file writes, no polling |
| Dashboard | at most 1 redraw a second, only rows that changed |
| Everything booting at once | at most 8 messages in one second; turtles take turns, and never download from the internet |
| Digging | never outside the planned rings, never on the "never dig" list |
| Items | never on the ground |
| Chunks | never more than the limit; never looks into a chunk that isn't loaded (in CC: Tweaked, looking loads it) |
| Attacking | off unless you turn it on |

Every turtle has its own second in a 20-second round, by the in-game clock.

Measured in the simulator, 16 lanes, ring 1, 40 layers deep, 8x6 monitor:

| While mining | Old version (`main`) | This version | Worst single second, old | new |
|---|---|---|---|---|
| Messages/s | 0.49 | **0.33** | 15 | 6 |
| Deliveries/s | 0.54 | **0.33** | 239 | 18 |
| Monitor calls/s | 21.2 | **8.9** | 642 | 565 |
| File writes/s | 19.5 | **0.30** | 102 | 5 |
| Turtle commands/s | 43.4 | **38.0** | 103 | 98 |

| Idle, per 10 minutes | Old version | This version |
|---|---|---|
| Messages | 36 | **0** |
| Program wake-ups | 178 | **0** |
| Monitor calls/s | about 5 | **0** |
| File writes/s, turtle commands/s | almost 0 | **0** |

(The old numbers are from the old simulator, with its simpler world. Its idle time
starts right after the last turtle is home, the new one a minute later.)

"Deliveries" are messages arriving at a computer. The old version saved a file
before every single move; this one asks GPS after a restart instead.

On a server you also need: the chunks force-loaded while you're offline (FTB
Chunks' `force_load_mode`, and the server's own limit), turtles allowed in your
claim, and HTTP to GitHub allowed for the main computer (only for install and
update). Ask the admins whether quarries are allowed.

## What must be checked in game

Only simulated or read in the mods' source code:

- [ ] **Everything end to end.** No part of this version has run in Minecraft.
- [ ] **Allthemodium, Vibranium, Unobtainium ore**: by the source code they refuse
      turtles, so they're left standing and reported. Other ores above diamond
      level are left standing too, by their tag. Check both.
- [ ] The trash can: it can be placed above or below a turtle, takes items from
      `drop`, and comes back into the turtle when dug.
- [ ] Turtles may dig in your own FTB Chunks claim. (If not, the lane says "claimed
      chunk?". Look at the "fake players" setting of your team.)
- [ ] The limit of 25 force-loaded chunks: ATM 10 may have changed it.
- [ ] What a turtle does at a chunk that isn't force-loaded (waits, or freezes).
- [ ] The chest above and the chest below the service turtle work with `suck` and
      `drop`. Mods' chests should too.
- [ ] GPS with ender modems, and the time all turtles need after rejoining.
- [ ] A real crash. Minecraft saves chunks at different moments, so a turtle that
      crossed a chunk border right then could be doubled or missing. Programs can't
      repair that: remove or replace the turtle.
- [ ] Mobs, players and pets in the way; gravel, lava and water in the lanes.
- [ ] Blocks the never-dig list should have but doesn't (your own mods' machines).
- [ ] With `doDaylightCycle` off, leaving and rejoining works, but after a **crash**
      some blocks may be left behind (the clock can't show how old the world is).
- [ ] Whether the server feels the load as little as the numbers say.

## Files

| In this repository | In game | |
|---|---|---|
| `ControlCPU` | `c` | main computer |
| `ServiceTurtle` | `s` | service turtle |
| `TurtleTest1` | `m` | miner |
| `Join` | `join` | sets up a turtle; its boot loader |
| `Lists` | `lists` | junk, never-dig and other names |
| `sim/` | | the simulator and its tests ([README](sim/README.md)) |
