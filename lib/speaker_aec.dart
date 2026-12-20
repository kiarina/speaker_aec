/// The app's one audio output (the exit) with echo cancellation: voices (synthesized
/// speech, a remote party's voice, any PCM) mixed into one speaker the app
/// plays itself (Windows: a dedicated WASAPI render client, macOS and iOS: an
/// AVAudioEngine of its own, Android: an AudioTrack), every rendered block
/// given to AEC3 as its reference, and the microphone's PCM cleaned by the
/// same AEC3 ([SpeakerAec.capture]). 48 kHz mono PCM16 both ways. It opens no
/// microphone: the caller records (at 48 kHz) and passes the PCM through
/// [SpeakerAec.capture].
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// Where a phone's exit sounds ([SpeakerAec.output]).
enum OutputRoute {
  /// The loudspeaker.
  speaker,

  /// The earpiece (held to the ear).
  earpiece,

  /// A headset (wired, USB or Bluetooth): it wins over the choice.
  headset,

  /// Anything else, or not a phone.
  other,
}

/// A phone's output: where it sounds, what was chosen and whether there is an
/// earpiece to choose ([SpeakerAec.output], [SpeakerAec.outputChanges]).
class OutputState {
  const OutputState({required this.route, required this.earpiece, required this.hasEarpiece});

  /// Not a phone (macOS, Windows): the system's own output.
  static const none = OutputState(route: OutputRoute.other, earpiece: false, hasEarpiece: false);

  factory OutputState.fromMap(Map<Object?, Object?> m) => OutputState(
    route: OutputRoute.values.asNameMap()[m['route']] ?? OutputRoute.other,
    earpiece: m['earpiece'] == true,
    hasEarpiece: m['hasEarpiece'] == true,
  );

  /// Where the exit sounds, or would sound once it plays: a headset if one
  /// is connected, else the earpiece if chosen and there is one, else the
  /// loudspeaker.
  final OutputRoute route;

  /// What [SpeakerAec.setEarpiece] chose (kept while a headset is connected,
  /// to go back to when it goes away).
  final bool earpiece;

  /// Whether the device has an earpiece (a phone; not an iPad).
  final bool hasEarpiece;

  /// Whether choosing between the loudspeaker and the earpiece means anything
  /// now: a phone with an earpiece, sounding on one of them (not a headset,
  /// nor a car or AirPlay).
  bool get switchable =>
      hasEarpiece && (route == OutputRoute.speaker || route == OutputRoute.earpiece);

  @override
  bool operator ==(Object other) =>
      other is OutputState &&
      other.route == route &&
      other.earpiece == earpiece &&
      other.hasEarpiece == hasEarpiece;

  @override
  int get hashCode => Object.hash(route, earpiece, hasEarpiece);

  @override
  String toString() => 'OutputState(${route.name}, earpiece: $earpiece, hasEarpiece: $hasEarpiece)';
}

