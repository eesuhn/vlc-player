# CLAUDE.md

Native macOS `.mkv` player with subtitle support, written from scratch in Swift (AppKit, no Xcode
project, no third-party dependencies). Do **not** pull in VLC, libVLC, ffmpeg/libav*, mpv or similar
player libraries — the demuxer, A/V sync and subtitle rendering are meant to be our own code.
Decoding itself is delegated to the OS (video: our own `VTDecompressionSession`; audio: AudioToolbox via
`AVSampleBufferAudioRenderer`).

## Build & run

The `Makefile` is the single entry point (`make help` lists targets):

```sh
make setup                                   # check toolchain (scripts/check-deps.sh) + install git hooks
make build                                   # -> build/vlc-player + build/vlc-player.app (swiftc -O, Swift 5), incremental
make run [SUB=N]                             # setup + build + terminal movie picker + `open` the app; SUB = MKV track number, 0 = off
make info movie.mkv                          # list tracks / cue count
```

- Movies live in `movies/` (gitignored, along with its `.history.json`). `make run` takes no movie: it
  runs `build/vlc-player --pick movies --state movies/.history.json`, an arrow-key menu drawn on
  `/dev/tty` that prints the chosen absolute path and start seconds on stdout (nothing if cancelled).
- `info/snapshot/test` take the movie as a **positional argument** with **no default** (user preference):
  everything after the first of those goals is the path (rejoined with single spaces) and becomes a
  silent phony goal; `FILE=` still works as an alternative (not both). A name that isn't found is looked
  up in `movies/`, so `make test shin-godzilla.mkv` works. Without a movie they fail fast with a usage message.
- `make run` launches the bundle through LaunchServices (`open -W -n … --args <path> --start S --state F`)
  so the window gets focus; stdout/stderr go to `build/vlc-player.log`. The bare binary can still be
  invoked directly: `build/vlc-player FILE [--sub N|--start SEC|--state FILE|--info|--snapshot|--autotest]`.
- **Watch history** (`--state`): `AppDelegate` saves position + subtitle track number (0 = off) every 5 s,
  on subtitle change and on quit; the last 5 % counts as finished (no resume). Launch subtitle priority:
  `--sub` > saved > default track. Without `--state` nothing is read or written.
- The build pins `-target <arch>-apple-macos14.0` (`MACOS_MIN`). Without it swiftc stamps the host SDK
  version as the minimum OS and LaunchServices refuses the app (`-10825`). Keep `MACOS_MIN`,
  `LSMinimumSystemVersion` in `Resources/Info.plist` and `scripts/check-deps.sh` in sync; newer APIs
  need `if #available`.
- The toolchain check runs once and is cached in `build/.deps-ok`; `make deps`/`make setup` force a
  re-check, editing `scripts/check-deps.sh` or `make clean` invalidates it. The hook step is silent
  unless it installs something. Keep routine targets (`run`, `build`, …) quiet: prefix recipe lines with
  `$(Q)` (not `@`) so `make … V=1` can echo them; a rebuild prints only `Building vlc-player…` plus
  compiler diagnostics, and an up-to-date build prints nothing.
- Adding, deleting or renaming a file in `Sources/` forces a rebuild: the file list is recorded in
  `build/.sources`, and when it differs the old binary is removed (mtime checks alone miss deletions).
- `make build` compiles every file in `Sources/` with `-module-cache-path build/ModuleCache`; the
  default module cache under `/var/folders` is not writable from the Claude Code sandbox.
- GNU Make on macOS is 3.81: no `.ONESHELL`, `!=`, or other 3.82+ features in the Makefile.
- Treat deprecation warnings (e.g. `AVSampleBufferDisplayLayer.enqueue/status`) as a signal to use
  `videoLayer.sampleBufferRenderer` instead. Builds must have zero errors; check with
  `make build 2>&1 | grep error:`.

## Verifying changes

There is no unit-test target; verify with the built-in self-test modes against a real file:

