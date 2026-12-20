// A hardware-free check of speaker_mixer: two voices mixed, the speaker's
// output echoed into the "microphone" 60 ms later with a near voice on top,
// and the cleaned microphone compared with the echo alone. Exit 0 when the echo falls
// by 15 dB or more and the near voice stays within 6 dB.
#include <cmath>
#include <cstdio>
#include <vector>
#include "speaker_mixer.h"

int main() {
  void* m = mixer_create(60);
  if (!m) return 2;
  mixer_set_prime(m, 1, 1920);
  const int rate = 48000, seconds = 12;
  unsigned seed = 1;
  auto noise = [&] {
    seed = seed * 1103515245u + 12345u;
    return static_cast<int>((seed >> 16) & 0x7fff) - 16384;
  };
  // Far voices: a steady one (0) throughout, a streamed one (1) in bursts of 20 ms.
  std::vector<int16_t> steady(rate * seconds), streamed(rate * seconds);
  for (auto& s : steady) s = static_cast<int16_t>(noise() / 4);
  for (size_t i = 0; i < streamed.size(); ++i) streamed[i] = static_cast<int16_t>(4000 * std::sin(i * 0.031) * std::sin(i * 0.0007));
  mixer_push(m, 0, steady.data(), static_cast<int>(steady.size()));
  std::vector<int16_t> rendered;
  const int delay = rate * 60 / 1000;
  std::vector<int16_t> delayed(delay, 0);
  double echo_in = 0, echo_out = 0, near_in = 0, near_out = 0;
  int16_t out[960 + 480];
  for (int block = 0; block < seconds * 100; ++block) {
    if (block % 2 == 0) mixer_push(m, 1, streamed.data() + block * 480, 960);
    int16_t speaker[480];
    mixer_render(m, speaker, 480);
    delayed.insert(delayed.end(), speaker, speaker + 480);
    int16_t mic[480];
    const bool near = block >= seconds * 100 * 3 / 4;
    for (int i = 0; i < 480; ++i) {
      const int nv = near ? static_cast<int>(3000 * std::sin((block * 480 + i) * 0.05)) : 0;
      mic[i] = static_cast<int16_t>(delayed[i] / 2 + nv);
    }
    delayed.erase(delayed.begin(), delayed.begin() + 480);
    const int written = mixer_capture(m, mic, 480, out, 960 + 480);
    if (block < 300 || written != 480) continue;  // AEC3 converges first
    for (int i = 0; i < 480; ++i) {
      const double x = mic[i], y = out[i];
      if (near) near_in += x * x, near_out += y * y;
      else echo_in += x * x, echo_out += y * y;
    }
  }
  mixer_stats s{};
  mixer_stats_get(m, &s);
  const double echo_db = 10 * std::log10(echo_in / (echo_out + 1));
  const double near_db = 10 * std::log10(near_in / (near_out + 1));
  std::printf("{\"echoDropDb\":%.1f,\"nearDropDb\":%.1f,\"streamedUnderflow\":%lld,\"streamedPlayed\":%lld,\"steadyPlayed\":%lld,\"clipped\":%lld,\"referenceBlocks\":%lld,\"dspErrors\":%lld}\n",
              echo_db, near_db, (long long)s.voice[1].underflow_samples, (long long)s.voice[1].played_samples,
              (long long)s.voice[0].played_samples, (long long)s.clipped_samples, (long long)s.reference_blocks,
              (long long)s.dsp_errors);
  mixer_destroy(m);
  return echo_db >= 15 && near_db < 6 && s.dsp_errors == 0 ? 0 : 1;
}
