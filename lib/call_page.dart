import 'dart:async';

import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

import 'calls_volume.dart';
import 'matrix.dart';
import 'rtc.dart';

// MatrixRTC listen-only call UI. Joining is explicit (button):
// it publishes legacy call membership + connects LiveKit
// subscribe-only (autoSubscribe, nothing published: no mic,
// camera, screen, chat, or data). Multi-SFU: one subscribe
// connection per distinct transport other members publish on.
// Per-audio-track volume 0-200%. Encrypted rooms: media is
// frame-encrypted with keys exchanged over Olm, which this
// client does not implement yet — tiles may stay black/silent;
// the UI says so before joining instead of pretending.

typedef LiveKitConnector = Future<lk.Room> Function(String url, String jwt);

Future<lk.Room> _connectSubscribeOnly(String url, String jwt) async {
  final room = lk.Room(roomOptions: const lk.RoomOptions(adaptiveStream: true));
  await room.connect(
    url,
    jwt,
    connectOptions: const lk.ConnectOptions(autoSubscribe: true),
  );
  return room;
}

class CallConnection {
  CallConnection(this.transport);
  final RtcTransport transport;
  lk.Room? room;
  String? error;
  bool get connected => room?.connectionState == lk.ConnectionState.connected;
}

/// Holds a joined listen-only call across tab switches (the shell
/// owns one; the page is a view over it).
class CallController extends ChangeNotifier {
  CallController(this.client, {LiveKitConnector? connector})
      : _connector = connector ?? _connectSubscribeOnly;
  final MatrixClient client;
  final LiveKitConnector _connector;

  String? joinedRoomId;
  bool joining = false;
  bool leaving = false;
  String? error;
  List<RtcTransport> transports = const [];
  String? discoveryNote;
  bool discovering = false;
  final connections = <CallConnection>[];

  /// Per-track volume by participant identity + source + sid.
  final volumes = <String, double>{};
  String? _delayId;
  int _createdTs = 0;
  RtcTransport? _ownTransport;
  Timer? _restartTimer;
  Timer? _refreshTimer;
  StreamSubscription<void>? _changesSub;
  bool _addingTransports = false;

  bool get joined => joinedRoomId != null;
  bool get busy => joining || leaving;

  Future<void> discover({bool force = false}) async {
    if (discovering) return;
    discovering = true;
    notifyListeners();
    try {
      transports = await client.discoverRtcTransports(force: force);
      discoveryNote = client.rtcDiscoveryNote;
    } catch (e) {
      discoveryNote = '$e';
    } finally {
      discovering = false;
      notifyListeners();
    }
  }

  /// Explicit Join listen-only. This is the only path that writes
  /// call membership.
  Future<void> joinListenOnly(MxRoom room) async {
    if (busy || joined) return;
    joining = true;
    error = null;
    notifyListeners();
    var published = false;
    try {
      if (transports.isEmpty) await discover(force: true);
      if (transports.isEmpty) {
        throw Exception(
          'No LiveKit transport advertised by your homeserver'
          '${discoveryNote == null ? '' : ' ($discoveryNote)'}',
        );
      }
      final own = transports.first;
      _ownTransport = own;
      _createdTs = DateTime.now().millisecondsSinceEpoch;
      final membersBefore = room.callMembers();
      // Delayed leave first, so a crash does not ghost us; a
      // server without MSC4140 just means expiry-only cleanup.
      _delayId = await client.scheduleDelayedCallLeave(room.id);
      await client.publishCallMembership(room.id, own, _createdTs);
      published = true;
      joinedRoomId = room.id;
      final targets = subscribeTransports(own, membersBefore);
      connections
        ..clear()
        ..addAll([for (final t in targets) CallConnection(t)]);
      notifyListeners();
      var anyConnected = false;
      for (final conn in connections) {
        try {
          await _connectOne(room.id, conn);
          anyConnected = true;
        } catch (e) {
          conn.error = '$e';
        }
        notifyListeners();
      }
      if (!anyConnected) {
        throw Exception(
          'Could not connect to any LiveKit SFU: ${connections.map((c) => c.error).join('; ')}',
        );
      }
      _startTimers(room.id);
    } catch (e) {
      error = '$e'.replaceFirst(RegExp(r'^Exception: '), '');
      if (published) {
        await _teardown(room.id, publishLeave: true);
      } else if (_delayId != null) {
        await client.cancelDelayedCallLeave(_delayId!);
        _delayId = null;
      }
      joinedRoomId = null;
    } finally {
      joining = false;
      notifyListeners();
    }
  }

