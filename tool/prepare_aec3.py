#!/usr/bin/env python3
"""Regenerates the vendored AEC3 sources from the pinned upstream revision.

The package ships one prepared copy of AEC3 (Enaium/webrtc-aec3, a standalone
extraction of WebRTC's Acoustic Echo Canceller 3, BSD-3-Clause) in
darwin/speaker_aec/Sources/SpeakerCore/third_party/webrtc-aec3. Every platform
builds that copy: Swift Package Manager and CocoaPods directly, Android and
Windows through native/CMakeLists.txt. Users of the package never run this
script; it exists so the committed sources can be checked against upstream and
regenerated when the pinned revision changes.

What it does (see README.md next to the sources):
  - downloads the pinned revision and checks its sha256,
  - takes src/ and LICENSE (not the tests or the build files),
  - renames the C++ namespaces webrtc, rtc and absl to lab_aec_* so they do not
    clash with another WebRTC linked into the same app,
  - adds a missing #include <array> and two MSVC fixes,
  - guards each architecture-specific file by its architecture, so one source
    list builds for arm64 and x86_64 (universal macOS, the x86_64 iOS
    simulator) without per-file build settings.

Run from anywhere: python3 tool/prepare_aec3.py
The result must not differ from what is committed unless REVISION changed.
"""
import hashlib
import io
import pathlib
import re
import shutil
import tarfile
import tempfile
import urllib.request

REVISION = '2cec2f52e26646f93bd2d5498bbabf59cba18da9'
SHA256 = '3bc3423e71b7280cf96d87b2e429444ed3fee364b94648ce9875ee95b8f485f8'
ROOT = pathlib.Path(__file__).resolve().parents[1]
VENDOR = ROOT / 'darwin/speaker_aec/Sources/SpeakerCore/third_party/webrtc-aec3'

X86 = 'defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)'
ARM64 = 'defined(__aarch64__) || defined(_M_ARM64) || defined(__ARM_NEON)'


def read(p):
    with open(p, encoding='utf-8', newline='') as f:
        return f.read()


def write(p, s):
    with open(p, 'w', encoding='utf-8', newline='') as f:
        f.write(s)


def fetch():
    url = f'https://codeload.github.com/Enaium/webrtc-aec3/tar.gz/{REVISION}'
    with urllib.request.urlopen(url) as response:
        archive = response.read()
    got = hashlib.sha256(archive).hexdigest()
    if got != SHA256:
        raise SystemExit(f'sha256 mismatch: expected {SHA256}, got {got}')
    return archive


def extract(archive, out):
    with tarfile.open(fileobj=io.BytesIO(archive), mode='r:gz') as tf:
        for member in tf.getmembers():
            parts = member.name.split('/', 1)
            if len(parts) < 2 or not (parts[1] == 'LICENSE' or parts[1].startswith('src/')):
                continue
            if not member.isfile():
                continue
            name = parts[1]
            if name.startswith('/') or '..' in name.split('/'):
                continue
            target = out / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(tf.extractfile(member).read())


def rename_namespaces(src):
    for p in src.rglob('*'):
        if p.is_file() and p.suffix in ('.h', '.cc', '.cpp', '.c'):
            s = read(p)
            for name in ('webrtc', 'rtc', 'absl'):
                s = re.sub(r'\b' + name + r'(?=\s*::)', 'lab_aec_' + name, s)
                s = re.sub(r'\b(namespace\s+|using\s+namespace\s+)' + name + r'\b', r'\1lab_aec_' + name, s)
            write(p, s)


def fix_sources(src):
    array_source = src / 'audio_processing/audio_buffer.cc'
    text = read(array_source)
    if '#include <array>' not in text:
        write(array_source, text.replace('#include <cstdint>', '#include <cstdint>\n#include <array>', 1))
    # MSVC: __m256 and __m128 are not subscriptable there.
    matched = src / 'audio_processing/aec3/matched_filter_avx2.cc'
    text = read(matched)
    old = ('      s_acum += s_inst_hadd_256[0];\n      e_128[0] = s_acum - y[i];\n'
           '      s_acum += s_inst_hadd_256[4];\n      e_128[1] = s_acum - y[i];\n'
           '      s_acum += s_inst_hadd_256[1];\n      e_128[2] = s_acum - y[i];\n'
           '      s_acum += s_inst_hadd_256[5];\n      e_128[3] = s_acum - y[i];')
    new = ('      float partial_sums[8], errors[4];\n      _mm256_storeu_ps(partial_sums, s_inst_hadd_256);\n'
           '      s_acum += partial_sums[0];\n      errors[0] = s_acum - y[i];\n'
           '      s_acum += partial_sums[4];\n      errors[1] = s_acum - y[i];\n'
           '      s_acum += partial_sums[1];\n      errors[2] = s_acum - y[i];\n'
           '      s_acum += partial_sums[5];\n      errors[3] = s_acum - y[i];\n'
           '      e_128 = _mm_loadu_ps(errors);')
    if old not in text:
        raise SystemExit('unexpected matched_filter_avx2 source')
    text = text.replace(old, new)
    old_sum = '    x2_sum += sum[0];\n    s += sum[1];'
    if old_sum not in text:
        raise SystemExit('unexpected matched_filter_avx2 source')
    text = text.replace(old_sum, '    float sum_values[4];\n    _mm_storeu_ps(sum_values, sum);\n'
                                 '    x2_sum += sum_values[0];\n    s += sum_values[1];')
    write(matched, text)


def guard(p, condition, avx2=False):
    """Wraps a whole file in `#if condition`. For AVX2 files, clang also
    compiles the file's functions for AVX2 and FMA, which a single source list
    (Swift Package Manager, CocoaPods) cannot set per file. GCC and MSVC builds
    go through native/CMakeLists.txt, which passes -mavx2 -mfma for GCC; MSVC
    needs no flag."""
    lines = read(p).split('\n')
    first = next(i for i, line in enumerate(lines) if line.startswith('#'))
    lines.insert(first, f'#if {condition}  // speaker_aec: architecture guard\n')
    if avx2:
        last = max(i for i, line in enumerate(lines) if line.startswith('#include'))
        lines.insert(last + 1, '\n#if defined(__clang__)  // speaker_aec: AVX2 without per-file flags\n'
                               '#pragma clang attribute push(__attribute__((target("avx2,fma"))), apply_to = function)\n'
                               '#endif')
    text = '\n'.join(lines).rstrip('\n') + '\n'
    if avx2:
        text += '\n#if defined(__clang__)\n#pragma clang attribute pop\n#endif\n'
    text += f'\n#endif  // {condition}\n'
    write(p, text)


def guard_architectures(src):
    for p in sorted(src.rglob('*.cc')):
        if p.name.endswith('_avx2.cc'):
            guard(p, X86, avx2=True)
        elif p.name.endswith(('_sse2.cc', '_sse.cc')):
            guard(p, X86)
        elif p.name.endswith('_neon.cc'):
            guard(p, ARM64)


def main():
    archive = fetch()
    with tempfile.TemporaryDirectory() as tmp:
        out = pathlib.Path(tmp)
        extract(archive, out)
        src = out / 'src'
        rename_namespaces(src)
        fix_sources(src)
        guard_architectures(src)
        VENDOR.mkdir(parents=True, exist_ok=True)
        shutil.rmtree(VENDOR / 'src', ignore_errors=True)
        shutil.copytree(src, VENDOR / 'src')
        shutil.copyfile(out / 'LICENSE', VENDOR / 'LICENSE')
    print(f'Prepared AEC3 {REVISION} in {VENDOR.relative_to(ROOT)}')


if __name__ == '__main__':
    main()
