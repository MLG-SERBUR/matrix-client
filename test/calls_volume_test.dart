import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:eleflant/calls_volume.dart';

class FakeAudioTrack extends Fake implements MediaStreamTrack {
  FakeAudioTrack(this.id);
  @override
  final String id;
  @override
  String get kind => 'audio';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('FlutterWebRTC.Method');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('per-track volume reaches native channel with track id', () async {
    await setMediaTrackVolume(FakeAudioTrack('track-a'), 0.5);
    await setMediaTrackVolume(FakeAudioTrack('track-b'), 1.5);
    calls.removeWhere((c) => c.method != 'setVolume');
    expect(calls, hasLength(2));
    expect(calls[0].method, 'setVolume');
    expect(calls[0].arguments['trackId'], 'track-a');
    expect(calls[0].arguments['volume'], 0.5);
    expect(calls[1].arguments['trackId'], 'track-b');
    expect(calls[1].arguments['volume'], 1.5);
  });

  test('negative volume clamps to mute', () async {
    await setMediaTrackVolume(FakeAudioTrack('track-a'), -1);
    expect(calls.last.arguments['volume'], 0.0);
  });

  test('volume above 200% clamps to 2.0', () async {
    await setMediaTrackVolume(FakeAudioTrack('track-a'), 3.5);
    expect(calls.last.arguments['volume'], 2.0);
  });
}
