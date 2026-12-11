# mkvplayer

A small native macOS `.mkv` player with subtitle support, written from scratch in Swift.

- **Demuxer** (`Sources/MKVDemuxer.swift`): own EBML/Matroska parser — mmap'd file, SeekHead, Info,
  Tracks, Cues (seeking), Clusters, SimpleBlock/BlockGroup, Xiph/EBML/fixed lacing, zlib and
  header-stripping content encodings.
- **Decoding/output** (`Sources/Playback.swift`): compressed packets are wrapped in `CMSampleBuffer`s
  and handed to the OS decoders (VideoToolbox HEVC/H.264/AV1, AudioToolbox AAC/AC-3/E-AC-3) via
  `AVSampleBufferDisplayLayer` + `AVSampleBufferAudioRenderer`, kept in sync by an
  `AVSampleBufferRenderSynchronizer`. Seeks are frame-accurate (decode from keyframe, hide earlier frames).
- **Subtitles** (`Sources/PGS.swift`, `Sources/Subtitles.swift`): Blu-ray PGS bitmap decoder
  (RLE + YCbCr palettes) and SRT/ASS/WebVTT text rendering, drawn as a layer over the video.
  Subtitle tracks are pre-scanned in the background at startup (~1 s for a 1.6 GB file).

## Build & run

Requires macOS 14+ and the Xcode Command Line Tools (`xcode-select --install`).

```sh
make run                                  # checks deps, installs git hooks, builds, plays shin-godzilla.mkv
make run FILE=/path/to/movie.mkv SUB=4    # another file / subtitle track (SUB=0 = off)
make info                                 # list tracks
make help                                 # all targets
```

Keys: `space` play/pause · `←/→` ±10 s (`shift` ±60 s) · `↑/↓` volume · `m` mute ·
`s` cycle subtitles · `f` / double-click fullscreen · `q` quit. The bottom bar (shown on mouse move)
has a seek slider and a subtitle track menu.

## Testing

```sh
make test               # decode + subtitle snapshot, then live play/seek check → must print AUTOTEST PASSED
make snapshot AT=120    # build/snapshot.png: frame at 2:00 with subtitles burned in
```

## Repository rules

Movie files are test inputs and are never committed: they are gitignored, and the pre-commit hook in
`.githooks/` (installed by `make setup` / `make run`) rejects media files and anything over 5 MB,
even when added with `git add -f`.
