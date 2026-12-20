#include "speaker_mixer.h"

#include <algorithm>
#include <deque>
#include <mutex>
#include <vector>

// One FIFO per voice, summed into the speaker; every rendered 10 ms block is
// kept as AEC3's reference for the capture side.
namespace {
constexpr size_t kBlock = 480;
// Backlogs bounded: a voice keeps two minutes (whole sentences are pushed at
// once), references wait two seconds for a capture side that is not reading.
constexpr size_t kMaxVoice = 48000 * 120;
constexpr size_t kMaxReference = 48000 * 2;
// A capture side that comes back after being idle starts from the latest
// references, not seconds-old ones.
constexpr size_t kStaleReference = 48000;
constexpr size_t kKeptReference = 48000 / 5;

struct Voice {
  std::deque<int16_t> queue;
  size_t prime = 0;
  bool primed = false;
  mixer_voice_stats stats{};
};

struct Mixer {
  std::mutex queue_mutex, ref_mutex, dsp_mutex;
  void* aec = aec_create(1);
  int delay_ms;
  Voice voices[MIXER_VOICES];
  std::vector<int16_t> reference, capture_pending;
  mixer_stats stats{};
  explicit Mixer(int delay) : delay_ms(delay) {}
  ~Mixer() {
    if (aec) aec_destroy(aec);
  }
  bool Valid(int voice) const { return voice >= 0 && voice < MIXER_VOICES; }
};
}  // namespace

extern "C" {
void* mixer_create(int delay_ms) {
  try {
    auto* m = new Mixer(delay_ms);
    if (!m->aec) {
      delete m;
      return nullptr;
    }
    return m;
  } catch (...) {
    return nullptr;
  }
}

void mixer_destroy(void* handle) { delete static_cast<Mixer*>(handle); }

void mixer_set_prime(void* handle, int voice, int samples) {
  auto& m = *static_cast<Mixer*>(handle);
  if (!m.Valid(voice)) return;
  std::lock_guard<std::mutex> lock(m.queue_mutex);
  m.voices[voice].prime = static_cast<size_t>(std::max(0, samples));
}

int mixer_push(void* handle, int voice, const int16_t* pcm, int samples) {
  auto& m = *static_cast<Mixer*>(handle);
  if (!m.Valid(voice) || !pcm || samples < 0) return -1;
  std::lock_guard<std::mutex> lock(m.queue_mutex);
  auto& v = m.voices[voice];
  v.queue.insert(v.queue.end(), pcm, pcm + samples);
  v.stats.pushed_samples += samples;
  while (v.queue.size() > kMaxVoice) {
    v.queue.pop_front();
    ++v.stats.overflow_samples;
  }
  return 0;
}

void mixer_flush(void* handle, int voice) {
  auto& m = *static_cast<Mixer*>(handle);
  if (!m.Valid(voice)) return;
  std::lock_guard<std::mutex> lock(m.queue_mutex);
  m.voices[voice].queue.clear();
  m.voices[voice].primed = false;
}

int64_t mixer_pending(void* handle, int voice) {
  auto& m = *static_cast<Mixer*>(handle);
  if (!m.Valid(voice)) return 0;
  std::lock_guard<std::mutex> lock(m.queue_mutex);
  return static_cast<int64_t>(m.voices[voice].queue.size());
}

void mixer_render(void* handle, int16_t* out, int frames) {
  auto& m = *static_cast<Mixer*>(handle);
  int32_t sum[1024];
  for (int done = 0; done < frames;) {
    const int n = std::min(frames - done, 1024);
    int16_t* o = out + done;
    std::fill(sum, sum + n, 0);
    {
      std::lock_guard<std::mutex> lock(m.queue_mutex);
      for (auto& v : m.voices) {
        if (!v.primed && !v.queue.empty() && v.queue.size() >= v.prime) v.primed = true;
        if (!v.primed) continue;
        const int take = static_cast<int>(std::min<size_t>(n, v.queue.size()));
        for (int i = 0; i < take; ++i) {
          sum[i] += v.queue.front();
          v.queue.pop_front();
        }
        v.stats.played_samples += take;
        if (take < n) {
          // Ran dry: a stream gathers again before it sounds again; a voice
          // that played all it was given just stops.
          if (v.prime > 0) v.stats.underflow_samples += n - take;
          v.primed = false;
        }
      }
      for (int i = 0; i < n; ++i) {
        const int32_t s = std::clamp<int32_t>(sum[i], -32768, 32767);
        if (s != sum[i]) ++m.stats.clipped_samples;
        if (s != 0) ++m.stats.audible_samples;
        o[i] = static_cast<int16_t>(s);
      }
      m.stats.rendered_samples += n;
    }
    {
      std::lock_guard<std::mutex> lock(m.ref_mutex);
      m.reference.insert(m.reference.end(), o, o + n);
      if (m.reference.size() > kMaxReference) {
        const size_t drop = m.reference.size() - kMaxReference;
        m.reference.erase(m.reference.begin(), m.reference.begin() + drop);
        m.stats.reference_dropped_samples += static_cast<int64_t>(drop);
      }
    }
    done += n;
  }
}

int mixer_capture(void* handle, const int16_t* in, int n, int16_t* out, int capacity) {
  auto& m = *static_cast<Mixer*>(handle);
  if (!in || !out || n < 0) return 0;
  std::lock_guard<std::mutex> lock(m.dsp_mutex);
  std::vector<int16_t> ref;
  {
    std::lock_guard<std::mutex> copy(m.ref_mutex);
    if (m.reference.size() > kStaleReference) {
      const size_t drop = m.reference.size() - kKeptReference;
      m.reference.erase(m.reference.begin(), m.reference.begin() + drop);
      m.stats.reference_dropped_samples += static_cast<int64_t>(drop);
    }
    const size_t take = m.reference.size() / kBlock * kBlock;
    ref.assign(m.reference.begin(), m.reference.begin() + take);
    m.reference.erase(m.reference.begin(), m.reference.begin() + take);
  }
  for (size_t r = 0; r < ref.size(); r += kBlock) {
    if (aec_reverse(m.aec, ref.data() + r, kBlock)) ++m.stats.dsp_errors;
    ++m.stats.reference_blocks;
  }
  m.capture_pending.insert(m.capture_pending.end(), in, in + n);
  int written = 0;
  size_t offset = 0;
  while (m.capture_pending.size() - offset >= kBlock && written + static_cast<int>(kBlock) <= capacity) {
    if (aec_capture(m.aec, m.capture_pending.data() + offset, out + written, kBlock, m.delay_ms)) ++m.stats.dsp_errors;
    offset += kBlock;
    written += kBlock;
    m.stats.capture_samples += kBlock;
  }
  m.capture_pending.erase(m.capture_pending.begin(), m.capture_pending.begin() + offset);
  return written;
}

void mixer_stats_get(void* handle, mixer_stats* stats) {
  auto& m = *static_cast<Mixer*>(handle);
  std::scoped_lock lock(m.queue_mutex, m.ref_mutex, m.dsp_mutex);
  *stats = m.stats;
  for (int i = 0; i < MIXER_VOICES; ++i) {
    stats->voice[i] = m.voices[i].stats;
    stats->voice[i].queued_samples = static_cast<int64_t>(m.voices[i].queue.size());
    stats->voice[i].primed = m.voices[i].primed;
    stats->voice[i].prime_samples = static_cast<int64_t>(m.voices[i].prime);
  }
}
}
