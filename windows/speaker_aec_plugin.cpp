// Method channel `speaker_aec` (Windows): the app's one audio output. The
// voices are mixed by speaker_mixer and pulled by a dedicated WASAPI
// render client; what it renders is AEC3's reference, and the microphone's
// PCM (recorded by the caller) is cleaned by the same AEC3. 48 kHz mono
// PCM16 both ways. Opens no microphone.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <vector>

#include "speaker_mixer.h"
#include "include/speaker_aec/speaker_aec_plugin_c_api.h"
#include "windows_playout.h"

namespace {
using flutter::EncodableMap;
using flutter::EncodableValue;

const EncodableValue* Arg(const EncodableMap& m, const char* key) {
  auto it = m.find(EncodableValue(key));
  return it == m.end() ? nullptr : &it->second;
}

class SpeakerAecPlugin : public flutter::Plugin {
 public:
  explicit SpeakerAecPlugin(flutter::PluginRegistrarWindows* registrar) {
    channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
        registrar->messenger(), "speaker_aec", &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const auto& call, auto result) { Handle(call, std::move(result)); });
  }
  ~SpeakerAecPlugin() override { Dispose(); }

 private:
  void Dispose() {
    speaker_.Stop();
    if (mixer_) mixer_destroy(mixer_);
    mixer_ = nullptr;
  }

  static int32_t Int(const EncodableMap& a, const char* key, int32_t fallback) {
    if (auto v = Arg(a, key)) {
      if (auto n = std::get_if<int32_t>(v)) return *n;
      if (auto n = std::get_if<int64_t>(v)) return static_cast<int32_t>(*n);
    }
    return fallback;
  }

  EncodableMap Stats() {
    const auto s = speaker_.Stats();
    EncodableMap m{
        {EncodableValue("device"), EncodableValue(s.device_name)},
        {EncodableValue("latencyMs"), EncodableValue(s.latency_ms)},
        {EncodableValue("sampleRate"), EncodableValue(s.sample_rate)},
        {EncodableValue("channels"), EncodableValue(s.channels)},
        {EncodableValue("renderedBlocks"), EncodableValue(static_cast<int64_t>(s.rendered_blocks))},
        {EncodableValue("error"), EncodableValue(s.error)},
    };
    if (!mixer_) return m;
    mixer_stats x{};
    mixer_stats_get(mixer_, &x);
    flutter::EncodableList voices;
    for (const auto& v : x.voice) {
      voices.push_back(EncodableValue(EncodableMap{
          {EncodableValue("queued"), EncodableValue(v.queued_samples)},
          {EncodableValue("pushed"), EncodableValue(v.pushed_samples)},
          {EncodableValue("played"), EncodableValue(v.played_samples)},
          {EncodableValue("underflow"), EncodableValue(v.underflow_samples)},
          {EncodableValue("overflow"), EncodableValue(v.overflow_samples)},
          {EncodableValue("primed"), EncodableValue(v.primed != 0)},
      }));
    }
    m[EncodableValue("voices")] = EncodableValue(voices);
    m[EncodableValue("rendered")] = EncodableValue(x.rendered_samples);
    m[EncodableValue("audible")] = EncodableValue(x.audible_samples);
    m[EncodableValue("clipped")] = EncodableValue(x.clipped_samples);
    m[EncodableValue("referenceBlocks")] = EncodableValue(x.reference_blocks);
    m[EncodableValue("referenceDropped")] = EncodableValue(x.reference_dropped_samples);
    m[EncodableValue("captured")] = EncodableValue(x.capture_samples);
    m[EncodableValue("dspErrors")] = EncodableValue(x.dsp_errors);
    return m;
  }

  void Handle(const flutter::MethodCall<EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
    const EncodableMap empty;
    const auto* args = call.arguments() ? std::get_if<EncodableMap>(call.arguments()) : nullptr;
    const auto& a = args ? *args : empty;
    const auto& m = call.method_name();
    if (m == "start") {
      Dispose();
      mixer_ = mixer_create(Int(a, "delayMs", 80));
      if (!mixer_) return result->Error("speaker_aec", "AEC3 could not be created");
      void* mixer = mixer_;
      // The speaker pulls every 10 ms block from the mixer, which keeps what
      // it hands out (speech or silence) as the echo reference.
      auto pull = [mixer](external_aec::WindowsPlayout::Block& block) {
        mixer_render(mixer, block.data(), static_cast<int>(block.size()));
        return true;
      };
      if (!speaker_.Start({}, pull)) {
        const auto error = speaker_.Stats().error;
        Dispose();
        return result->Error("speaker_aec", error);
      }
      return result->Success(EncodableValue(Stats()));
    }
    if (m == "stop") {
      Dispose();
      return result->Success();
    }
    if (!mixer_) return result->Error("speaker_aec", "start first");
    const int voice = Int(a, "voice", 0);
    if (m == "stats") return result->Success(EncodableValue(Stats()));
    if (m == "flush") {
      mixer_flush(mixer_, voice);
      return result->Success();
    }
    if (m == "pending") return result->Success(EncodableValue(mixer_pending(mixer_, voice)));
    if (m == "prime") {
      mixer_set_prime(mixer_, voice, Int(a, "samples", 0));
      return result->Success();
    }
    const auto* v = Arg(a, "bytes");
    const auto* bytes = v ? std::get_if<std::vector<uint8_t>>(v) : nullptr;
    if (!bytes || bytes->size() % 2) return result->Error("speaker_aec", "expected PCM16 bytes");
    const auto* p = reinterpret_cast<const int16_t*>(bytes->data());
    const int n = static_cast<int>(bytes->size() / 2);
    if (m == "push") {
      if (mixer_push(mixer_, voice, p, n) != 0) return result->Error("speaker_aec", "no such voice");
      return result->Success();
    }
    if (m == "capture") {
      std::vector<uint8_t> out((n + 480) * 2);
      const int written = mixer_capture(mixer_, p, n, reinterpret_cast<int16_t*>(out.data()), n + 480);
      out.resize(written * 2);
      return result->Success(EncodableValue(out));
    }
    result->NotImplemented();
  }

  std::unique_ptr<flutter::MethodChannel<EncodableValue>> channel_;
  external_aec::WindowsPlayout speaker_;
  void* mixer_ = nullptr;
};
}  // namespace

void SpeakerAecPluginCApiRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar) {
  auto* r = flutter::PluginRegistrarManager::GetInstance()->GetRegistrar<flutter::PluginRegistrarWindows>(registrar);
  r->AddPlugin(std::make_unique<SpeakerAecPlugin>(r));
}
