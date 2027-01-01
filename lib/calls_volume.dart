import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:livekit_client/livekit_client.dart';

// C0 calls gate: per-track volume call path.
// LiveKit RemoteAudioTrack exposes its MediaStreamTrack;
// flutter_webrtc Helper.setVolume sends 'setVolume'
// {trackId, volume, peerConnectionId} over FlutterWebRTC.Method
// to native AudioTrack.SetVolume (Windows handler verified in
// spikes/spike0/calls-sdk-source-check.md). Acoustic effect and
// boost >1.0 remain device-test items.
Future<void> setTrackVolume(RemoteAudioTrack track, double volume) =>
    Helper.setVolume(volume < 0 ? 0 : volume, track.mediaStreamTrack);

Future<void> setMediaTrackVolume(MediaStreamTrack track, double volume) =>
    Helper.setVolume(volume < 0 ? 0 : volume, track);
