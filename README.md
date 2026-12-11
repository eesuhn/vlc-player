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

```sh
./build.sh
./build/mkvplayer shin-godzilla.mkv            # default subtitle track (PGS here)
./build/mkvplayer shin-godzilla.mkv --sub 4    # start with the SRT track; --sub 0 = off
./build/mkvplayer shin-godzilla.mkv --info     # list tracks
```

Keys: `space` play/pause · `←/→` ±10 s (`shift` ±60 s) · `↑/↓` volume · `m` mute ·
`s` cycle subtitles · `f` / double-click fullscreen · `q` quit. The bottom bar (shown on mouse move)
has a seek slider and a subtitle track menu.

Testing helpers: `--snapshot SEC out.png` decodes one frame and burns in subtitles;
`--autotest out.png` plays, seeks, checks the A/V clock and saves the displayed frame.