```sh
make test shin-godzilla.mkv               # --snapshot at 0:39 + --autotest (--start, clock, seek, → key, space, timeline click, ←/→ bursts, full screen, history save)
make test shin-godzilla.mkv SUB=4         # same with the SRT track
make snapshot shin-godzilla.mkv AT=1203   # build/snapshot.png at an arbitrary time
```

`make test` must end with `AUTOTEST PASSED` (every `check:` line `ok`). Open `build/test-*.png` to check
the picture and subtitle placement; `build/test-autotest-ui.png` captures the whole window (control
bar, subtitles over the frame), so look at it after any UI change. New UI behaviour should get a
step in the `--autotest` sequence in `main.swift`, driven by `NSApp.postEvent` (real event path).

**Sandbox gotcha:** inside the Claude Code sandbox, VideoToolbox fails with `-12911`
(`kVTVideoDecoderMalfunctionErr`) because hardware-decoder access is blocked, and the GUI cannot
open windows. Run `make test`, `make snapshot` and `make run` with the sandbox disabled; `make build` and
`make info` work inside it. Git writes to `.git/` also need the sandbox disabled. The picker needs a
terminal: drive it from a Python `pty.fork()` harness with the sandbox disabled (`openpty` is blocked
inside it, and `script` with piped input hangs).

Test file: `movies/shin-godzilla.mkv` (gitignored) — HEVC Main10 1920x804, AAC-LC stereo (track 2),
PGS subtitles zlib-compressed (track 3, default), SRT (track 4). Good subtitle timestamps: 0:27
("Shin Godzilla"), 0:39 (top caption + bottom line), 20:03.

## Architecture (`Sources/`)