/// The audio output ([instance]): one per app.
class SpeakerAec {
  SpeakerAec._() {
    if (Platform.isAndroid || Platform.isIOS) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'output' && call.arguments is Map) {
          _outputs.add(OutputState.fromMap(call.arguments as Map));
        }
      });
    }
  }
  static final instance = SpeakerAec._();
  static const _channel = MethodChannel('speaker_aec');
  final _outputs = StreamController<OutputState>.broadcast();

  static const sampleRate = 48000;

  /// Voices the mixer has (0 to [voices] - 1).
  static const voices = 4;

  static bool get supported =>
      Platform.isWindows || Platform.isMacOS || Platform.isIOS || Platform.isAndroid;

  bool _started = false;
  bool get started => _started;

  /// What the speaker opened: `{device, latencyMs, sampleRate, channels}`.
  Map<String, Object?>? device;

  /// Starts the speaker (rendering silence until a voice is pushed) and
  /// AEC3, with [delayMs] as AEC3's estimate of the delay from render to
  /// capture.
  ///
  /// [communication] (Android): plays as a call (voice-communication usage in
  /// the communication audio mode, on the headset or the loudspeaker), which
  /// the OS's own echo cancellation of that route knows; false plays as media.
  Future<void> start({int delayMs = 80, bool communication = true}) async {
    final r = await _channel.invokeMapMethod<String, Object?>('start', {
      'delayMs': delayMs,
      'communication': communication,
    });
    device = r;
    _started = true;
  }

  /// The system's default input and output (macOS): `{input, output}`, each
  /// `{name, bluetooth}`. Empty elsewhere.
  Future<Map<String, Object?>> route() async {
    if (!Platform.isMacOS) return const {};
    return await _channel.invokeMapMethod<String, Object?>('route') ?? const {};
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    await _channel.invokeMethod<void>('stop');
  }

  /// Android: keeps the speaker and the communication audio mode while [on]
  /// (the microphone open). Otherwise they are held only while a voice
  /// sounds, since that mode changes the volume keys and a Bluetooth headset's
  /// route for every other app. Nothing elsewhere.
  Future<void> hold(bool on) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<void>('hold', {'on': on});
  }

  /// Phones (Android, iOS): plays on the earpiece ([on]) or the loudspeaker.
  /// A connected headset wins over either; the choice is kept and applies
  /// again when it goes away. While the exit sounds on the earpiece, the
  /// proximity sensor turns the screen off near the ear. Kept across
  /// [start] and [stop]: set it back to false when what needed it (a call)
  /// ends. Nothing elsewhere.
  ///
  /// Android: it applies while the exit holds the communication audio mode
  /// ([start] with `communication`, [hold] or a voice sounding).
  Future<void> setEarpiece(bool on) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    await _channel.invokeMethod<void>('setEarpiece', {'on': on});
  }

  /// Where the exit sounds now ([OutputState.none] off phones).
  Future<OutputState> output() async {
    if (!Platform.isAndroid && !Platform.isIOS) return OutputState.none;
    final m = await _channel.invokeMapMethod<Object?, Object?>('output');
    return m == null ? OutputState.none : OutputState.fromMap(m);
  }

  /// Each change of [output]: a headset connected or gone, [setEarpiece], or
  /// the route moved by something else. Nothing off phones.
  Stream<OutputState> get outputChanges => _outputs.stream;

  /// Queues 48 kHz mono PCM16 for [voice], after what it waits with.
  Future<void> push(int voice, Int16List pcm) => _channel.invokeMethod<void>('push', {
    'voice': voice,
    'bytes': Uint8List.view(pcm.buffer, pcm.offsetInBytes, pcm.lengthInBytes),
  });

  /// How many samples [voice] gathers before it sounds, and again after it
  /// ran dry (for a stream that arrives in bursts; 0 plays at once).
  Future<void> prime(int voice, int samples) =>
      _channel.invokeMethod<void>('prime', {'voice': voice, 'samples': samples});

  /// Drops what [voice] waits with.
  Future<void> flush(int voice) => _channel.invokeMethod<void>('flush', {'voice': voice});

  /// Samples [voice] still waits with (not yet rendered).
  Future<int> pending(int voice) async =>
      await _channel.invokeMethod<int>('pending', {'voice': voice}) ?? 0;

  /// The speaker and the mixer: the output device, and per voice `queued`,
  /// `pushed`, `played`, `underflow`, `overflow`.
  Future<Map<String, Object?>> stats() async =>
      await _channel.invokeMapMethod<String, Object?>('stats') ?? const {};

  /// Cleans 48 kHz mono PCM16 from the microphone: what comes back is the
  /// same audio without the echo of what was played, in whole 10 ms blocks
  /// (a remainder waits for the next call).
  Future<Uint8List> capture(Uint8List pcm) async =>
      await _channel.invokeMethod<Uint8List>('capture', {'bytes': pcm}) ?? Uint8List(0);
}
