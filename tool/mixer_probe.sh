#!/usr/bin/env bash
# Builds and runs the hardware-free mixer probe (native/mixer_probe.cc) on this
# machine: two voices mixed, their echo 60 ms later and a near voice on top.
# Exit 0 when the echo falls by 15 dB or more and the near voice by less than
# 6 dB. Needs CMake and a C++20 compiler.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
build="${TMPDIR:-/tmp}/speaker_aec_probe"
cmake -S "$root/native" -B "$build" -DAEC_BUILD_PROBE=ON -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$build" --target mixer_probe --config Release -j 8 >/dev/null
if [ -x "$build/mixer_probe" ]; then "$build/mixer_probe"; else "$build/Release/mixer_probe.exe"; fi
