#pragma once
#include <stdint.h>
#include "aec_engine.h"

// The app's one audio output, with no audio hardware of its own: voices (any
// 48 kHz mono PCM16 stream) are mixed into what the application plays, and
// exactly what it plays is AEC3's reference; the microphone's PCM is cleaned
// by the same AEC3. 48 kHz mono PCM16 everywhere. The platform plugin owns
// the speaker (WASAPI, AVAudioEngine) and calls mixer_render from its render
// thread; the caller records the microphone and calls mixer_capture.
// Real-time threads only take short copy locks; AEC3 runs on the capture side.
#ifdef __cplusplus
extern "C" {
#endif
enum { MIXER_VOICES = 4 };

typedef struct mixer_voice_stats {
  int64_t queued_samples, pushed_samples, played_samples, underflow_samples, overflow_samples;
  int64_t primed, prime_samples;
} mixer_voice_stats;

typedef struct mixer_stats {
  mixer_voice_stats voice[MIXER_VOICES];
  int64_t rendered_samples, audible_samples, clipped_samples;
  int64_t reference_blocks, reference_dropped_samples, capture_samples, dsp_errors;
} mixer_stats;

AEC_EXPORT void* mixer_create(int delay_ms);
AEC_EXPORT void mixer_destroy(void* handle);
// Samples a voice gathers before it starts sounding, and again after it ran
// dry (a stream that arrives in bursts). 0 plays what comes at once.
AEC_EXPORT void mixer_set_prime(void* handle, int voice, int samples);
// Queues 48 kHz mono PCM16 for [voice] after what it already waits with.
// Returns 0, or -1 for a bad voice.
AEC_EXPORT int mixer_push(void* handle, int voice, const int16_t* pcm, int samples);
// Drops what [voice] waits with.
AEC_EXPORT void mixer_flush(void* handle, int voice);
// Samples [voice] waits with (not yet rendered).
AEC_EXPORT int64_t mixer_pending(void* handle, int voice);
// The speaker's callback: always fills [frames] samples (silence when no
// voice sounds). What it writes is the echo reference.
AEC_EXPORT void mixer_render(void* handle, int16_t* out, int frames);
// The microphone: [n] samples in, the cleaned samples out in whole 10 ms
// blocks (the remainder waits for the next call). Returns the count written.
AEC_EXPORT int mixer_capture(void* handle, const int16_t* in, int n, int16_t* out, int capacity);
AEC_EXPORT void mixer_stats_get(void* handle, mixer_stats* stats);
#ifdef __cplusplus
}
#endif
