# Transcript Tab for Final Cut Pro

Premiere-style text-based editing inside Final Cut Pro. Transcript Tab adds a fifth tab to the
inspector, next to Video, Audio and Info, where you can read, search and edit with the words
people actually said.

It's a plugin for [SpliceKit](https://github.com/elliotttate/SpliceKit), so it needs a
SpliceKit-patched copy of Final Cut Pro.

![The Transcript tab in the Final Cut Pro inspector](docs/transcript-tab.png)

## What it does

**Transcripts**
- Shows Final Cut Pro's own transcripts, in any language Final Cut Pro transcribes. A clip without
  one shows a **Transcribe** button that runs FCP's built-in transcription (the same as Modify ›
  Analyze and Fix › Transcribe) in the language you pick, and saves the result in the library.
- For English, **Speakers › Detect** also runs SpliceKit's Parakeet model in the background and lines
  each word up with the audio, so word timing matches what you hear at your cuts: a word you've cut
  off no longer shows, and one you can still hear does. It also puts back the ums and uhs Final Cut
  Pro leaves out, so you can delete them. The text itself stays Final Cut Pro's. Turn the timing off
  in View › Precise word timing.

**Browser clips**
- Click a word to move the browser playhead there.
- Drag across words to mark them as the clip's In and Out, then press E, W, D or Q to append,
  insert, overwrite or connect just that sound bite.

**The timeline**
- Select a clip in the timeline to see the whole timeline's transcript, with trimmed words left out.
- Click a word to jump the playhead; the current word follows playback.
- Drag across words to set the timeline's In and Out around them.
- Select words and press Delete to ripple-delete them from the timeline (Shift-Delete leaves a gap).
- Speech from connected clips appears where the primary storyline has a gap.

**Cleanup**
- Filler words (um, uh, ah…) are highlighted, and one button deletes them all.
- Pauses longer than a threshold you choose are shown and can be deleted in one go, keeping a
  little air on each side.

**Speakers**
- Detect speakers with SpliceKit's built-in speaker detection (about 4 minutes for an 80-minute
  interview; reading audio from FCP's proxy media when it exists is much faster).
- Each speaker gets a color of their own (kept apart from Final Cut Pro's role colors, which mean
  Dialogue, Music and Effects), with an optional color bar beside their lines. Hover a name and
  click the color dot to change it.
- Double-click a name to rename it everywhere; right-click a line to assign it to another speaker.
- Show one speaker at a time.

