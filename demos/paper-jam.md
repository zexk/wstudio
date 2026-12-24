# Paper Jam

[Paper Jam](paper-jam.wsj) is a 68-bar rap instrumental in F-sharp minor
at 92 BPM. It borrows the drum kit, typewriter and two bass sounds from
[Fine Print](fine-print.wsj). The kick plays a two-bar phrase. In the
second bar a short bass pluck doubles an extra kick just before the snare.
The sub sits that hit out.

## From five instruments to one slice

Play [Rush](paper-jam-rush.wsj) in pattern mode. A grand piano, clean
electric guitar, violins, cellos and muted trumpet play four bars in
B minor at about 122.8 BPM. This is the source of the **Proof** track.

The slicer holds a mono bounce of Rush cut into 16 beats. Lowering a
slice by five semitones brings it down to F-sharp minor and stretches
one beat to fit 92 BPM. A 12-bit crusher, tape and chorus give the
five instruments a common texture.

| Bar | What to listen for |
| ---: | --- |
| 1 | Proof plays the cuts in order through a moving low-pass filter. Slice 15 runs backwards into the carriage return. |
| 5 | For four bars the hook uses just the first cut. The third hit in each bar comes up a semitone. |
| 13 | Solo **Knock**, **Deed** and **Escrow** to hear the two-bar rhythm. Bring **Pulp** back for two plucked notes just after the snare. |
| 37 | **Ink** and **Pulp** have the first two bars of the verse to themselves over the rhythm section. |
| 53 | **Royal** sticks on a key. Proof repeats the first cut faster and lower, then plays the reversed slice twice. |
| 65 | The band signs off with a final hit and the typewriter bell. |

The project opens in song mode. Switch to pattern mode for a four-bar
variation on the hook.

## Sounds

Both projects use wstudio's [bundled acoustic library](../src/assets/library/README.md).
Keep `share/wstudio/library` with the application. The two synth patches,
the Rush bounce and all 20 drum and typewriter pads are stored in Paper Jam.
The [Fine Print credits](fine-print.md#sounds) list the factory hits and the
CC0 sources for the additional pads. All the musical parts were written
in wstudio.
