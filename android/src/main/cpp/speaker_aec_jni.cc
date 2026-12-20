// The Java plugin's way into native/speaker_mixer.
#include <jni.h>

#include <vector>

#include "speaker_mixer.h"

#define METHOD(ret, name) \
  extern "C" JNIEXPORT ret JNICALL Java_jp_kiarina_speaker_1aec_SpeakerAecPlugin_##name

METHOD(jlong, nativeCreate)(JNIEnv*, jclass, jint delay_ms) {
  return reinterpret_cast<jlong>(mixer_create(delay_ms));
}

METHOD(void, nativeDestroy)(JNIEnv*, jclass, jlong h) {
  mixer_destroy(reinterpret_cast<void*>(h));
}

METHOD(void, nativeSetPrime)(JNIEnv*, jclass, jlong h, jint voice, jint samples) {
  mixer_set_prime(reinterpret_cast<void*>(h), voice, samples);
}

METHOD(jint, nativePush)(JNIEnv* env, jclass, jlong h, jint voice, jbyteArray bytes) {
  const jsize n = env->GetArrayLength(bytes);
  std::vector<int16_t> pcm(n / 2);
  env->GetByteArrayRegion(bytes, 0, n, reinterpret_cast<jbyte*>(pcm.data()));
  return mixer_push(reinterpret_cast<void*>(h), voice, pcm.data(), static_cast<int>(pcm.size()));
}

METHOD(void, nativeFlush)(JNIEnv*, jclass, jlong h, jint voice) {
  mixer_flush(reinterpret_cast<void*>(h), voice);
}

METHOD(jlong, nativePending)(JNIEnv*, jclass, jlong h, jint voice) {
  return mixer_pending(reinterpret_cast<void*>(h), voice);
}

// The speaker's thread: fills a direct buffer, so nothing is allocated.
METHOD(void, nativeRender)(JNIEnv* env, jclass, jlong h, jobject direct, jint frames) {
  mixer_render(reinterpret_cast<void*>(h), static_cast<int16_t*>(env->GetDirectBufferAddress(direct)), frames);
}

METHOD(jbyteArray, nativeCapture)(JNIEnv* env, jclass, jlong h, jbyteArray bytes) {
  const jsize n = env->GetArrayLength(bytes);
  std::vector<int16_t> in(n / 2);
  env->GetByteArrayRegion(bytes, 0, n, reinterpret_cast<jbyte*>(in.data()));
  std::vector<int16_t> out(in.size() + 480);
  const int written = mixer_capture(reinterpret_cast<void*>(h), in.data(), static_cast<int>(in.size()), out.data(),
                                    static_cast<int>(out.size()));
  jbyteArray result = env->NewByteArray(written * 2);
  env->SetByteArrayRegion(result, 0, written * 2, reinterpret_cast<const jbyte*>(out.data()));
  return result;
}

// rendered, audible, clipped, reference blocks, reference dropped, captured,
// DSP errors, then seven numbers per voice.
METHOD(jlongArray, nativeStats)(JNIEnv* env, jclass, jlong h) {
  mixer_stats s;
  mixer_stats_get(reinterpret_cast<void*>(h), &s);
  std::vector<jlong> v = {s.rendered_samples, s.audible_samples,           s.clipped_samples, s.reference_blocks,
                          s.reference_dropped_samples, s.capture_samples, s.dsp_errors};
  for (const auto& voice : s.voice) {
    v.insert(v.end(), {voice.queued_samples, voice.pushed_samples, voice.played_samples, voice.underflow_samples,
                       voice.overflow_samples, voice.primed, voice.prime_samples});
  }
  jlongArray result = env->NewLongArray(static_cast<jsize>(v.size()));
  env->SetLongArrayRegion(result, 0, static_cast<jsize>(v.size()), v.data());
  return result;
}
