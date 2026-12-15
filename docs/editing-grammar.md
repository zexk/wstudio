# Editing grammar

The five pattern editors (piano roll, drum grid, slicer grid,
arrangement, automation) share one vim-flavored grammar. Each editor's
input file
(`src/ui/editors/<name>.zig`) implements it against its own axes; this
page is the canonical description, so per-editor comments only note
where that editor deviates.

## Modes

- **Normal**: motions and edits, listed below.
- **Insert** (`i`): the qwerty piano-key layout owns every key,
  including h/j/k/l, until escape. Editors bypass their own key switch
  entirely in insert mode; notes played while the transport rolls are
  recorded into the pattern (quantized against the audio thread's own
  playhead), otherwise insert is pure audition.
- **Visual** (`v`) / **visual line** (`V`): anchors a selection. Both
  anchor the time axis; they differ on the second axis, the way vim's
  blockwise and linewise visual modes do. A "line" here is one full
  column of the grid at a step, so linewise means every pitch, pad, or
  slice.
  - `v` is blockwise: the selection also anchors to the cursor row, so it
    starts one row tall and `j`/`k` grow the band. This is what selects a
    single voice out of a chord, or one pad's fill.
  - `V` is linewise: the row axis is left open and every row is in. This
    is what visual mode did unconditionally before the row axis existed,
    so the old gesture is one shifted keystroke away.
  - The automation editor and the tracks list have no second axis, so
    `v` is the only form there.
  - In the arrangement a "row" is a lane, so `V` cuts or copies a bar
    range across every track at once. That lands as a single multi-lane
    undo entry (see docs/undo-redo.md), not one per lane.

  `y`/`d` act on the selection, escape cancels. While visual mode is
  active every unrelated key is swallowed so a stray press cannot
  switch views or curves mid-selection.

  In the piano roll, `enter` starts selected-note editing, and the
  selection recolours so the two modes are told apart on the grid. The
  same fingers now move the notes: `h`/`l` in time, `j`/`k` in pitch,
  with `H`/`L` and `J`/`K` taking the musical step up from those (a beat,
  an octave). `[`/`]` resize, `<`/`>` change the field selected by `f`/`F`,
  `;`/`'` micro-nudge, `r` reverses in
  time and `i` inverts around the midpoint of the selected
  NOTES' own pitch range, not of the selection band, so the figure stays
  where it sits and the extremes only trade places - `r` and `i` work in
  plain visual mode too. `enter` or escape returns to
  selection.

  Drum and slicer grids use the same `enter` edit layer. Use `[` and `]`
  to shorten or extend selected notes by the current snap. Their normal
  per-hit velocity, tune, microtiming, retrigger, probability, and condition
  keys apply to every active hit in the selection (`R` handles retrigger in
  this layer). Like the piano roll, `h`/`l` move hits in time, `j`/`k` move
  them between rows, and `H`/`L` and `J`/`K` use the coarser beat and bank
  increments. `r` reverses in time and `i` inverts across the selected row
  band. `enter` or escape returns to selection.

  In normal mode, `M` grabs one note for the same move gestures, including
  `H`/`L` by a beat and `J`/`K` by an octave. `Y` clones it first, matching
  FL Studio's shift-drag workflow. Escape, `M`, or `Y` drops the note.
- **Command** (`:`) / **search** (`/`): handled outside the editors.

## Counts

A `1`-`9` prefix repeats the next motion (`3l`, `12h`, `2j`). Vim rule:
the count binds to the command it precedes and dies with it; a key the
editor handles discards any unused prefix. Digits typed while an
operator is pending extend the count without cancelling the operator.

A few commands read the count as a quantity rather than a repeat: `p`
pastes that many copies, `+`/`-` transpose by that many semitones, and the
piano roll's `cc` chord stamp takes it as an inversion (`2cc` = second
inversion; the arming `c` stashes the count so the pair can read it).
Those read the raw count, so a bare press means zero inversions rather
than one.

## Motions

- `h`/`l`: one step (piano, drum, slicer, automation) or one grid cell
  (arrangement - whatever `zg`/`zG` currently set, a beat at the default
  1/4).
- `H`/`L`: 4 steps from wherever the cursor is (one beat), or 4 cells in
  the arrangement.
- `w`/`b`: one beat, snapped to beat boundaries (unlike `H`/`L`, which
  do not snap). The piano roll respects the triplet grid (6 steps per
  beat under `T`); the drum grid, slicer grid, and automation hardcode
  4 steps, matching the visual `|` separators. A true musical-bar jump was tried
  and rejected as too coarse: on a default 16-step pattern it crossed
  the whole visible grid in one press. The implementing functions are
  still named `jumpBar`/`barLenSteps` for historical reasons; despite
  the names the unit is one beat. The arrangement is the one editor
  where the unit really is a musical bar - its grid cells are small
  enough that a song needs the coarser tier, and `W`/`B` go coarser
  still (the next clip edge on the lane). That bar is the project's base
  signature, not the meter map: a jump unit that changed length partway
  down the timeline would make the motion unpredictable, so a meter point
  moves the ruler's bar numbers without moving `w`/`b`.
