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
| Quick building updates | on | A building placed or removed redoes only the ground round it (unfaded), and nothing is sent to Zenith when no height changed. Off: the whole field again, faded in |
| Calm redraws | on | Cliffs and water found while exploring are gathered into one new field once you stop (up to 15 s), not one every few seconds. Off: as before 0.1.9 |
| Keep hills on disk | on | Finished hills are kept in Zenith's user data, so a start or a return to a place shows them at once and only what changed is worked out again (off: as before 0.1.10) |
| Disk space for hills | 512 MB | The most the kept hills take (about 10-20 MB a place); the oldest go first |
| Keep places in memory | on | The last 3 places' hills, cliffs and water kept in memory (about 14 MB each), so going back redoes only what changed (off: as before 0.1.10) |
| Hills at once on start | on | With nothing kept for the place, the hills alone show as soon as the game starts; cliffs, water and buildings follow once the ground near you is read (off: as before, the first hills wait up to a second) |
| Fast native maths | on | Works the hills out in Zenith's C++ (`api.terrain.native()`, Zenith 0.2.3 on Windows): the same heights to the last bit, a field in tens of milliseconds instead of a second or more. Off, or on a Zenith or platform without it: this add-on's own script, as before 0.1.11 |
| Note each field in the log | off | A line in Zenith's log for every new field (where, its cliffs, water and buildings, how long it took). Off: only a game's first. On: as before 0.1.12 |
| Work on Zenith's job threads | on | The field's maths, the kept field's reading and the writes to disk run on Zenith's own job threads (`api.jobs`, add-on API 1.96), which the render thread never takes a job from. Off, or on an older Zenith: Godot's shared worker threads, as before 0.1.13 |
| Redo only round changes | on | Cliffs or water found in a few chunks work out the cliffs' terraces or the water's distances again only in a window round those chunks (about a ninth of the grid for one chunk's cliffs), to the same floats as the whole grid gives. Off: the whole grid, as before 0.1.13 |
| Terraces with their cliffs | on | With *Redo only round changes*, cliffs or water found in chunks close together (within 12 chunks) are drawn after the quick waits (about 2 s), even while moving, instead of waiting for calm (up to 15 s). Off: as before 0.1.13 |
| Buildings kept per chunk | on | Each chunk's buildings kept as a packed list when read, so a new field gathers them with a copy instead of building a list of lists (the same heights). Off: as before 0.1.13 |
| Fewer kept places on disk | on | A place isn't written to disk when one written this session covers three quarters of it or more (fields 64 tiles apart overlap 92-96%). Off: every place written, as before 0.1.13 |
| Cliff height | 2.2 tiles | How much higher a cliff's high side is (0: cliffs just sit on the hills) |
| Step on the cliff's line | on | The ground steps up right at the cliff's line, so the rock's whole face shows (off: the step under the rock's front, as before 0.1.7) |
| Step follows the rock | on | The step follows each cliff's own rock (round its corners, to a chain's end), and only the cliff beside the ground decides which side of the step it is on (off: as 0.1.7, with a groove a tile or two in front of the rock and corners' steps off their rock) |
| Bare ground by cliffs | on | The ground at a cliff's foot and along its top drawn as bare rock and dirt, as Factorio's scree (needs a Zenith that reads a third channel, `api.terrain.channels()`) |

## How it works

`main.gd` reads where the client's loaded chunks have water, cliffs and buildings
(`api.terrain.chunk_kinds`, `cliffs_in_chunk`, `buildings_in_chunk`), a few chunks a frame within
a millisecond of the main thread, and reads a chunk again when Zenith says its buildings changed.
A chunk counts as changed only when what it holds changed, whatever order Zenith lists it in, and
only inside the field's square. When that or a setting changes, or the camera moves far, and things
have been quiet for 0.8 s (at most 8 s, and at least 3 s after the last field),
`scripts/heights.gd` works out a new height field on a worker thread (in Zenith's C++ when it has it: *Fast native maths*): a grid of 768 x 768 heights,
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
- **Cliffs:** terraces. Near the cliffs the ground blends the cliffs round it (which side it is on), so a chain
  of pieces makes one smooth edge: each cliff only beside its own run, along its rock's own line (straight,
  a corner's quarter circle round its cell's corner, a chain's end a tile into its cell), a nearer one
  counting for more; further out the high side stays high, so a ring of cliffs stands up as a
  plateau, and past the end of a line the step ramps back down. The step is hard and on the cliff's line
  (within 0.2 tile either side; on the 2-tile grid within a texel), so the ground on the low side is low
  under the rock's whole face whichever way the cliff faces, and Zenith seats the rock in it: on the low
  ground, grown with a terrace taller than its own height and never smaller than Factorio's, never under
  the high ground (Cliff height, 2.2 tiles by default). A third channel says how near a cliff each spot is
  (fully within 1.5 tiles of the rock, fading out 6 tiles out on the low side and 3.5 on the high), and
  Zenith tints the ground there to bare rock and dirt.
- **Water:** everything eases down to 0 near water, so lakes keep their level.
- **Buildings:** the ground is levelled under each building, neighbours sharing one floor (not under
  cars, tanks, spidertrons or trains: Zenith 0.2.3 leaves vehicles out of `buildings_in_chunk`).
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

## Tests

`tests/heights_test.gd` checks the cliffs' step against its table (where the ground stands across a
straight cliff for each facing, with the step on the line and the old one), each piece's own line
(corners' quarter circles, chain ends), a closed chain round a plateau with outer and inner corners
and staircase sides (no groove in front of any piece, the ground 2 tiles out on the low ground; 0.1.7's
way had both), a gap opening into a slope, the third channel, building patches (0.1.9), and kept fields written and read
back (0.1.10). It needs no add-on API: run it with any Godot 4.4+ project, e.g. from
Zenith's client folder, `godot --headless --path client -s <this folder>/tests/heights_test.gd`.
`tests/notes_test.gd` checks that only a game's first field is noted in the log unless *Note each
field in the log* is on (0.1.12).
`tests/window_test.gd` (0.1.13) checks, for the GDScript and the native maths, that a cliffs' or water's redo in
a window round the changed chunks gives the field a whole redo gives, to the last float (cliffs added, removed,
turned, at the grid's corner, the first in a field; ponds added, by the lake, removed; both at once; a second
window over the first; a change too spread out takes the whole grid). `tests/update_test.gd` checks where jobs
run (api.jobs, else Godot's pool), the disk's overlap rule, which changes skip the calm waits, the same field from
each chunk's packed buildings, and the chunks' signatures kept on disk. `tests/native_test.gd` checks the native
maths against the GDScript. All three need Zenith's client folder (`-s` as above, with `--audio-driver Dummy`).

## Kept hills

With *Keep hills on disk* on, each field shown is written (on a worker, compressed) to
`addons-data/terrain-elevation/fields/<map>/<x>_<y>.field` in Zenith's user data (Windows:
`%APPDATA%\Godot\app_userdata\Zenith\`): when the field moves away, when the game ends or the
add-on stops, and at most once a minute while it changes. `<map>` is the save's name (or the server's
address) and the planet, as the hills' noise is. A file holds the settings it was made with, the hills'
noise, the cliffs' terraces, the water's distances and the image Zenith was given, each stage with what
it was made from. At a start the kept field nearest you (if it covers where you are) is read and shown at
once, then worked out again from the ground as read: stages whose cliffs, water or settings are as they
were are reused, and a field identical to the one shown isn't sent again. Delete the folder to forget them.

## Changes

- **0.1.13:** cheaper, quicker updates. Cliffs or water found in a few chunks redo their stage only in a
  window round those chunks (about 250 x 250 texels of the 768 x 768 grid, 9x fewer: a cliff's field
  16 ms instead of 47 with the native maths, 0.3-0.4 s instead of 1.0-1.4 s without), to the same floats as the
  whole grid (`tests/window_test.gd`), so they no longer wait for calm: terraces arrive about 2 s after
  their cliffs, not up to 15 s (*Redo only round changes*, *Terraces with their cliffs*). The add-on's jobs
  run on Zenith's job threads when it has them (*Work on Zenith's job threads*, add-on API 1.96), where the
  render thread can't pick one up and hold the picture. Buildings kept per chunk as packed lists (*Buildings
  kept per chunk*), and a place one written this session covers by 75% or more isn't written to disk again
  (*Fewer kept places on disk*). Each has its setting; off is 0.1.12's way.
- **0.1.12:** no freezes from the log. In a trailer take the picture froze for 0.1-1 s every few
  seconds, each time a field arrived. Timed step by step in the real take: the field's maths and its
  upload took a few milliseconds; the line this add-on wrote to Zenith's log for every field took the
  rest. Zenith prints on the main thread, and with its output going to a file on a hard disk a print
  waits for the disk (27 ms on average, 66 ms at worst with an idle disk; 0.1-1 s during a take). Now
  only a game's first field is noted (*Note each field in the log* writes them all, as before). For a
  slow frame's steps: `--te-timers` after Zenith's `--` (or `TE_TIMERS=1` in the environment) prints the
  add-on's steps for every frame its work passes 8 ms.
- **0.1.10:** hills kept. A start, a join, or going back to a place showed flat ground for 0.3-0.9 s
  (2-3 s on a megabase) while the field was worked out. Now the field shown is kept on disk and shown at
  once next time (*Keep hills on disk*, *Disk space for hills*); the last three places' stages are kept in
  memory, so going back redoes only what changed (*Keep places in memory*); and with nothing kept, the
  hills alone show at the start instead of waiting for the ground near you to be read (*Hills at once on
  start*). The noise was already shifted and reused when the field moves, and buildings already redid
  only round them (0.1.9).
- **0.1.9:** fewer whole fields. A Zenith play-test log showed the field worked out again 14 times in
  one short session at the same place, each time a few buildings were placed or more cliffs read while
  exploring (0.1-0.6 s on a worker each; 2-3 s on a 75,000-building base), and Zenith taking each new
  field in. Now buildings alone redo only the field's 16-texel blocks round them (*Quick building
  updates*; the same heights to the last bit, tested), sent without a fade, and not at all when no
  height changed; cliffs and water found while moving wait until the view is still (*Calm redraws*).
  Pairs with Zenith's `--ground-swap` fix (a new field no longer re-binds the height textures).
- **0.1.8:** no groove at a cliff's foot. Every cliff decided which side of its step the ground was on
  as far as 24 tiles past the ends of its 4-tile run, so round a chain that turns (Factorio's cliffs
  wander, and every plateau has corners) the cliffs further along lifted the ground in front of a rock:
  held down by its own cliff at the foot, the ground rose again 0.3-0.7 tiles (of a 2.5-tile terrace) a
  few tiles out, a groove a tile or two in front of the rock. And a corner's step ran straight through
  its cell's middle, 0.8-1.4 tiles off the rock's quarter circle, lifting the ground in front of an
  outer corner by up to 1.9 tiles a tile out. Now each cliff's step follows its rock's own line (the
  corners' quarter circles, a chain's end a tile into its cell), a cliff decides only beside its own run
  (or in a gap, where the cliffs round it make the slope together, as before), and a cliff further away
  than the nearest counts for less. On a plateau with every kind of piece the groove is gone (at most
  0.01 tile, was up to 0.72) and the ground 2 tiles out is the low ground (at most 0.09, was up to 1.5).
  Cost: about 0.2 s more on the worker thread for 560 cliffs, only when the cliffs change. Cliffs now
  come with their orientation. The old way behind the setting *Step follows the rock*. (Zenith's own
  part, in Zenith: the flat ground in front of a cliff was shaded as a 21-33 degree slope and lost its
  decoratives, `--cliff-ground-normal=old`.)
- **0.1.7:** cliffs seated in their terrace. The step moved from under the rock's front (-1.2 to -0.2
  tiles onto the high side) onto the cliff's line (-0.2 to 0.2), and inside a chain the pieces no longer
  soften each other's step (only a real end or a gap opens into a slope), so a south-facing cliff's face
  is no longer buried to its column tops: the ground stood at 68% of the terrace where its tallest
  columns are and 30% at its foot, now 8% and 0 (`tests/heights_test.gd`); with Zenith 0.2.3 the rock
  also grows with a taller terrace. The old step behind the setting
  *Step on the cliff's line*. And a third channel, how near a cliff, for Zenith's bare ground by cliffs
  (*Bare ground by cliffs*; given only to a Zenith that reads it, `api.terrain.channels()`).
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
