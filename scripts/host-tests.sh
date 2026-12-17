#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cc -O2 -I Engine/include -o /tmp/cp-ogg-test Tests/ogg_test.c Engine/ogg_bridge.c Engine/stb_vorbis.c -lm
/tmp/cp-ogg-test
if command -v swiftc >/dev/null 2>&1; then
  swiftc -O -o /tmp/audifun-convert-test App/ConvertPlan.swift Tests/convert/main.swift
  /tmp/audifun-convert-test
  swiftc -O -o /tmp/audifun-zip-test App/ZipSafety.swift Tests/zip/main.swift
  /tmp/audifun-zip-test
  swiftc -O -o /tmp/audifun-midi-test App/MidiInfo.swift Tests/midi/main.swift
  /tmp/audifun-midi-test
else
  echo "swiftc not found, skipping convert-plan tests"
fi
