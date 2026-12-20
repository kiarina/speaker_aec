# speaker_aec

One audio output for a Flutter app, with **echo cancellation**, on macOS, iOS, Android and
Windows. You push 48 kHz mono PCM16 into up to four voices (synthesized speech, a remote party's
voice, sound effects); the plugin mixes them and plays the mix on a speaker of its own. Because it
knows exactly what it played and when, it can remove that sound from the microphone: you record
the microphone yourself (any recorder that gives PCM) and pass it through `capture`.

```dart
import 'package:speaker_aec/speaker_aec.dart';

final aec = SpeakerAec.instance;
if (!SpeakerAec.supported) return;             // macOS, iOS, Android, Windows

await aec.start();                             // opens the speaker; plays silence until a voice sounds
await aec.push(0, speechPcm);                  // Int16List, 48 kHz mono: queued after what voice 0 waits with
await aec.prime(1, 1920);                      // voice 1 is a stream: gather 40 ms before it sounds
await aec.push(1, remoteChunk);

// Your recorder's 48 kHz mono PCM16, without the echo of what was played:
final cleaned = await aec.capture(micBytes);   // whole 10 ms blocks; a remainder waits for the next call

await aec.stop();
```

The plugin opens no microphone and asks for no permission: recording stays with your app.

## Platforms

| | Speaker | Echo cancellation |
| --- | --- | --- |
| macOS 12+ | an `AVAudioEngine` of its own (`AVAudioSourceNode`) on the default output | AEC3 in `capture` |
| iOS 15+ | an `AVAudioEngine` of its own; the plugin owns the `AVAudioSession` (`playAndRecord`) while started | AEC3 in `capture` |
| Android (API 24+) | an `AudioTrack` written by a thread of its own | the OS's, on the voice-communication route (see below) |
| Windows 10/11 | a dedicated WASAPI render client (shared mode) on the default output | AEC3 in `capture` |

The Web and Linux are not supported (`SpeakerAec.supported` is false).

## How echo cancellation works