**Find, fix and export**
- Find & Replace (⌘F), and double-click a word to correct a transcription mistake.
- Export a timecoded transcript (Premiere Pro's layout), a transcript grouped by speaker (one timecode per speaker turn), plain text, or SRT subtitles.
- Copy: select text and press Cmd-C to paste it anywhere as plain text, with speaker names and without timecodes (nothing selected copies the whole transcript).
- The **?** button at the bottom left opens the manual.

**View options**
- Timecode style (short, minutes:seconds:frames, project timecode, or hidden), transcript text
  size, color bars, a darker background, and precise word timing. The panel is laid out like Final
  Cut Pro's own inspectors, and every section folds away.

## Requirements

- Final Cut Pro **13.0** patched with SpliceKit: [3.3.9](https://github.com/elliotttate/SpliceKit)
  or [4.x](https://github.com/latenitefilms/SpliceKit) (1.3.2 was the last release tested on FCP 12.4). Transcript Tab uses Final Cut Pro's private classes, so other versions of FCP or
  SpliceKit may need changes.
- macOS 14 or later, Apple silicon or Intel. Speaker detection and precise word timing need Apple
  silicon (SpliceKit's Parakeet tools are Apple silicon only).
- Word alignment uses the small Parakeet CTC model that SpliceKit's speech tools keep in
  `~/Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml`. Without it, Detect
  still works and keeps Parakeet's own (rougher) word times; the log says "no word alignment".

## Install

1. Quit Final Cut Pro.
2. Open **Terminal** (Applications › Utilities), paste this line and press Return:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/bcassin/fcp-transcript-tab/main/install.sh | bash
   ```
3. Open the SpliceKit-patched Final Cut Pro. Select a clip, then click the new tab in the
   inspector.

Run the same line again to update. Your speaker names and word corrections are kept.

Please use the Terminal line rather than downloading the zip in a browser: macOS blocks plugins
that come through a browser.

<details>
<summary>Install by hand instead</summary>

1. Download the zip from the [latest release](../../releases/latest) and unzip it. You get a folder
   called `com.innerparakeet.transcript-tab`.
2. Quit Final Cut Pro and move that folder into SpliceKit's plugins folder:
   `~/Library/Application Support/SpliceKit/plugins/`
   (In Finder: Go › Go to Folder…, paste the path, press Return.)
3. Clear the mark macOS puts on downloads by running this in Terminal:
   ```bash
   xattr -dr com.apple.quarantine ~/Library/Application\ Support/SpliceKit/plugins/com.innerparakeet.transcript-tab
   ```
4. Open Final Cut Pro again.

If you skipped step 3, macOS shows a "TranscriptTab.dylib Not Opened" prompt when Final Cut Pro
starts. Click **Done** (not Move to Trash), quit Final Cut Pro, run the command from step 3, and
open it again.

</details>

### Install from source

```bash
git clone <this repository>
cd fcp-transcript-tab
tools/install-from-source.sh
```

Then restart Final Cut Pro. `./build.sh` on its own builds the release zip into `dist/`.

### Remove

Quit Final Cut Pro and run:

```bash
curl -fsSL https://raw.githubusercontent.com/bcassin/fcp-transcript-tab/main/install.sh | bash -s uninstall
```

Your transcripts, speaker names and word corrections stay.

## Something not working?

**Try your AI assistant first.** If you use one that can read files on your Mac, such as Claude Code,
it can often find the problem in minutes. All the source code is here for it to read. Paste this in
and describe your problem at the end:

```
I'm having a problem with this Final Cut Pro plugin: https://github.com/bcassin/fcp-transcript-tab
Read the README, the manual, the source code and the open and closed issues.
Then check these logs on my Mac: /tmp/transcript-tab.log and ~/Library/Logs/SpliceKit/splicekit.log
Tell me what's wrong and how to fix it. Ask me before you change anything, and don't touch my Final Cut Pro libraries.
If it's a bug in the plugin itself, write a short report for the developer: the cause, the exact code change you suggest, and my Final Cut Pro, SpliceKit and plugin versions. Leave out client names and transcript text.
My problem:
```

**Still stuck, or found a bug?**
[Report a problem](https://github.com/bcassin/fcp-transcript-tab/issues/new?template=problem.yml) (needs a free GitHub
account) and include what your assistant found. If it worked out a fix, please send that too, either
pasted into the report or as a pull request. I'll test it and, if it works, build it into the next
version so everyone gets it.

No assistant? No problem. Please include:
- What you did, what you expected, and what happened instead.
- Your Final Cut Pro and SpliceKit versions.
- The log file if you can: in Finder, choose **Go › Go to Folder…** and paste
  `/tmp/transcript-tab.log`. macOS deletes it when you restart, so get it before you restart your
  Mac.

Reports are public, and the log can contain file names, speaker names and some words from your
transcripts, so look through it before you post it.

It takes a village :)

## Good to know

- **Transcribing writes to your library.** The Transcribe button saves Final Cut Pro's transcript
  into the library, just like Analyze and Fix does. Nothing is transcribed until you click it.
- **Speaker labels, names and word corrections** are saved outside the library, in
  `~/Library/Application Support/SpliceKit/transcript-tab-speakers.json`. Word corrections change
  only the transcript text, never your media.
- **Compound clips** show the speech inside them, trimmed and in order. **Multicam clips** show the
  words of the active audio angle. Deleting words cuts the compound or multicam clip on your
  timeline, not what is inside it.
- **Not yet tested:** projects that start at a timecode other than 00:00:00:00.
- **Synchronized clips** (camera + separate audio file): the audio file's transcript shows and lines up, in the browser and in projects. Retimed or rate-conformed clips (for example 25 fps media in a 24 fps project) place words correctly.
- **Speaker detection** works well on clean recordings; on real interviews it sometimes gives the
  interviewer's questions to the main speaker. Right-click a line to fix it.
- **Word timing** is good but not perfect: a short "um" or "ah" the speech model never wrote down
  can't show at all, and very quiet words at a cut can still be judged wrongly.
- **Find** matches inside words ("the" also finds "they").

## Credits

Built by Inner Parakeet with [Claude Code](https://claude.com/claude-code), on top of
[SpliceKit](https://github.com/elliotttate/SpliceKit) by Elliott Tate.

## License

MIT. See [LICENSE](LICENSE).
