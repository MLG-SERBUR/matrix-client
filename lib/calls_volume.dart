import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:livekit_client/livekit_client.dart';

import 'rtc.dart';

// Per-track volume: LiveKit RemoteAudioTrack exposes its
// MediaStreamTrack; flutter_webrtc Helper.setVolume sends
// 'setVolume' {trackId, volume, peerConnectionId} over
// FlutterWebRTC.Method to native. Range here is 0..2 (0-200%);
// whether native boosts past 1.0 or clamps is platform/device
// behaviour, not verified by unit tests (they prove the value
// reaches the channel). Stereo: volume only, channels untouched
// (see rtc.dart header).
Future<void> setTrackVolume(RemoteAudioTrack track, double volume) =>
    Helper.setVolume(clampTrackVolume(volume), track.mediaStreamTrack);

Future<void> setMediaTrackVolume(MediaStreamTrack track, double volume) =>
    Helper.setVolume(clampTrackVolume(volume), track);
