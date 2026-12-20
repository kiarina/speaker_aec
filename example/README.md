# speaker_aec example

Tries `speaker_aec` on a device:

- **start / stop / hold**: the audio output (on Android, `hold` keeps the communication audio
  mode as an open microphone would).
- **earpiece / loudspeaker**: `setEarpiece`; the line at the top is `output` and its changes (a
  headset connected or gone).
- **tone**: 3 s of tone through the output.
- **audioplayers**: a sound played by another player with `isSpeakerphoneOn: true` /
  `defaultToSpeaker`, to see whether the route is moved and put back.
- **echo test**: the microphone's level in 2 s of quiet, then while 3 s of tone plays. On Android
  the microphone is the voice-communication source (the OS cancels the echo); elsewhere it is raw
  and also shown after AEC3 (`capture`).

```sh
flutter run -d macos      # or an iPhone, an Android phone, windows
```
