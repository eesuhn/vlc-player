# CLAUDE.md

Native macOS `.mkv` player with subtitle support, written from scratch in Swift (AppKit, no Xcode
project, no third-party dependencies). Do **not** pull in VLC, libVLC, ffmpeg/libav*, mpv or similar
player libraries — the demuxer, A/V sync and subtitle rendering are meant to be our own code.
Decoding itself is delegated to the OS (VideoToolbox / AudioToolbox via AVFoundation sample-buffer renderers).

## Build & run

```sh
./build.sh                                   # -> build/mkvplayer (swiftc -O, Swift 5 mode)
./build/mkvplayer shin-godzilla.mkv          # GUI player
./build/mkvplayer FILE --info                # list tracks / cue count
./build/mkvplayer FILE --sub N               # start on subtitle track N (MKV track number), 0 = off
```

- `build.sh` compiles every file in `Sources/` with `-module-cache-path build/ModuleCache`; the default
  module cache under `/var/folders` is not writable from the Claude Code sandbox.
- Treat deprecation warnings (e.g. `AVSampleBufferDisplayLayer.enqueue/status`) as a signal to use
  `videoLayer.sampleBufferRenderer` instead. Builds must have zero errors; check with
  `./build.sh 2>&1 | grep error:`.

## Verifying changes

There is no unit-test target; verify with the built-in self-test modes against a real file:

```sh
./build/mkvplayer shin-godzilla.mkv --snapshot 39 out.png          # decode 1 frame + burn in subs
./build/mkvplayer shin-godzilla.mkv --snapshot 39 out.png --sub 4  # same, SRT track
./build/mkvplayer shin-godzilla.mkv --autotest out.png             # GUI: play 3s, seek to 20:00, check clock, save displayed frame
```

`--autotest` must print `AUTOTEST PASSED`. Open the PNGs to check the picture and subtitle placement.

**Sandbox gotcha:** inside the Claude Code sandbox, VideoToolbox fails with `-12911`
(`kVTVideoDecoderMalfunctionErr`) because hardware-decoder access is blocked, and the GUI cannot
open windows. Run `--snapshot`, `--autotest` and the player with the sandbox disabled; `--info` and
`./build.sh` work inside it.

Test file: `shin-godzilla.mkv` (gitignored) — HEVC Main10 1920x804, AAC-LC stereo (track 2),
PGS subtitles zlib-compressed (track 3, default), SRT (track 4). Good subtitle timestamps: 0:27
("Shin Godzilla"), 0:39 (top caption + bottom line), 20:03.

## Architecture (`Sources/`)

| File | Responsibility |
|---|---|
| `MKVDemuxer.swift` | `MKVFile` (mmap + EBML parsing of SeekHead/Info/Tracks/Cues) and `MKVReader` (independent cursor over clusters → `MKVPacket`; lacing; zlib / header-stripping content encoding; cue-based `seek`). |
| `PGS.swift` | `PGSParser` (PCS/PDS/ODS/END segment state machine → `PGSDisplay`) and `PGSObject.makeImage()` (RLE + BT.709 YCbCr palette → `CGImage`, decoded lazily on display). |
| `Subtitles.swift` | `SubtitleTrack` (cue storage + binary-search `active(at:)`), `SubtitleScanner` (background pre-scan of all subtitle blocks), `SubtitleRenderer` (text/PGS → positioned `SubtitleSprite`s). |
| `Playback.swift` | Format descriptions (hvcC/avcC/av1C atoms, AAC ES_Descriptor cookie), `CMSampleBuffer` builders, `PlaybackEngine` (feeds `AVSampleBufferDisplayLayer` + `AVSampleBufferAudioRenderer` under one `AVSampleBufferRenderSynchronizer`). |
| `PlayerUI.swift` | `PlayerView` (layers, controls bar, keyboard, 30 Hz tick for time/subtitles) and `AppDelegate` (window, subtitle scan thread). |
| `main.swift` | CLI parsing, `--info`, `--snapshot` (direct `VTDecompressionSession`), `--autotest`, app launch. |

Conventions and invariants:

- **Timestamps are `Int64` nanoseconds** everywhere internally (`cmTime(_:)` converts, timescale 1e9).
  Matroska block times are PTS; video samples are enqueued in decode order with an invalid DTS.
- **Threading:** all demuxing/enqueueing in `PlaybackEngine` happens on its private serial `queue`;
  both renderers' `requestMediaDataWhenReady` callbacks call `feedAll()`, which feeds *both* streams so
  neither stalls on the other's backlog (capped at 1500 packets). UI and `SubtitleTrack` mutation are
  main-thread only; the scanner hands batches to main via `DispatchQueue.main.async`.
- **Seeking** goes to the cue at/before the target, marks frames before the target
  `kCMSampleAttachmentKey_DoNotDisplay`, drops earlier audio, then restarts data requests.
- **PGS geometry:** the PGS canvas (often 1920x1080) is mapped onto the video by width, vertically
  centred, then clamped into the view — needed for cropped encodes (1920x804).
- One `MKVFile` (mmap) is shared; create a separate `MKVReader` per consumer instead of sharing cursors.
- Match the existing style: small focused types, `// MARK:` sections, comments only where the
  format/API behaviour isn't obvious.

Supported: video HEVC / H.264 / AV1; audio AAC / AC-3 / E-AC-3; subtitles PGS, SRT, ASS/SSA (text only,
styling stripped), WebVTT. Unsupported audio → video plays silently.

## Git

Commits follow [Conventional Commits](https://www.conventionalcommits.org/):
`<type>(<scope>): <imperative summary>` — types `feat`, `fix`, `perf`, `refactor`, `docs`, `test`,
`build`, `chore`; scopes match the areas above: `demux`, `pgs`, `subtitles`, `playback`, `ui`, `cli`.
Keep the summary ≤ 72 chars, explain *why* in the body when it isn't obvious, one logical change per
commit. Never commit media files or `build/`.