- `g`/`G` are a two-key pair in normal mode (the `gg` style): `gg` = start,
  `gG` = end, in every editor that has a start/end (piano roll, drum grid,
  slicer grid, automation, and the sampler/synth/soundfont param lists). The
  arrangement is the exception: `gg` = bar 0, `gG` = the song's end, and
  `gs` plays from the cursor. Visual mode and operator-pending keep the
  single-key `g`/`G` motions.
- Bare `0` also jumps to the start of the time axis in every grid editor,
  matching vim's start-of-line motion. It works in normal and visual mode
  and after an operator (`v0`, `d0`, `y0`). After a count it remains a digit,
  so `10l` still moves ten cells.
- `z` is the grid prefix: `zg` = finer timing grid, `zG` = coarser, in the
  piano roll, drum grid, slicer grid, and arrangement. The synth editor's
  single `z` (section focus) and the tracks view's `z` (fold) are untouched.
  On drums and slices, `n` and Enter place notes one snap cell long.
  Change snap to mix lengths without moving existing notes. Use `g[` and
  `g]` to resize one note. A new attack inside a held note splits it.
  Gates follow note length, rolls divide it, and one-shots play through.
  In the terminal, `=` marks a sustained note and `+` marks several attacks
  in one cell. Ctrl-drag to size a note. In the GUI, drag empty space to
  draw, a note body to move, or its right edge to resize. Shift-drag paints
  notes. Right-drag erases in both frontends.
- `c` is the chord prefix on the piano roll: `cc` stamps the current chord
  quality at the cursor, `co`/`cO` cycle the quality, `cr`/`cR` the voicing
  (all re-stamped in place). The single-key `C` still stamps an instant 7th
  and seeds the cycle; the old single-key `o`/`O`/`r`/`R` cycles now live
  behind the prefix. Visual mode keeps its single-key `o` (selection end)
  and `r` (reverse).
- `j`/`k`: the second axis where one exists (pitch, pad, lane, value
  nudge in automation). In blockwise visual mode they grow the selected
  row band. Never valid as an operator motion: `d`/`y` + a motion is
  always linewise, so `d3l` clears every row across the range it covers.
  `v` first is the route to a blockwise operator, exactly as in vim.

## Operators

`d` and `y` arm an operator; a motion (`h`/`l`/`H`/`L`/`0`/`g`/`G`/`w`/`b`)
completes it over the range from the arming point to where the motion
lands. Doubling the key acts on the line tier (below). Any other key
cancels. `dw`/`yw` end at the last step of the nth beat forward, not at
`w`'s own landing step, mirroring vim's `dw` word-end nuance.

## The char/word/line hierarchy per editor

| editor      | char (`x`)       | word (`w`/`b`, `dw`) | line (`dd`)             |
|-------------|------------------|----------------------|-------------------------|
| piano roll  | note at cursor   | beat                 | cursor pitch's row      |
| drum grid   | step at cursor   | beat (4 steps)       | cursor pad's row (= X)  |
| slicer grid | step at cursor   | beat (4 steps)       | cursor slice's row (= X)|
| arrangement | clip under cursor| bar                  | whole lane              |
| automation  | point at cursor  | beat (4 steps)       | whole curve             |

The arrangement collapses a tier at the char end: `x` cuts the cell
under the cursor out of whatever clip covers it, so there is no separate
"delete the clip" key below `dd`'s whole lane. `S` is the one arrangement
edit outside the hierarchy: it removes nothing, it divides the clip under
the cursor into two that between them play exactly what the one did.

`yy` in the piano roll and drum grid is the whole-pattern yank rather
than a one-row yank: it is the cross-track pattern-copy vehicle (`p`
pastes it into another track), and a one-pitch/one-pad yank would have
no paste story of its own. Whole-pattern clears live in `:clear` or a
full-range visual `d`. The slicer grid's `yy` is a full-width range
yank instead (it has no pattern variants and its rows are clip-specific
chops, so there is no cross-track paste story).

## Paste

`p` pastes everywhere except the automation editor, where `p` opens the
param picker and `P` pastes instead.

## Dot-repeat

`.` repeats the last compound edit only: param nudges, note drags,
clip moves, and range operations. A repeated drag applies to the note
under the new cursor; a repeated range op reuses the same width at the
new cursor. `.` takes no count override.
