#!/bin/bash
# Ship-empty: no soundfonts, MIDI, or audio files may be bundled.
set -euo pipefail
ROOT="${1:-.}"
found=$(find "$ROOT" -type f \( -iname '*.sf2' -o -iname '*.dls' -o -iname '*.mid' -o -iname '*.midi' -o -iname '*.ogg' -o -iname '*.mp3' -o -iname '*.wav' -o -iname '*.flac' \) -not -path '*/.git/*' | head -20)
if [ -n "$found" ]; then
  echo "SHIP-EMPTY VIOLATION:"; echo "$found"; exit 1
fi
echo "ship-empty guard clean"
