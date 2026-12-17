# AudiFun

Charlie's own small iOS audio player and batch converter, built because
Kymatica's AudioShare can't be modified. VoiceOver-first, ship-empty:
no music, MIDI or soundfonts are bundled — Charlie imports his own files.

## Features (v0.5.3)

- Plays WAV, MP3, M4A/AAC, FLAC, AIFF (AVAudioPlayer)
- Plays OGG Vorbis (stb_vorbis decoder, public domain / MIT)
- Plays MIDI (.mid) through Charlie's own imported SF2 soundfont
  (AVAudioSequencer + one AVAudioUnitSampler per used MIDI channel,
  routed by channel with each channel's first program; percussion on
  channel 10. The loaded soundfont is remembered across launches and
  auto-discovered in the library if copied in via Files. MIDI start,
  missing-soundfont and load failures are announced to VoiceOver, and
  Settings has Find soundfont and Play test tone buttons. Preview and
  Play announce "Previewing/Loading MIDI …, loading soundfont" before
  instruments load, and loaded instruments are cached between previews
  so a large bank is not reloaded on every tap.)
- Large folders list lazily in pages of 200 with a Show more button;
  no per-file metadata is read for listing.
- Batch converter: choose multiple files or a whole folder (scanned
  recursively), convert in one go with VoiceOver progress announcements
- Library folders created on first launch: Music, MIDI, Soundfonts,
  Sounds, Converted, Imports (also visible in Files → On My iPhone → AudiFun)
- Import files/folders from Files, iCloud Drive, Dropbox or any other
  Files provider through the document picker (see docs/DROPBOX.md —
  no separate AudiFun Dropbox login; native OAuth would need Charlie's
  own Dropbox app key and is designed but not built)
- Zip archive decompression: import or tap a .zip and it extracts into
  Imports/<archive name>/, preserving folders. Safe by design: path
  traversal, absolute paths, symlinks, encrypted entries and zip bombs
  are refused/skipped and announced; existing files are never
  overwritten. Stored + deflated entries, ZIP64, CRC-32 verified,
  using Apple's Compression framework (no third-party code).
  Not supported: .rar/.7z, encrypted zips, bzip2/lzma entries.
- AudioShare-style preview buttons: every audio/OGG/MIDI row has a
  labelled "Preview <filename>" button — tap plays a snippet (whole
  file if short), tap again stops. Settings → "Auto-preview next"
  automatically previews the next file in the folder when one finishes.
  Importing an SF2 loads it straight away for MIDI playback.
- File previews: every file has VoiceOver actions — Preview snippet,
  File details (kind, size, modified date, duration, sample
  rate/channels where readable), and Quick Look preview.
  Nested folders from imports/extractions browse recursively.
- Share / Open-in for .mid, .ogg, .sf2, .zip and audio
- Labelled controls: Play/Pause, Stop, Loop, Seek, Volume, Speed
- Background audio

## Batch converter — honest format support

Inputs: WAV, MP3, M4A/AAC, FLAC, AIFF, CAF (AVFoundation), OGG Vorbis
(stb_vorbis decode), MIDI (offline-rendered through your loaded SF2,
with a 2-second decay tail).

Outputs:

- **WAV** — PCM 16-bit, any input
- **M4A** — AAC at 64/128/192/256 kbps, any input

Options: sample rate (original / 22050 / 44100 / 48000 Hz), bitrate
(M4A), skip files already converted (on by default; off = overwrite).
Output keeps the original file names and lands in the Converted folder.
Name collisions inside one batch get " (2)", " (3)", … Progress and a
final converted/skipped/failed summary are announced to VoiceOver;
conversion can be cancelled.

Not supported as output, honestly: MP3 (Apple ships no MP3 encoder;
LAME is LGPL and not bundled), FLAC (encoding via AVAudioFile is not
reliable), OGG (stb_vorbis is decode-only; encoding would need
libvorbis — a possible future addition, BSD-licensed). FLAC and MP3
files convert *from* fine.

## Use

1. Import your SF2 (goes to Soundfonts), tap it once to load it.
2. Import MIDI files (go to MIDI), tap to play through the soundfont.
3. Import OGG/audio (go to Music), tap to play.
4. Batch converter section: pick format/options, then "Choose files to
   convert" or "Choose folder to convert".
5. Import section: "Import files and folders from Files, iCloud or
   Dropbox" (or "Import a folder" — same picker). Picking a folder:
   in the picker tap the More button (three dots), choose Select, tap
   the circle beside the folder (and any files), then Open. Tapping a
   folder itself just opens it to look inside. Folders copy into
   Imports recursively; zips extract into Imports automatically.
6. Any file: VoiceOver actions (swipe up/down) for Preview snippet,
   File details and Quick Look preview.

## Install

Unsigned IPA from GitHub Actions (artifact `AudiFun-ipa`), install
with AltStore. No app extension, so it is a good LiveContainer guest
candidate and need not spend a sideload slot permanently.

## Honest limits

- SF2 only (not SF3); first program change per channel sets the preset.
- OGG decoded whole-file into memory; very long files use RAM.
- Speed control affects audio/MIDI; OGG speed is not yet applied.
- Not yet compiled on iOS — first CI build is the real test.

## Importing folders (0.4.2)

- **Import a whole folder**: go into the folder in the picker, tap **Open**. No Select button needed.
- **Import files and folders**: tapping one file imports just it; if Select circles appear, tick several then Open. (In LiveContainer the picker's Select mode may not appear — that is an iOS/LiveContainer picker limit, not your mistake.)
- **Import everything beside a chosen file**: pick one file; AudiFun tries its neighbours and honestly says if iOS blocked it.
- **Zip fallback (always works)**: in Files, long-press folder → Compress → Share/Open-in to AudiFun, or import the zip. It extracts into Imports.

## Import progress and diagnostics (0.5.0)
- Imports run in the background with a progress bar, percent, files
  done/total, current file, spoken VoiceOver updates every 10 percent,
  and a **Cancel import** button. The app stays usable while importing.
- One bad file no longer kills the whole import: problems are counted,
  announced with the first reason, and written to the import log.
- Zips extract streaming (never loaded whole into memory), up to
  50,000 entries; iCloud placeholders are downloaded first, with a
  spoken note; free space is checked before starting.
- **Copy import diagnostics** copies version, free space, library
  contents and the log to paste to Charlotte if an import fails. The
  log also lives in the library as `import-log.txt`.

## Files app visibility (0.5.1)

- `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` are
  both true (they already were; 0.5.1 adds CI guards proving they ship
  in the packaged Info.plist, plus foreground rescanning).
- AudiFun's library is its Documents folder, seeded with Music, MIDI,
  Soundfonts, Sounds, Converted, Imports and a marker file
  `AUDIFUN - copy files and folders here.txt`.
- **Real install (AltStore):** Files → On My iPhone → AudiFun, like
  AudioShare. Copy files or whole folders in, return to AudiFun; it
  rescans on foreground, announces new items, and extracts copied
  zips into Imports with spoken progress. "Check for files copied in
  Files" rescans on demand; "Copy AudiFun Documents path" copies the
  exact path.
- **LiveContainer guest:** iOS only gives Files entries to real
  installs, so there is no AudiFun entry. The same Documents folder is
  at Files → On My iPhone → LiveContainer → Data → Application →
  <UUID> → Documents (find the right UUID by the marker file inside
  Documents). Copying in there works exactly the same once AudiFun
  rescans. The alternative is a real AltStore install, which spends
  one of the three sideload slots while active.
