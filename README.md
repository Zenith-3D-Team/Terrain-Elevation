# Terrain Elevation

A [Zenith](https://github.com/unjustodin/Zenith) add-on that draws hills under Factorio's flat
world: gentle rises and valleys, the ground sloping down to lakes and the sea, and Factorio's
cliffs as real steps, with the high ground on the side Factorio gives them.

**Drawn only.** Factorio itself stays flat: nothing this add-on does changes the game, and other
players see nothing of it. Zenith lifts everything it draws by the height under it: the ground,
buildings, belts and the items on them, ghosts, wires, icons and effects. The mouse and the camera
follow the hills.

Needs Zenith with add-on API 1.2 (`api.terrain`); levelling under buildings and reading late-loading cliffs need its `buildings_in_chunk` and `take_changed_chunks`.

**Early.** Expect rough edges (see below).

## Installing

Put this folder (or a zip of it) in Zenith's add-ons folder:

- Windows: `%APPDATA%\Godot\app_userdata\Zenith\addons\terrain-elevation\`
- Linux: `~/.local/share/godot/app_userdata/Zenith/addons/terrain-elevation/`

Then switch it on in Zenith's **Add-ons** menu.

## Settings

On its page of the Add-ons menu:

| Setting | Default | |
|---|---|---|
| Hills | on | Draws the hills |
| Hill height | 6 tiles | The highest they rise. Keep it low: belts and rails tilt with the ground |
| Hill size | 192 tiles | How wide a hill is; wider is gentler |
| Small bumps | 1.0 | Little rises and dips on top |
| Flat ground by water | 28 tiles | How far from water the ground slopes down to the water's level |
| Level the ground under buildings | on | Flattens the hills under every building, belts, rails and pipes included, blending back over 4 tiles |
| Hills arrive with the chunks | on | Works out the hills at once when the view moves to new ground, ahead of the way it moves (off: as 0.1.5, once the chunks' reading settles) |
| Fade new hills in | 0.6 s | New hills rise over this time instead of popping up (0: at once; needs a Zenith that knows `fade_in`) |
| Cliff height | 2.2 tiles | How much higher a cliff's high side is (0: cliffs just sit on the hills) |

## How it works

`main.gd` reads where the client's loaded chunks have water, cliffs and buildings
(`api.terrain.chunk_kinds`, `cliffs_in_chunk`, `buildings_in_chunk`), a few chunks a frame within
a millisecond of the main thread, and reads a chunk again when Zenith says its buildings changed.
A chunk counts as changed only when what it holds changed, whatever order Zenith lists it in, and
only inside the field's square. When that or a setting changes, or the camera moves far, and things
have been quiet for 0.8 s (at most 8 s, and at least 3 s after the last field),
`scripts/heights.gd` works out a new height field on a worker thread: a grid of 768 x 768 heights,
2 tiles apart, round the camera's focus (1,536 tiles across). The grid keeps its place until the
camera is 256 tiles from its middle. With "Hills arrive with the chunks" (the default) a grid that
must move doesn't wait for quiet: it starts at once as a high-priority job, centred up to 192 tiles
ahead of where the camera is heading (2.5 s of its movement) and started as soon as the camera will
be 256 tiles out that soon; the first one waits only for the chunks within 6 rings of the camera
(read faster meanwhile, 1 s at most); other changes wait 0.4 s of quiet (at most 2 s, at least
1.5 s after the last). When the grid moves, the hills' noise where the old and new squares overlap
is copied across, and only the new strips are worked out:

- **Hills:** fractal noise over the map, seeded by the save and planet, so a spot always has the
  same height.
- **Cliffs:** terraces. Near the cliffs the ground blends every cliff round it (which side it is on), so a chain
  of pieces makes one smooth edge; further out the high side stays high, so a ring of cliffs stands up as a
  plateau, and past the end of a line the step ramps back down. The rock sits on the low ground and the high
  ground stays level right up into it, so the rock's face is the drop (Cliff height, 2.2 tiles by default).
- **Water:** everything eases down to 0 near water, so lakes keep their level.
- **Buildings:** the ground is levelled under each building, neighbours sharing one floor.
- **Blown-up cliffs:** where a cliff is gone the step opens into a slope about 10 tiles wide.
- **Edges:** the grid fades to flat at its border.

Each of those stages is kept with what it was worked out from, and only the stages a change
touches are worked out again: a building placed only levels the pads again (about 40 ms of a worker
thread instead of 0.6-0.8 s), new water redoes the shores (about 0.3 s), a changed cliff the
terraces (about 0.5 s). The field is the same, to the bit, as one worked out afresh.

It hands the grid to Zenith with `api.terrain.set_heights`, with its lowest and highest height (the
image's `lift_range`, which a newer Zenith takes instead of measuring every texel again), and
Zenith's shaders lift every vertex by it. A newer Zenith also takes the image's `fade_in` and
blends from the last field to the new one over that time (Fade new hills in), so hills rise rather
than pop up.

## Known gaps

- The hills don't come from Factorio's own elevation (the noise Factorio places water and cliffs
  by), so they don't follow the map's real shape; cliffs only get steps where they are.
- When new water, cliffs or buildings load, the hills there change in a new field (faded in with a
  newer Zenith); ground past the grid's 1,536 tiles is flat until the grid moves there.
- Some things Zenith draws on the CPU still sit at the old height: the character's lights,
  health bars, selection boxes, Alt-mode's screen icons, lamps' lights.
- Off on space platforms.

## Changes

- **0.1.6:** hills arrive with the chunks. A grid that had to move waited for the chunks' reading to
  go quiet, which never happened while the camera moved into new ground, so the new ground stayed
  flat up to 8 s and then the whole grid (all 590,000 texels of noise, on a low-priority thread
  behind Zenith's own jobs) was worked out again. Now it starts at once, at high priority, ahead of
  the camera's movement; the noise of the overlap is copied, not worked out again; the ground
  stage skips its sum and second range pass without cliffs and fades only the grid's border;
  the first grid comes once the near chunks are read; new hills fade in (Zenith with `fade_in`).
  Both behind settings (off: as 0.1.5).
- **0.1.5:** much less work. 0.1.4 worked out the whole field again (0.6-0.8 s on a worker thread)
  every few seconds for as long as Zenith ran: whenever Zenith drew a chunk again (a building placed
  or turned nearby, the bridge resending a chunk) its records came back in another order, which
  counted as a change. Now only a real change in the field's square makes a new field, changes close
  together make one, the field keeps its place while the camera stays near its middle, and only the
  stages a change touches are worked out again. Reading chunks keeps to about a millisecond of the
  main thread a frame, and a long view distance no longer drops and re-reads loaded chunks. Each
  field carries its height range, so a newer Zenith doesn't measure it again. A chunk whose water
  was all filled in loses its shore. The hills look the same.
- **0.1.4:** the ground levelled under buildings, blown-up cliffs open into slopes, cliffs read
  again when they load late.
- **0.1.3:** cliffs: the high ground stays level right up into the rock, the step under it.
- **0.1.2:** cliffs: one smooth terrace edge from a blend of the cliffs round each spot, the rock on
  the low ground.
- **0.1.1:** cliffs as terraces on a 2-tile grid.
- **0.1.0:** hills, shores and cliff steps for Zenith (add-on API 1.2).

## Licence

MIT (LICENSE). Zenith's add-on exception lets add-ons that use only its API pick their own licence.
