# mkvplayer

A small native macOS `.mkv` player with subtitle support, written from scratch in Swift.

- **Demuxer** (`Sources/MKVDemuxer.swift`): own EBML/Matroska parser — mmap'd file, SeekHead, Info,
  Tracks, Cues (seeking), Clusters, SimpleBlock/BlockGroup, Xiph/EBML/fixed lacing, zlib and
  header-stripping content encodings.
- **Decoding/output** (`Sources/Playback.swift`): video packets are decoded with VideoToolbox
  (HEVC/H.264/AV1), reordered by PTS and shown through `AVSampleBufferDisplayLayer`; audio packets go to
  AudioToolbox (AAC/AC-3/E-AC-3) via `AVSampleBufferAudioRenderer` with sample-accurate timestamps; both
  are kept in sync by an `AVSampleBufferRenderSynchronizer`. Seeks are frame-accurate (decode from
  keyframe, skip earlier frames).
- **Subtitles** (`Sources/PGS.swift`, `Sources/Subtitles.swift`): Blu-ray PGS bitmap decoder
  (RLE + YCbCr palettes) and SRT/ASS/WebVTT text rendering, drawn as a layer over the video.
  Subtitle tracks are pre-scanned in the background at startup, straight from the blocks the Cues index
  points at when it covers them (mkvmerge files: well under 1 s), otherwise by walking every cluster.

## Build & run

Requires macOS 14+ and the Xcode Command Line Tools (`xcode-select --install`).

```sh
make run ~/Movies/movie.mkv               # checks deps, installs git hooks, builds MKVPlayer.app, plays the movie
make run "My Movie (2016).mkv" SUB=4      # quote names with spaces; SUB picks a subtitle track (0 = off)
make info movie.mkv                       # list tracks
make help                                 # all targets
```

`make run` opens `build/MKVPlayer.app` and waits until you quit; the player's log goes to
`build/mkvplayer.log`.

## Using the player

Move the mouse to show the control bar (it fades out after 2.5 s of playback without movement):
elapsed / remaining time (click it to show the total) around a timeline you can click or drag to seek,
with a time preview while hovering; skip ±10 s and play/pause on the left; volume, subtitle track
menu and full screen on the right. Click the video to play/pause, double-click for full screen.
Subtitles move up while the bar is visible so it never covers them.

| Key | Action |
|---|---|
| `space` / `k` | play / pause |
| `←` `→` / `j` `l` | back / forward 10 s (`shift`+arrow: 1 min) |
| `↑` `↓` | volume ±10 % |
| `m` | mute |
| `0`–`9` | jump to 0 %–90 % |
| `home` / `end` | start / end |
| `s` / `c` | next subtitle track (incl. off) |
| `f` / `⌃⌘F` | full screen (`esc` leaves it) |
| `q` / `⌘Q` | quit |

The same actions are in the Playback, Subtitles and View menus.

## Testing

```sh
make test movie.mkv              # snapshot + live checks (clock, seek, hotkeys, timeline click, full screen) → AUTOTEST PASSED
make snapshot movie.mkv AT=120   # build/snapshot.png: frame at 2:00 with subtitles burned in
```

## Repository rules

Movie files are test inputs and are never committed: they are gitignored, and the pre-commit hook in
`.githooks/` (installed by `make setup` / `make run`) rejects media files and anything over 5 MB,
even when added with `git add -f`.
