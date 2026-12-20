# AEC3 (vendored)

WebRTC's Acoustic Echo Canceller 3, from
[Enaium/webrtc-aec3](https://github.com/Enaium/webrtc-aec3), a standalone
extraction of the module, at revision
`2cec2f52e26646f93bd2d5498bbabf59cba18da9`.

- `src/`: the extraction's sources, modified as below.
- `LICENSE`: the extraction's license (BSD-3-Clause, the WebRTC project
  authors).
- `PATENTS`: WebRTC's additional IP rights grant, which applies to the WebRTC
  code in `src/`.
- `LICENSE.jsoncpp`: the license of jsoncpp (`src/base/jsoncpp`, public domain
  or MIT).
- The Ooura FFT (`src/common_audio/third_party/ooura`) carries its own notice
  in its source files.

## Modifications

`tool/prepare_aec3.py` produces `src/` and `LICENSE` from the pinned revision
(checked by sha256). It changes only this:

- The C++ namespaces `webrtc`, `rtc` and `absl` are renamed to
  `lab_aec_webrtc`, `lab_aec_rtc` and `lab_aec_absl`, so this copy does not
  clash with another WebRTC linked into the same app.
- `audio_processing/audio_buffer.cc` includes `<array>`.
- `audio_processing/aec3/matched_filter_avx2.cc` stores vector registers to
  arrays instead of subscripting them (MSVC).
- Each architecture-specific file (`*_avx2.cc`, `*_sse2.cc`, `*_sse.cc`,
  `*_neon.cc`) is wrapped in `#if` on its architecture, and the AVX2 files ask
  clang for AVX2 and FMA by `#pragma clang attribute`, so one source list
  builds for arm64 and x86_64 alike.

Nothing else is changed. Re-running the script must give no diff.
