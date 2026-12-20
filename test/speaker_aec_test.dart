import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speaker_aec/speaker_aec.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('speaker_aec');
  final calls = <MethodCall>[];
  Object? Function(MethodCall call) reply = (_) => null;

  setUp(() {
    calls.clear();
    reply = (_) => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        calls.add(call);
        return reply(call);
      },
    );
  });

  tearDown(() async {
    await SpeakerAec.instance.stop();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    );
  });

  group('OutputState', () {
    test('fromMap reads the route and both flags', () {
      final s = OutputState.fromMap({'route': 'earpiece', 'earpiece': true, 'hasEarpiece': true});
      expect(s.route, OutputRoute.earpiece);
      expect(s.earpiece, isTrue);
      expect(s.hasEarpiece, isTrue);
      expect(s.switchable, isTrue);
    });

    test('fromMap falls back to other and false', () {
      final s = OutputState.fromMap({'route': 'carplay', 'earpiece': 'yes'});
      expect(s, OutputState.none);
      expect(s.switchable, isFalse);
    });

    test('a headset is not switchable', () {
      const s = OutputState(route: OutputRoute.headset, earpiece: true, hasEarpiece: true);
      expect(s.switchable, isFalse);
    });

    test('no earpiece is not switchable', () {
      const s = OutputState(route: OutputRoute.speaker, earpiece: false, hasEarpiece: false);
      expect(s.switchable, isFalse);
    });

    test('equality and hashCode follow the fields', () {
      const a = OutputState(route: OutputRoute.speaker, earpiece: false, hasEarpiece: true);
      const b = OutputState(route: OutputRoute.speaker, earpiece: false, hasEarpiece: true);
      const c = OutputState(route: OutputRoute.speaker, earpiece: true, hasEarpiece: true);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });

  group('SpeakerAec', () {
    final aec = SpeakerAec.instance;

    test('constants', () {
      expect(SpeakerAec.sampleRate, 48000);
      expect(SpeakerAec.voices, 4);
    });

    test('start passes the delay and the mode, and keeps what opened', () async {
      reply = (_) => {'device': 'Speakers', 'latencyMs': 20, 'sampleRate': 48000, 'channels': 2};
      await aec.start(delayMs: 60, communication: false);
      expect(calls.single.method, 'start');
      expect(calls.single.arguments, {'delayMs': 60, 'communication': false});
      expect(aec.started, isTrue);
      expect(aec.device?['device'], 'Speakers');
    });

    test('start defaults', () async {
      await aec.start();
      expect(calls.single.arguments, {'delayMs': 80, 'communication': true});
    });

    test('stop calls the platform only once started', () async {
      await aec.stop();
      expect(calls, isEmpty);
      await aec.start();
      await aec.stop();
      expect(calls.map((c) => c.method), ['start', 'stop']);
      expect(aec.started, isFalse);
    });

    test('push sends the samples as little-endian bytes of the view only', () async {
      final all = Int16List.fromList([1, 2, -1, 0x1234]);
      await aec.push(2, Int16List.sublistView(all, 1, 3));
      final args = calls.single.arguments as Map;
      expect(calls.single.method, 'push');
      expect(args['voice'], 2);
      expect(args['bytes'], Uint8List.fromList([2, 0, 0xff, 0xff]));
    });

    test('prime, flush and pending', () async {
      reply = (call) => call.method == 'pending' ? 960 : null;
      await aec.prime(1, 1920);
      await aec.flush(1);
      expect(await aec.pending(1), 960);
      expect(calls.map((c) => c.method), ['prime', 'flush', 'pending']);
      expect(calls[0].arguments, {'voice': 1, 'samples': 1920});
      expect(calls[1].arguments, {'voice': 1});
      expect(calls[2].arguments, {'voice': 1});
    });

    test('pending and stats tolerate null', () async {
      expect(await aec.pending(0), 0);
      expect(await aec.stats(), isEmpty);
    });

    test('capture sends and returns bytes', () async {
      reply = (call) => Uint8List.fromList([9, 9]);
      final out = await aec.capture(Uint8List.fromList([1, 2, 3, 4]));
      expect(calls.single.method, 'capture');
      expect(calls.single.arguments, {'bytes': Uint8List.fromList([1, 2, 3, 4])});
      expect(out, Uint8List.fromList([9, 9]));
    });

    test('capture returns empty on null', () async {
      expect(await aec.capture(Uint8List(4)), isEmpty);
    });
  });
}