  Future<void> _connectOne(String roomId, CallConnection conn) async {
    final (url, jwt) = await client.liveKitCredentials(roomId, conn.transport);
    conn.room = await _connector(url, jwt);
    conn.room!.addListener(notifyListeners);
    // Re-apply remembered volume to (re)subscribed audio tracks;
    // keyed by identity+source, sid changes on reconnect.
    conn.room!.events.listen((event) {
      if (event is lk.TrackSubscribedEvent &&
          event.track is lk.RemoteAudioTrack) {
        final key =
            '${event.participant.identity}|${event.publication.source.name}';
        final v = volumes[key];
        if (v != null) {
          unawaited(
            setTrackVolume(
              event.track as lk.RemoteAudioTrack,
              v,
            ).catchError((_) {}),
          );
        }
      }
    });
  }

  /// A member joining later on another homeserver's SFU gets a
  /// new subscribe connection (multi-SFU), capped like join.
  Future<void> _maybeAddTransports() async {
    final roomId = joinedRoomId;
    if (roomId == null || _addingTransports || connections.length >= 4) {
      return;
    }
    final room = client.rooms[roomId];
    if (room == null) return;
    final known = connections.map((c) => c.transport.key).toSet();
    final fresh = subscribeTransports(
      _ownTransport,
      room.callMembers(),
    ).where((t) => !known.contains(t.key)).toList();
    if (fresh.isEmpty) return;
    _addingTransports = true;
    try {
      for (final t in fresh) {
        if (joinedRoomId != roomId || connections.length >= 4) break;
        final conn = CallConnection(t);
        connections.add(conn);
        try {
          await _connectOne(roomId, conn);
        } catch (e) {
          conn.error = '$e';
        }
        notifyListeners();
      }
    } finally {
      _addingTransports = false;
    }
  }

  void _startTimers(String roomId) {
    _changesSub?.cancel();
    _changesSub = client.changes.stream.listen((_) {
      unawaited(_maybeAddTransports());
    });
    _restartTimer?.cancel();
    _refreshTimer?.cancel();
    // MSC4140 delayed leave: restart well inside its 18s window.
    _restartTimer = Timer.periodic(const Duration(seconds: 4), (_) async {
      final id = _delayId;
      if (id == null || joinedRoomId != roomId) return;
      if (!await client.restartDelayedCallLeave(id)) {
        // It fired (or server forgot it): reschedule + republish.
        _delayId = await client.scheduleDelayedCallLeave(roomId);
        final own = _ownTransport;
        if (own != null && joinedRoomId == roomId) {
          try {
            await client.publishCallMembership(roomId, own, _createdTs);
          } catch (_) {
            /* next restart retries */
          }
        }
      }
    });
    // Membership expiry backstop is 4h from created_ts; refresh
    // hourly with created_ts pinned (oldest-membership order).
    _refreshTimer = Timer.periodic(const Duration(hours: 1), (_) async {
      final own = _ownTransport;
      if (own == null || joinedRoomId != roomId) return;
      try {
        await client.publishCallMembership(roomId, own, _createdTs);
      } catch (_) {
        /* delayed leave still guards cleanup */
      }
    });
  }

  Future<void> leave() async {
    final roomId = joinedRoomId;
    if (roomId == null || leaving) return;
    leaving = true;
    notifyListeners();
    await _teardown(roomId, publishLeave: true);
    joinedRoomId = null;
    leaving = false;
    notifyListeners();
  }

  Future<void> _teardown(String roomId, {required bool publishLeave}) async {
    _restartTimer?.cancel();
    _refreshTimer?.cancel();
    await _changesSub?.cancel();
    _changesSub = null;
    for (final conn in connections) {
      conn.room?.removeListener(notifyListeners);
      try {
        await conn.room?.disconnect();
      } catch (_) {}
      try {
        await conn.room?.dispose();
      } catch (_) {}
      conn.room = null;
    }
    connections.clear();
    if (publishLeave) {
      try {
        await client.leaveCallMembership(roomId);
      } catch (e) {
        error = 'Leave membership failed (delayed leave/expiry will '
            'clean up): $e';
      }
    }
    if (_delayId != null) {
      await client.cancelDelayedCallLeave(_delayId!);
      _delayId = null;
    }
  }

