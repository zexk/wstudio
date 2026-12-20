# Gamepad

Select a melodic track or open its piano roll. Hold a button to sound its
scale degree and release it to stop. Multiple buttons can sound together.
The project scale and keyboard octave set the pitches (default C major, C4).

| Degree | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Button | D-pad left | Up | Right | Down | Square/X | Triangle/Y | Circle/B | Cross/A |

In chord mode, the bumpers (L1/LB and R1/RB) choose a pair of chord types.
Hold R2/RT to play the second type. Add L2/LT to any shape for first
inversion. Changing modifiers reshapes a chord while its degree is held.

| Bumpers held | R2 released | R2 held |
| --- | --- | --- |
| Neither | Triad | Seventh |
| L1 | Sus2 | Sus4 |
| R1 | Add9 | Ninth |
| L1 + R1 | Eleventh | Thirteenth |

Press Create/Select/Back to switch to melody mode.
The same buttons now play individual scale notes. L2 and R2 shift them
down or up an octave, and L1 and R1 flatten or sharpen by a semitone.

Move the left stick sideways for MIDI pitch bend. Its vertical travel sets
dynamics, since the buttons have no velocity: at rest notes play at
`wstudio.o.default_velocity`, pulled down they play softer, and pushed up
they play louder while channel pressure swells the notes already held.
Push the right stick in any direction for the modulation wheel (CC1). Its
effect depends on the instrument patch. Center either stick to reset its
expression. L3/R3 shift the keyboard octave down/up, Options/Start toggles
playback, and Guide/PS releases held pad notes when the OS forwards that
button.

On a drum or slicer track, from the track list or its step grid, the same
eight buttons play pads or slices 1 to 8 in the order above. Hold L1 for
9 to 16, R1 for 17 to 24, or both for 25 to 32. The left stick sets dynamics
the same way. Hold R2 to repeat the held pads on every sixteenth while the
transport runs, on the swung grid. Pushing the right stick away from center
thins the repeats out, down to none at the edge. Only the first hit of a
repeat is recorded.

To capture a performance, use insert mode in the piano roll, drum grid, or
slicer grid with the transport rolling. Notes use the current grid and
piano-roll note length. `:capture-midi` can also recover the last 30
seconds of melodic playing.

The GUI uses GLFW gamepad mappings. The Linux TUI reads the first accessible
standard gamepad from /dev/input/js*. USB and Bluetooth use the same controls.