**macOS, iOS and Windows.** Every 10 ms block the speaker renders is kept as the reference of
[AEC3](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/audio_processing/aec3/),
WebRTC's acoustic echo canceller, and `capture` runs the microphone's PCM through the same AEC3.
The reference is exactly what was played, so no loopback capture or system echo cancellation is
needed. `start(delayMs: 80)` gives AEC3 its first estimate of the delay from render to capture;
it adapts from there. Record the microphone raw (no system echo cancellation, no automatic gain)
at 48 kHz mono, for example with [record](https://pub.dev/packages/record)'s
`RecordConfig(encoder: AudioEncoder.pcm16bits, sampleRate: 48000, numChannels: 1, echoCancel: false, autoGain: false)`.

**Android.** The phone's own echo cancellation on the voice-communication route handles the
loudspeaker and the earpiece better than AEC3 on the app's side, so on Android:

- `start()` (with `communication: true`, the default) plays as a call: `USAGE_VOICE_COMMUNICATION`
  in `MODE_IN_COMMUNICATION`. Record with the `voiceCommunication` audio source and the system
  echo canceller on (`echoCancel: true` in `record`).
- The communication mode changes the volume keys and a Bluetooth headset's route for every other
  app, so the plugin holds it only while needed: while a voice sounds (and 3 s after), and while
  you call `hold(true)` (for example while your microphone is open). It plays 600 ms of silence
  first, because the route changes only after the mode does.
- `communication: false` plays as media instead.
- `capture` still works on Android (AEC3 is compiled in), but the OS route is the recommended
  path.

## Earpiece or loudspeaker (phones)

```dart
await aec.setEarpiece(true);                   // the earpiece; false: the loudspeaker (the default)
final out = await aec.output();                // OutputState(route, earpiece, hasEarpiece)
aec.outputChanges.listen((o) => print(o));     // a headset connected or gone, the route moved
if (out.switchable) { /* show a speaker button */ }
```

- A connected headset (wired, USB or Bluetooth) wins over the choice; the choice is kept and
  applies again when the headset goes away.
- While the output sounds on the earpiece, the proximity sensor turns the screen off near the ear.
- The choice is kept across `start` and `stop`: set it back to `false` when the call ends.
- If something else in the app moves the output to the loudspeaker (for example `audioplayers`
  with `isSpeakerphoneOn: true` on Android, or `defaultToSpeaker` on iOS), the plugin puts the
  earpiece back. Until it does, sound comes from the loudspeaker (about 0.7 s on a Pixel 6).
- On Android it applies while the plugin holds the communication mode (see above).
- `hasEarpiece` is false on an iPad and off phones; `output()` is `OutputState.none` on macOS
  and Windows, and `setEarpiece` does nothing there.

## API

- `start({delayMs = 80, communication = true})`, `stop()`, `started`, `device` (what the
  speaker opened: `device`, `latencyMs`, `sampleRate`, `channels`).
- `push(voice, Int16List pcm)`: queues PCM for `voice` (0 to `SpeakerAec.voices - 1`). A voice
  keeps up to two minutes.
- `prime(voice, samples)`: how much a voice gathers before it sounds, and again after it ran dry
  (for a stream that arrives in bursts). 0 plays at once.
- `flush(voice)`, `pending(voice)`.
- `capture(Uint8List pcm)`: the microphone's PCM16 bytes in, cleaned bytes out.
- `hold(bool)` (Android), `route()` (macOS: the default input and output, and whether each is
  Bluetooth), `stats()` (per voice `queued`, `pushed`, `played`, `underflow`, `overflow`).
- `setEarpiece(bool)`, `output()`, `outputChanges` (phones).

## Setup

Nothing to run: the package ships the AEC3 sources and builds them with your app (Swift Package
Manager or CocoaPods on Apple platforms, CMake on Android and Windows).

- **iOS**: your app records the microphone, so it needs `NSMicrophoneUsageDescription`.
- **macOS**: likewise `com.apple.security.device.audio-input` in the entitlements.
- **Android**: the plugin declares `MODIFY_AUDIO_SETTINGS` and `WAKE_LOCK` (proximity screen off).
  `RECORD_AUDIO` is yours to declare and request. It builds for `armeabi-v7a`, `arm64-v8a` and
  `x86_64`, the ABIs Flutter builds Android apps for.

## Example

[`example/`](example) plays a tone through the output, switches the earpiece and the
loudspeaker, and measures how much of the tone comes back into the microphone (raw and, off
Android, after `capture`).

```sh
cd example
flutter run -d macos      # or an iPhone, an Android phone, windows
```

## Design notes

- Real-time threads (the speaker's render callback) only take short copy locks; AEC3 runs in the
  `capture` call (on Android on a background queue of the platform channel, elsewhere on the
  platform thread; a 10 ms block takes about 0.3 ms on an Apple M1 Max).
- `tool/mixer_probe.sh` builds the native core with CMake and runs a hardware-free check: two
  voices mixed, their echo fed back 60 ms later with a near voice on top. It exits 0 when the echo
  falls by 15 dB or more and the near voice by less than 6 dB (on an Apple M1 Max: echo −21.6 dB,
  near voice −2.7 dB).
- The native core (`darwin/speaker_aec/Sources/SpeakerCore`: the mixer, a small C API for AEC3
  and the vendored AEC3) lives in one place. Swift Package Manager only compiles files inside its
  package, so the core sits there and the Android and Windows builds use it through
  `native/CMakeLists.txt`.

## License

MIT for this package. It includes AEC3 from WebRTC, via
[Enaium/webrtc-aec3](https://github.com/Enaium/webrtc-aec3), under the BSD 3-Clause license with
WebRTC's patent grant, and jsoncpp (public domain or MIT). See [LICENSE](LICENSE) and
[the vendored directory](darwin/speaker_aec/Sources/SpeakerCore/third_party/webrtc-aec3), which
also lists what was changed.
