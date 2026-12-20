// Tries speaker_aec on a device: the exit, the loudspeaker or the earpiece,
// and how much of what it plays comes back into the microphone.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:record/record.dart';
import 'package:speaker_aec/speaker_aec.dart';

void main() => runApp(const MaterialApp(home: ExamplePage()));

class ExamplePage extends StatefulWidget {
  const ExamplePage({super.key});

  @override
  State<ExamplePage> createState() => _ExamplePageState();
}

class _ExamplePageState extends State<ExamplePage> {
  final _aec = SpeakerAec.instance;
  final _log = <String>[];
  OutputState _output = OutputState.none;
  StreamSubscription<OutputState>? _changes;
  bool _started = false;
  bool _held = false;
  bool _busy = false;

  // The microphone: its level as recorded and, off Android, as AEC3 left it.
  final _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _mic;
  double _rawDb = -120, _cleanDb = -120;
  final _rawWindow = <double>[], _cleanWindow = <double>[];

  @override
  void initState() {
    super.initState();
    _changes = _aec.outputChanges.listen((o) {
      setState(() => _output = o);
      _note('changed: $o');
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    _mic?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  void _note(String s) {
    final t = DateTime.now().toIso8601String().substring(11, 23);
    setState(() => _log.insert(0, '$t $s'));
    debugPrint('speaker_aec_example: $s');
  }

  Future<void> _run(String what, Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      _note('$what failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refresh() async {
    final o = await _aec.output();
    setState(() => _output = o);
    _note('output: $o');
  }

  Future<void> _start() => _run('start', () async {
    await _aec.start();
    setState(() => _started = true);
    _note('started: ${_aec.device}');
    await _refresh();
  });

  Future<void> _stop() => _run('stop', () async {
    await _stopMic();
    await _aec.stop();
    setState(() {
      _started = false;
      _held = false;
    });
    _note('stopped');
  });

  Future<void> _hold(bool on) => _run('hold', () async {
    await _aec.hold(on);
    setState(() => _held = on);
    _note('hold $on');
  });

  Future<void> _earpiece(bool on) => _run('earpiece', () async {
    await _aec.setEarpiece(on);
    _note('setEarpiece($on)');
    await _refresh();
  });

  /// [seconds] of a tone that changes pitch every 250 ms, through the exit.
  Future<void> _playTone({double seconds = 3}) async {
    const rate = SpeakerAec.sampleRate;
    final n = (rate * seconds).round();
    final pcm = Int16List(n);
    for (var i = 0; i < n; i++) {
      final f = [440.0, 660.0, 550.0, 880.0][(i ~/ (rate ~/ 4)) % 4];
      pcm[i] = (math.sin(2 * math.pi * f * i / rate) * 9000).round();
    }
    await _aec.push(0, pcm);
  }

  Future<void> _tone() => _run('tone', () async {
    await _playTone();
    _note('tone pushed (3 s)');
  });

  /// The same tone as a WAV through audioplayers with a context an app may
  /// give it on phones (`isSpeakerphoneOn: true`, `defaultToSpeaker`):
  /// whether another player moves the exit's route.
  Future<void> _audioplayers() => _run('audioplayers', () async {
    const rate = 48000;
    final n = rate * 2;
    final data = ByteData(44 + n * 2);
    void ascii(int o, String s) {
      for (var i = 0; i < s.length; i++) {
        data.setUint8(o + i, s.codeUnitAt(i));
      }
    }

    ascii(0, 'RIFF');
    data.setUint32(4, 36 + n * 2, Endian.little);
    ascii(8, 'WAVEfmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little);
    data.setUint16(22, 1, Endian.little);
    data.setUint32(24, rate, Endian.little);
    data.setUint32(28, rate * 2, Endian.little);
    data.setUint16(32, 2, Endian.little);
    data.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    data.setUint32(40, n * 2, Endian.little);
    for (var i = 0; i < n; i++) {
      data.setInt16(
        44 + i * 2,
        (math.sin(2 * math.pi * 330 * i / rate) * 6000).round(),
        Endian.little,
      );
    }
    final file = File('${Directory.systemTemp.path}/speaker_aec_example.wav');
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
    final player = AudioPlayer();
    await player.setAudioContext(
      AudioContext(
        android: const AudioContextAndroid(
          isSpeakerphoneOn: true,
          usageType: AndroidUsageType.voiceCommunication,
          contentType: AndroidContentType.speech,
          audioMode: AndroidAudioMode.inCommunication,
          audioFocus: AndroidAudioFocus.none,
        ),
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playAndRecord,
          options: const {
            AVAudioSessionOptions.defaultToSpeaker,
            AVAudioSessionOptions.mixWithOthers,
          },
        ),
      ),
    );
    await player.play(DeviceFileSource(file.path));
    _note('audioplayers playing (2 s)');
    try {
      await player.onPlayerComplete.first.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // It did not say it finished: go on.
    }
    await player.dispose();
    await _refresh();
  });

  static double _db(Int16List x) {
    if (x.isEmpty) return -120;
    var sum = 0.0;
    for (final v in x) {
      sum += v * v;
    }
    final rms = math.sqrt(sum / x.length) / 32768;
    return rms <= 0 ? -120 : 20 * math.log(rms) / math.ln10;
  }

  Future<void> _startMic() async {
    if (_mic != null) return;
    if (!await _recorder.hasPermission()) {
      _note('no microphone permission');
      return;
    }
    // As an app records alongside the exit: Android on the voice route with
    // the OS's echo cancellation, elsewhere raw for AEC3.
    final stream = await _recorder.startStream(
      RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 48000,
        numChannels: 1,
        echoCancel: Platform.isAndroid,
        autoGain: false,
        noiseSuppress: false,
        androidConfig: const AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceCommunication,
          audioManagerMode: AudioManagerMode.modeNormal,
          speakerphone: false,
        ),
        audioInterruption: Platform.isAndroid
            ? AudioInterruptionMode.none
            : AudioInterruptionMode.pause,
      ),
    );
    _mic = stream.listen((bytes) async {
      final copy = Uint8List.fromList(bytes);
      final raw = _db(copy.buffer.asInt16List(0, copy.length ~/ 2));
      var clean = raw;
      if (!Platform.isAndroid && _started) {
        final c = await _aec.capture(copy);
        if (c.isEmpty) return;
        clean = _db(Uint8List.fromList(c).buffer.asInt16List());
      }
      _rawWindow.add(raw);
      _cleanWindow.add(clean);
      if (mounted) {
        setState(() {
          _rawDb = raw;
          _cleanDb = clean;
        });
      }
    });
    _note('microphone on');
  }

  Future<void> _stopMic() async {
    await _mic?.cancel();
    _mic = null;
    if (await _recorder.isRecording()) await _recorder.stop();
  }

  double _mean(List<double> xs) => xs.isEmpty ? -120 : xs.reduce((a, b) => a + b) / xs.length;

  /// The microphone's level for 2 s of quiet, then while 3 s of tone plays:
  /// the difference is how much of the exit comes back.
  Future<void> _echoTest() => _run('echo test', () async {
    if (!_started) await _aec.start();
    setState(() => _started = true);
    await _aec.hold(true);
    setState(() => _held = true);
    await _startMic();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    _rawWindow.clear();
    _cleanWindow.clear();
    await Future<void>.delayed(const Duration(seconds: 2));
    final quietRaw = _mean(_rawWindow), quietClean = _mean(_cleanWindow);
    _rawWindow.clear();
    _cleanWindow.clear();
    await _playTone();
    await Future<void>.delayed(const Duration(milliseconds: 3000));
    final toneRaw = _mean(_rawWindow), toneClean = _mean(_cleanWindow);
    final o = await _aec.output();
    setState(() => _output = o);
    _note(
      'echo test on ${o.route.name}: quiet ${quietRaw.toStringAsFixed(1)} dB, '
      'tone ${toneRaw.toStringAsFixed(1)} dB'
      '${Platform.isAndroid ? '' : ' (after AEC3: quiet ${quietClean.toStringAsFixed(1)}, tone ${toneClean.toStringAsFixed(1)})'}',
    );
  });

  @override
  Widget build(BuildContext context) {
    final o = _output;
    return Scaffold(
      appBar: AppBar(title: const Text('speaker_aec')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'route: ${o.route.name}   earpiece chosen: ${o.earpiece}   '
            'has earpiece: ${o.hasEarpiece}   switchable: ${o.switchable}',
            key: const Key('output'),
          ),
          Text(
            'microphone: ${_rawDb.toStringAsFixed(1)} dB'
            '${Platform.isAndroid ? '' : ' / after AEC3 ${_cleanDb.toStringAsFixed(1)} dB'}',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const Key('start'),
                onPressed: _busy ? null : (_started ? _stop : _start),
                child: Text(_started ? 'stop' : 'start'),
              ),
              FilledButton.tonal(
                key: const Key('hold'),
                onPressed: _busy || !_started ? null : () => _hold(!_held),
                child: Text(_held ? 'release' : 'hold'),
              ),
              FilledButton.tonal(
                key: const Key('earpiece'),
                onPressed: _busy ? null : () => _earpiece(!o.earpiece),
                child: Text(o.earpiece ? 'loudspeaker' : 'earpiece'),
              ),
              FilledButton.tonal(
                key: const Key('tone'),
                onPressed: _busy || !_started ? null : _tone,
                child: const Text('tone'),
              ),
              FilledButton.tonal(
                key: const Key('audioplayers'),
                onPressed: _busy ? null : _audioplayers,
                child: const Text('audioplayers'),
              ),
              FilledButton.tonal(
                key: const Key('microphone'),
                onPressed: _busy ? null : () => _mic == null ? _startMic() : _stopMic(),
                child: Text(_mic == null ? 'microphone' : 'microphone off'),
              ),
              FilledButton(
                key: const Key('echo'),
                onPressed: _busy ? null : _echoTest,
                child: const Text('echo test'),
              ),
              OutlinedButton(onPressed: _busy ? null : _refresh, child: const Text('output?')),
            ],
          ),
          const Divider(),
          for (final l in _log) Text(l, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}
