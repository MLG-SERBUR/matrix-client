import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'calls_volume.dart';

// Acoustic volume loopback test.
//
// Two RTCPeerConnections in-process: mic track -> pc1 -> (Opus
// encode/decode over local ICE) -> pc2 remote audio track.
// Slider calls setMediaTrackVolume (Helper.setVolume) on that
// REMOTE track, same native path LiveKit RemoteAudioTrack uses.
//
// Proves (on device, by ear): native per-track gain incl. mute
// and boost >100% on a real decoded remote track.
// Does NOT prove: LiveKit SFU join, MatrixRTC, AEC quality,
// screenshare stereo, Android audio routing.
//
// No synthetic tone track API exists in flutter_webrtc 1.8.0,
// so source is the real mic; DTMF button injects a generated
// tone into the sent track for a steady signal. Use headphones:
// speakers + mic = feedback.
class LoopbackPage extends StatefulWidget {
  const LoopbackPage({super.key});
  @override
  State<LoopbackPage> createState() => _LoopbackPageState();
}

class _LoopbackPageState extends State<LoopbackPage> {
  RTCPeerConnection? _pc1;
  RTCPeerConnection? _pc2;
  MediaStream? _mic;
  MediaStreamTrack? _remoteTrack;
  RTCDTMFSender? _dtmf;
  double _volume = 1.0;
  String _status = 'idle';
  bool _busy = false;

  void _log(String s) {
    if (mounted) setState(() => _status = s);
  }

  Future<void> _start() async {
    setState(() => _busy = true);
    try {
      _log('requesting mic...');
      _mic = await navigator.mediaDevices.getUserMedia({
        'audio': {
          'echoCancellation': false,
          'noiseSuppression': false,
          'autoGainControl': false,
        },
        'video': false,
      });
      final config = <String, dynamic>{'iceServers': <dynamic>[]};
      _pc1 = await createPeerConnection(config);
      _pc2 = await createPeerConnection(config);
      _pc1!.onIceCandidate = (c) => _pc2?.addCandidate(c);
      _pc2!.onIceCandidate = (c) => _pc1?.addCandidate(c);
      _pc2!.onTrack = (event) {
        if (event.track.kind == 'audio') {
          _remoteTrack = event.track;
          _log('remote audio track received: ${event.track.id}');
          _applyVolume(_volume);
        }
      };
      _pc2!.onIceConnectionState =
          (s) => _log('pc2 ICE: ${s.toString().split('.').last}');
      final track = _mic!.getAudioTracks().first;
      await _pc1!.addTrack(track, _mic!);
      _dtmf = _pc1!.createDtmfSender(track);
      final offer = await _pc1!.createOffer();
      await _pc1!.setLocalDescription(offer);
      await _pc2!.setRemoteDescription(offer);
      final answer = await _pc2!.createAnswer();
      await _pc2!.setLocalDescription(answer);
      await _pc1!.setRemoteDescription(answer);
      _log('loopback negotiating...');
    } catch (e) {
      _log('error: $e');
      await _stop();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyVolume(double v) async {
    setState(() => _volume = v);
    final t = _remoteTrack;
    if (t != null) {
      await setMediaTrackVolume(t, v);
      _log('volume ${(v * 100).round()}% applied to remote track');
    }
  }

  Future<void> _tone() async {
    try {
      if (await _dtmf?.canInsertDtmf() ?? false) {
        await _dtmf!.insertDTMF('5', duration: 3000);
        _log('DTMF tone 3s sent');
      } else {
        _log('DTMF not available; speak/hum into mic instead');
      }
    } catch (e) {
      _log('DTMF error: $e; speak/hum into mic instead');
    }
  }

  Future<void> _stop() async {
    await _pc1?.close();
    await _pc2?.close();
    await _pc1?.dispose();
    await _pc2?.dispose();
    for (final t in _mic?.getTracks() ?? <MediaStreamTrack>[]) {
      await t.stop();
    }
    await _mic?.dispose();
    _pc1 = _pc2 = null;
    _mic = null;
    _remoteTrack = null;
    _dtmf = null;
    _log('idle');
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final running = _pc1 != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Acoustic volume loopback')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text(
            'Mic -> peer connection loopback -> remote track. '
            'Slider sets native per-track gain (Helper.setVolume), '
            'same path as LiveKit remote audio. Headphones '
            'recommended (feedback). Proves gain/mute/boost by ear; '
            'not LiveKit join or AEC quality.',
          ),
          const SizedBox(height: 16),
          Row(children: [
            ElevatedButton(
              onPressed: _busy || running ? null : _start,
              child: const Text('Start loopback'),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: running ? _stop : null,
              child: const Text('Stop'),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: running ? _tone : null,
              child: const Text('DTMF tone 3s'),
            ),
          ]),
          const SizedBox(height: 24),
          Text('Remote track volume: ${(_volume * 100).round()}%'),
          Slider(
            value: _volume,
            min: 0,
            max: 2,
            divisions: 40,
            label: '${(_volume * 100).round()}%',
            onChanged: _remoteTrack == null ? null : _applyVolume,
          ),
          Wrap(spacing: 8, children: [
            for (final p in [0, 50, 100, 150, 200])
              ChoiceChip(
                label: Text('$p%'),
                selected: (_volume * 100).round() == p,
                onSelected: _remoteTrack == null
                    ? null
                    : (_) => _applyVolume(p / 100),
              ),
          ]),
          const SizedBox(height: 24),
          Text('Status: $_status'),
        ]),
      ),
    );
  }
}