  /// Apply + remember a per-track volume (0..2).
  Future<void> setVolume(
    String key,
    lk.RemoteAudioTrack track,
    double volume,
  ) async {
    final v = clampTrackVolume(volume);
    volumes[key] = v;
    notifyListeners();
    try {
      await setTrackVolume(track, v);
    } catch (_) {
      // Native side may reject before the track is fully live;
      // the stored value is re-applied when the slider rebuilds
      // only on user change, so surface nothing here.
    }
  }

  @override
  void dispose() {
    final roomId = joinedRoomId;
    if (roomId != null) unawaited(_teardown(roomId, publishLeave: true));
    super.dispose();
  }
}

/// 0-200% volume slider for one audio track.
class TrackVolumeSlider extends StatelessWidget {
  const TrackVolumeSlider({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final double value; // 0..2
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          const Icon(Icons.volume_up, size: 18),
          Expanded(
            child: Slider(
              value: clampTrackVolume(value),
              min: 0,
              max: 2,
              divisions: 40,
              label: '${(clampTrackVolume(value) * 100).round()}%',
              onChanged: onChanged,
            ),
          ),
          SizedBox(
            width: 64,
            child: Text(
              '$label ${(clampTrackVolume(value) * 100).round()}%',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      );
}

class CallPage extends StatefulWidget {
  const CallPage({
    super.key,
    required this.controller,
    required this.room,
    required this.nameFor,
    this.avatarFor,
  });
  final CallController controller;

  /// Currently selected room (join target when not joined).
  final MxRoom? room;
  final String Function(String userId) nameFor;
  final Widget Function(String userId, double radius)? avatarFor;

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  CallController get ctl => widget.controller;
  MatrixClient get client => ctl.client;

  @override
  void initState() {
    super.initState();
    ctl.addListener(_onChange);
    if (ctl.transports.isEmpty) unawaited(ctl.discover());
  }

  @override
  void dispose() {
    ctl.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (mounted) setState(() {});
  }

  MxRoom? get _shownRoom {
    final joinedId = ctl.joinedRoomId;
    if (joinedId != null) return client.rooms[joinedId] ?? widget.room;
    return widget.room;
  }

  String _participantLabel(lk.RemoteParticipant p, List<RtcMember> members) {
    for (final m in members) {
      if (m.liveKitIdentities.contains(p.identity)) {
        return widget.nameFor(m.userId);
      }
    }
    if (p.name.isNotEmpty) return p.name;
    final id = p.identity;
    return id.length > 18 ? '${id.substring(0, 18)}…' : id;
  }

  String? _participantUserId(lk.RemoteParticipant p, List<RtcMember> members) {
    for (final m in members) {
      if (m.liveKitIdentities.contains(p.identity)) return m.userId;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final room = _shownRoom;
    final members = room?.callMembers() ?? const <RtcMember>[];
    final others =
        members.where((m) => m.userId != client.session?.userId).toList();
    return Scaffold(
      appBar: AppBar(
        title: Text(room == null ? 'Call' : 'Call — ${room.displayName}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Rediscover transports',
            onPressed: ctl.busy ? null : () => ctl.discover(force: true),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (room == null)
            const Text('Pick a room first.')
          else ...[
            Text(
              others.isEmpty && !ctl.joined
                  ? 'No active call — ${room.displayName}'
                  : '${others.length} in call'
                      '${ctl.joined ? ' · you are listening' : ''}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final m in members)
              ListTile(
                dense: true,
                leading: widget.avatarFor?.call(m.userId, 16) ??
                    const CircleAvatar(
                      radius: 16,
                      child: Icon(Icons.person, size: 18),
                    ),
                title: Text(
                  '${widget.nameFor(m.userId)}${m.userId == client.session?.userId ? ' (you)' : ''}',
                ),
                subtitle: Text(
                  [
                    if (m.intent.isNotEmpty) m.intent,
                    if (m.sticky) 'sticky membership',
                    if (m.transports.isNotEmpty)
                      m.transports.map((t) => t.label).join(', '),
                  ].join(' · '),
                ),
              ),
            if (room.encrypted)
              const Card(
                child: ListTile(
                  leading: Icon(Icons.lock_outline),
                  title: Text('Encrypted room'),
                  subtitle: Text(
                    'Call media is end-to-end encrypted and media '
                    'keys are exchanged over Olm, which Eleflant '
                    'does not implement yet. Joining will connect '
                    'but audio/video may be undecryptable.',
                  ),
                ),
              ),
            const SizedBox(height: 8),
            _transportLine(),
            if (ctl.error != null) ...[
              const SizedBox(height: 8),
              Text(
                ctl.error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 12),
            if (!ctl.joined)
              FilledButton.icon(
                key: const ValueKey('join-listen'),
                icon: const Icon(Icons.headphones),
                label: Text(
                  ctl.joining
                      ? 'Joining…'
                      : 'Join listen-only (no mic/camera/screen/chat)',
                ),
                onPressed: ctl.busy || ctl.discovering
                    ? null
                    : () => ctl.joinListenOnly(room),
              )
            else
              FilledButton.icon(
                key: const ValueKey('leave-call'),
                icon: const Icon(Icons.call_end),
                label: Text(ctl.leaving ? 'Leaving…' : 'Leave call'),
                onPressed: ctl.busy ? null : ctl.leave,
              ),
            const SizedBox(height: 16),
            if (ctl.joined) _tiles(members),
          ],
        ],
      ),
    );
  }

  Widget _transportLine() {
    if (ctl.discovering) return const Text('Discovering RTC transports…');
    if (ctl.transports.isEmpty) {
      return Text(
        'No LiveKit transport advertised by your homeserver'
        '${ctl.discoveryNote == null ? '' : ': ${ctl.discoveryNote}'}',
      );
    }
    return Text(
      'Transport: ${ctl.transports.map((t) => t.label).join(', ')}',
      style: const TextStyle(color: Colors.grey, fontSize: 12),
    );
  }

  Widget _tiles(List<RtcMember> members) {
    final tiles = <Widget>[];
    for (final conn in ctl.connections) {
      if (conn.error != null) {
        tiles.add(
          Card(
            child: ListTile(
              leading: const Icon(Icons.cloud_off),
              title: Text(conn.transport.label),
              subtitle: Text('Subscribe failed: ${conn.error}'),
            ),
          ),
        );
        continue;
      }
      final room = conn.room;
      if (room == null) continue;
      for (final p in room.remoteParticipants.values) {
        tiles.add(_participantTile(p, members));
      }
    }
    if (tiles.isEmpty) {
      return const Text(
        'Connected — waiting for participants/tracks. Audio '
        'plays automatically; video/screen tiles appear here.',
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth > 900
            ? 3
            : constraints.maxWidth > 560
                ? 2
                : 1;
        return GridView.count(
          crossAxisCount: cols,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 4 / 3.4,
          children: tiles,
        );
      },
    );
  }

  Widget _participantTile(lk.RemoteParticipant p, List<RtcMember> members) {
    final label = _participantLabel(p, members);
    final userId = _participantUserId(p, members);
    final videos = p.videoTrackPublications
        .where((pub) => pub.track != null && !pub.muted)
        .toList();
    final audios =
        p.audioTrackPublications.where((pub) => pub.track != null).toList();
    return Card(
      clipBehavior: Clip.antiAlias,
      color: p.isSpeaking ? const Color(0xFF3D2C55) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: videos.isEmpty
                ? Center(
                    child: userId != null && widget.avatarFor != null
                        ? widget.avatarFor!(userId, 36)
                        : const CircleAvatar(
                            radius: 36,
                            child: Icon(Icons.person, size: 36),
                          ),
                  )
                : Row(
                    children: [
                      for (final pub in videos)
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              lk.VideoTrackRenderer(
                                pub.track!,
                                fit: lk.VideoViewFit.contain,
                              ),
                              if (pub.source == lk.TrackSource.screenShareVideo)
                                const Positioned(
                                  left: 6,
                                  top: 6,
                                  child: Chip(
                                    label: Text(
                                      'Screen',
                                      style: TextStyle(fontSize: 11),
                                    ),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              children: [
                Icon(p.isSpeaking ? Icons.volume_up : Icons.person, size: 16),
                const SizedBox(width: 6),
                Expanded(child: Text(label, overflow: TextOverflow.ellipsis)),
                if (audios.any((a) => a.muted))
                  const Icon(Icons.mic_off, size: 16, color: Colors.grey),
              ],
            ),
          ),
          for (final pub in audios)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: TrackVolumeSlider(
                label: pub.source == lk.TrackSource.screenShareAudio
                    ? 'Screen audio'
                    : 'Voice',
                value: ctl.volumes['${p.identity}|${pub.source.name}'] ?? 1.0,
                onChanged: (v) => ctl.setVolume(
                  '${p.identity}|${pub.source.name}',
                  pub.track!,
                  v,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
