# vlc-player

A small native macOS `.mkv` player with subtitle support, written from scratch in Swift (AppKit, no
third-party libraries). The Matroska demuxer, A/V sync and subtitle rendering are our own code; decoding
is left to VideoToolbox and AudioToolbox.

Supports HEVC / H.264 / AV1 video, AAC / AC-3 / E-AC-3 audio, and PGS, SRT, ASS/SSA and WebVTT subtitles.

## Setup & build

Requires macOS 14+ and the Xcode Command Line Tools (`xcode-select --install`).

```sh
make setup        # check the toolchain and install git hooks
make build        # build build/vlc-player + build/vlc-player.app
make run [SUB=N]  # choose a movie from movies/ and play it; SUB = subtitle track number, 0 = off
```

Put your `.mkv` files in `movies/` (gitignored). `make run` lists them in an arrow-key menu with their
length and where you stopped, and offers to resume or start over. The player remembers the position and
subtitle track per movie in `movies/.history.json`. `make run` waits until you quit; the log goes to
`build/vlc-player.log`.

**Inspecting a file**

```sh
make info movie.mkv              # list tracks
make snapshot movie.mkv AT=120   # frame at 2:00 with subtitles → build/snapshot.png
```

These take a path or the name of a file in `movies/`; quote names with spaces.

**Testing**

```sh
make test movie.mkv [SUB=N]   # snapshot + live checks (clock, seek, hotkeys, UI, resume) → AUTOTEST PASSED
```

**Maintenance**

```sh
make deps    # re-check the toolchain
make hooks   # install the git hooks only
make clean   # remove build output
make help    # list all targets
```

Add `V=1` to any target to echo the commands it runs.

| Key | Action |
|---|---|
| `space` / `k` | play / pause |
| `←` `→` / `j` `l` | back / forward 10 s (`shift`+arrow: 1 min) |
| `↑` `↓` / `m` | volume ±10 % / mute |
| `s` / `c` | next subtitle track (incl. off) |
| `f` / `⌃⌘F` | full screen (`esc` leaves it) |
| `q` / `⌘Q` | quit |

Movie files are never committed: they are gitignored, and the pre-commit hook rejects media files and
anything over 5 MB.

## Architecture

```
MKVFile (mmap) ─┬─ MKVReader ── PlaybackEngine ─┬─ VTDecompressionSession → reorder by PTS → AVSampleBufferDisplayLayer
                │                               └─ AVSampleBufferAudioRenderer (AudioToolbox)
                │                                   both under one AVSampleBufferRenderSynchronizer
                └─ MKVReader ── SubtitleScanner → SubtitleTrack → SubtitleRenderer → overlay view
```

| File | Role |
|---|---|
| `MKVDemuxer.swift` | EBML/Matroska parser: SeekHead, Info, Tracks, Cues, Clusters, lacing, zlib / header-stripping; cue-based seek; read-ahead. |
| `Playback.swift` | Codec format descriptions, `CMSampleBuffer` builders, `PlaybackEngine` (decode, A/V feed, seek). |
| `PGS.swift` | Blu-ray PGS bitmap subtitles (RLE + YCbCr palette → `CGImage`). |
| `Subtitles.swift` | Cue storage and lookup, background pre-scan of subtitle blocks, text/PGS sprite layout. |
| `PlayerView.swift`, `ControlBar.swift`, `TimelineView.swift`, `FeedbackView.swift` | Video view, HUD control bar, seek bar, action badge. |
| `AppDelegate.swift` | Window, menus, key monitor, saving the watch history. |
| `WatchHistory.swift` | Per-movie resume position and subtitle choice (JSON file). |
| `Picker.swift` | Terminal movie menu for `make run` (raw `/dev/tty`). |
| `main.swift` | CLI (`--pick`, `--info`, `--snapshot`, `--autotest`) and app launch. |

Key design points:

- Timestamps are `Int64` nanoseconds throughout.
- Video is decoded by us (not the display layer) and reordered by PTS before display — avoids dropped
  frames.
- Audio timestamps are counted in samples from the last start/seek, not taken from the container's
  rounded block times — avoids clicks.
- Seeks jump to the cue at/before the target, decode but skip earlier frames, so they are frame-accurate.
- Subtitle tracks are pre-scanned in the background, reading only the blocks the Cues index points at when
  it covers them.
