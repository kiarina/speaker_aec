## 0.1.0

- First release: one audio output for macOS, iOS, Android and Windows. Up to four voices of
  48 kHz mono PCM16 mixed into a speaker the plugin plays itself, with what it played as the
  reference of AEC3 for the microphone's PCM (`capture`).
- Android plays on the voice-communication route, whose own echo cancellation is recommended
  there; the communication mode is held only while needed (`hold`).
- Earpiece or loudspeaker on phones (`setEarpiece`, `output`, `outputChanges`), with the proximity
  sensor while on the earpiece.
- AEC3 (WebRTC, via Enaium/webrtc-aec3) is vendored and built with the app: no script to run.
  Apple builds are universal (arm64 and x86_64) with Swift Package Manager or CocoaPods.