| File | Responsibility |
|---|---|
| `MKVDemuxer.swift` | `MKVFile` (mmap + EBML parsing of SeekHead/Info/Tracks/Cues) and `MKVReader` (independent cursor over clusters → `MKVPacket`; lacing; zlib / header-stripping content encoding; cue-based `seek`; `F_RDADVISE` read-ahead keeps ~10 s of media paged in ahead of sequential readers). |
| `PGS.swift` | `PGSParser` (PCS/PDS/ODS/END segment state machine → `PGSDisplay`) and `PGSObject.makeImage()` (RLE + BT.709 YCbCr palette → `CGImage`, decoded lazily on display). |
| `Subtitles.swift` | `SubtitleTrack` (cue storage + binary-search `active(at:)`), `SubtitleScanner` (background pre-scan of all subtitle blocks: reads indexed blocks via `CueRelativePosition`, walks clusters only for unindexed tracks), `SubtitleRenderer` (text/PGS → positioned `SubtitleSprite`s). |
| `Playback.swift` | Format descriptions (hvcC/avcC/av1C atoms, AAC ES_Descriptor cookie), `CMSampleBuffer` builders, `PlaybackEngine` (decodes video with VideoToolbox + a PTS reorder buffer and feeds the frames to `AVSampleBufferDisplayLayer`, compressed audio to `AVSampleBufferAudioRenderer`, under one `AVSampleBufferRenderSynchronizer`). |
| `PlayerView.swift` | `PlayerView`: video layer, subtitle host view (lifted above the bar), player actions + `handleKey`, click/double-click, control fade, 30 Hz `tick()`. |
| `ControlBar.swift` | `ControlBar` HUD (time labels, timeline, transport, volume, subtitle menu, full screen) and `HUDButton`; `subtitleMenuItems` shared with the menu bar. |
| `TimelineView.swift` | Custom seek bar: click to jump, drag to scrub, hover preview; seeks once on mouse-up. |
| `FeedbackView.swift` | Centre badge (SF Symbol + label) confirming actions, fades out, click-through. |
| `AppDelegate.swift` | Window setup, window-level key monitor, Playback/Subtitles/View menus, subtitle scan thread, watch-history saves. |
| `WatchHistory.swift` | `WatchHistory`: per-movie position + subtitle choice in one JSON file keyed by file name (atomic read-modify-write). |
| `Picker.swift` | `--pick`: raw-mode `/dev/tty` menu (termios `VTIME` timeouts; macOS `poll()` doesn't work on ttys). |
| `Util.swift` | `formatTime`, `log`. |
| `main.swift` | CLI parsing, `--pick`, `--info`, `--snapshot` (direct `VTDecompressionSession`), `--autotest`, app launch. |

Conventions and invariants:

- **Timestamps are `Int64` nanoseconds** everywhere internally (`cmTime(_:)` converts, timescale 1e9).
  Matroska block times are PTS; video is decoded in file (decode) order with an invalid DTS, then
  reordered by PTS before it reaches the renderer.
- **Video is decoded by us, not the display layer:** letting `AVSampleBufferDisplayLayer` decode
  compressed HEVC dropped 1–5 frames/s (worse in full screen) while the feed was seconds ahead; enqueueing
  decoded frames drops none. VideoToolbox outputs in decode order even with temporal processing, hence
  the reorder buffer (`reorderDepth` grows if a frame ever arrives too late). The renderer only accepts
  ~0.2 s of decoded frames, so the feed queue must never block for long.
- **Audio PTS are counted in samples** from the first packet after a start/seek, not taken from the
  container: Matroska rounds block times to the TimecodeScale (often 1 ms, vs 21.33 ms AAC frames) and the
  audio renderer turns every sub-ms gap/overlap into a click. Resync only when off by > half a frame.
- **Threading:** all demuxing/enqueueing in `PlaybackEngine` happens on its private serial `queue`;
  both renderers' `requestMediaDataWhenReady` callbacks call `feedAll()`, which feeds *both* streams so
  neither stalls on the other's backlog (capped at 1500 packets). After `start()`, the synchronizer's rate
  is only set from `queue` (seek, play/pause), so back-to-back seeks can't interleave with a flush and
  stall the clock; `currentTime` reports the pending seek target until it lands. UI and `SubtitleTrack` mutation are
  main-thread only; the scanner hands batches to main via `DispatchQueue.main.async`.
- **Seeking** goes to the cue at/before the target, decodes but doesn't enqueue frames before the
  target, drops earlier audio, then restarts data requests.
- **PGS geometry:** the PGS canvas (often 1920x1080) is mapped onto the video by width, vertically
  centred, then clamped into the view — needed for cropped encodes (1920x804).
- One `MKVFile` (mmap) is shared; create a separate `MKVReader` per consumer instead of sharing cursors.
- **Keyboard:** hotkeys go through the `NSEvent` local monitor in `AppDelegate` → `PlayerView.handleKey`,
  never `keyDown`, so they work whatever has focus. Every control must refuse first responder
  (`HUDButton` does; set `refusesFirstResponder` on anything else) or it will swallow space/arrows.
  Add a new shortcut in `handleKey` and, if user-facing, in the menus and the README table.
- **Mouse:** controls accept the first click (`acceptsFirstMouse`); the video area does not, so
  activating the window never toggles playback. Non-interactive overlays override `hitTest` → nil.
- **Overlays stack as subviews** (video layer < subtitle view < control bar < preview bubble < feedback);
  don't add raw sublayers next to subview layers, their order isn't guaranteed.
- Match the existing style: small focused types, `// MARK:` sections, comments only where the
  format/API behaviour isn't obvious.

Supported: video HEVC / H.264 / AV1; audio AAC / AC-3 / E-AC-3; subtitles PGS, SRT, ASS/SSA (text only,
styling stripped), WebVTT. Unsupported audio → video plays silently.

## Git

Commits follow [Conventional Commits](https://www.conventionalcommits.org/):
`<type>(<scope>): <imperative summary>` — types `feat`, `fix`, `perf`, `refactor`, `docs`, `test`,
`build`, `chore`; scopes match the areas above: `demux`, `pgs`, `subtitles`, `playback`, `ui`, `cli`.
Keep the summary ≤ 72 chars, explain *why* in the body when it isn't obvious, one logical change per
commit. Never commit media files or `build/`: they are gitignored and `.githooks/pre-commit`
(installed via `core.hooksPath` by `make setup`) rejects media extensions and files > 5 MB.
Never bypass it with `--no-verify`.
