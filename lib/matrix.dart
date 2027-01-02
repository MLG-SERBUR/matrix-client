import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:app_links/app_links.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:url_launcher/url_launcher.dart';

// Real Matrix core, Dart HTTP implementation of MSC4186 simplified
// sliding sync (deployed unstable endpoint). Chosen over Rust FFI for
// this slice: no native build matrix, same code Windows/Android, and
// sliding-sync is a plain POST long-poll. Rust SDK remains the path
// when E2EE lands (Dart SDK has no sliding sync). Read-only: this
// client never sends events; composer is disabled in the UI.

class MxEvent {
  MxEvent(this.id, this.type, this.sender, this.ts, this.content,
      {this.stateKey, this.prevContent = const {}, this.redacted = false});
  final String id, type, sender;
  final int ts;
  final Map<String, dynamic> content;
  final String? stateKey;
  final Map<String, dynamic> prevContent;

  /// unsigned.redacted_because present: content is stripped.
  final bool redacted;
  String get body => (content['body'] ?? '') as String;
  String? get msgtype => content['msgtype'] as String?;
  String? get mxc => content['url'] as String?;
  Map<String, dynamic> get info =>
      (content['info'] as Map?)?.cast<String, dynamic>() ?? {};
  String? get filename => content['filename'] as String?;
  String? get posterMxc => info['thumbnail_url'] as String?;
  int? get mediaWidth => (info['w'] as num?)?.toInt();
  int? get mediaHeight => (info['h'] as num?)?.toInt();
  Map<String, dynamic> get thumbnailInfo =>
      (info['thumbnail_info'] as Map?)?.cast<String, dynamic>() ?? {};
  int? get posterWidth => (thumbnailInfo['w'] as num?)?.toInt() ?? mediaWidth;
  int? get posterHeight => (thumbnailInfo['h'] as num?)?.toInt() ?? mediaHeight;

  /// Poster box preserving aspect: fit within 420x320, never upscale
  /// past intrinsic size (a 376x78 clip stays 376x78, not cropped
  /// into a 420-wide banner).
  (double, double) get posterDisplaySize {
    final w = posterWidth, h = posterHeight;
    if (w == null || h == null || w <= 0 || h <= 0) return (420, 236);
    final scale = [420 / w, 320 / h, 1.0].reduce((a, b) => a < b ? a : b);
    return (w * scale, h * scale);
  }

  static String _local(String mxid) =>
      mxid.startsWith('@') ? mxid.substring(1).split(':').first : mxid;

  bool get isCallMember =>
      type == 'm.call.member' ||
      type == 'org.matrix.msc3401.call.member' ||
      type == 'm.rtc.member';

  /// Human timeline line for state/system events, null = hide entirely.
  /// Raw event types (m.room.member, call.member, ...) never render.
  String? get systemLabel {
    final who = _local(sender);
    if (type == 'm.room.member') {
      final membership = content['membership'] as String?;
      final prevMembership = prevContent['membership'] as String?;
      final name = (content['displayname'] as String?)?.trim();
      final shown = (name != null && name.isNotEmpty) ? name : who;
      if (membership == prevMembership && membership == 'join') {
        final prevName = (prevContent['displayname'] as String?)?.trim();
        if (name != prevName && name != null && name.isNotEmpty) {
          return '$who changed their display name to $name';
        }
        if (content['avatar_url'] != prevContent['avatar_url']) {
          return '$shown changed their avatar';
        }
        return null; // profile churn with no visible change
      }
      return switch (membership) {
        'join' => '$shown joined the room',
        'invite' => '$who invited ${_local(stateKey ?? '')} to the room',
        'leave' => prevMembership == 'invite'
            ? '${_local(stateKey ?? who)} declined the invite'
            : '$shown left the room',
        'ban' => '$who banned ${_local(stateKey ?? '')}',
        'knock' => '$shown knocked',
        _ => null,
      };
    }
    if (isCallMember) {
      final memberships = content['memberships'];
      final active = memberships is List
          ? memberships.isNotEmpty
          : content.isNotEmpty &&
              content['application'] != null &&
              content['expires_ts'] != 0;
      return active ? '$who joined the call' : '$who left the call';
    }
    if (type == 'm.room.pinned_events') {
      List<String> ids(Map<String, dynamic> c) =>
          ((c['pinned'] as List?) ?? []).whereType<String>().toList();
      final now = ids(content), before = ids(prevContent);
      final added = now.where((id) => !before.contains(id)).length;
      final removed = before.where((id) => !now.contains(id)).length;
      if (added > 0 && removed == 0) {
        return added == 1
            ? '$who pinned a message'
            : '$who pinned $added messages';
      }
      if (removed > 0 && added == 0) {
        return removed == 1
            ? '$who unpinned a message'
            : '$who unpinned $removed messages';
      }
      return null;
    }
    if (stateKey != null) {
      // Other state (name/topic/avatar/power levels/...): header and
      // room list already reflect it; no raw type line in timeline.
      return null;
    }
    return null;
  }

  bool get isSystemEvent =>
      type != 'm.room.message' && type != 'm.room.encrypted';
  bool get isMedia =>
      msgtype == 'm.image' ||
      msgtype == 'm.video' ||
      msgtype == 'm.file' ||
      msgtype == 'm.audio' ||
      msgtype == 'm.sticker';

  /// m.relates_to target + key, for m.reaction aggregation.
  String? get relatesToId {
    final rel = content['m.relates_to'];
    return rel is Map ? rel['event_id'] as String? : null;
  }

  String? get reactionKey {
    final rel = content['m.relates_to'];
    return rel is Map ? rel['key'] as String? : null;
  }

  bool get isReaction =>
      type == 'm.reaction' && relatesToId != null && reactionKey != null;

  /// Edited replacement content (m.new_content), if this is an edit.
  Map<String, dynamic>? get _newContent {
    final rel = content['m.relates_to'];
    if (rel is Map && rel['rel_type'] == 'm.replace') {
      final nc = content['m.new_content'];
      if (nc is Map) return nc.cast<String, dynamic>();
    }
    return null;
  }

  bool get edited => _newContent != null;

  /// Body as shown: edit replacement wins over the '* ...'
  /// fallback, and the rich-reply fallback quote ('> <@..> ...'
  /// lines before a blank line) is stripped — the reply quote
  /// renders separately (Elephano parity).
  String get displayBody {
    var text = (_newContent?['body'] as String?) ?? body;
    if (replyToId != null && text.startsWith('> ')) {
      final lines = text.split('\n');
      var i = 0;
      while (i < lines.length && lines[i].startsWith('>')) {
        i++;
      }
      if (i < lines.length && lines[i].trim().isEmpty) i++;
      text = lines.sublist(i).join('\n').trimLeft();
    }
    return text;
  }

  /// One-line label for previews/inbox/reply quotes: caption when
  /// there is one, else a media kind label, never a bare filename
  /// for image/video/audio/sticker.
  String get previewText {
    if (type == 'm.room.encrypted') return '🔒 Encrypted message';
    if (redacted) return 'Message deleted';
    final cap = caption;
    if (cap != null) return cap;
    return switch (msgtype) {
      'm.image' => '📷 Photo',
      'm.video' => '🎥 Video',
      'm.audio' => '🎵 Audio',
      'm.sticker' => 'Sticker',
      'm.file' => '📎 ${filename ?? body}',
      _ => displayBody,
    };
  }

  /// Caption text only: filename-as-body is not a caption.
  String? get caption {
    if (!isMedia) return displayBody.isEmpty ? null : displayBody;
    // Strip bridge/bot metadata lines, e.g.
    // "* Direct URL: https://.../clip.mp4 (0:44, 2.504 MiB, 376x78)".
    final cleaned = displayBody
        .split('\n')
        .where((line) =>
            !RegExp(r'^\s*\*?\s*Direct URL:\s*\S+', caseSensitive: false)
                .hasMatch(line))
        .join('\n')
        .trim();
    if (cleaned.isEmpty || cleaned == filename) return null;
    if (filename == null &&
        RegExp(r'^[^\s/]+\.[A-Za-z0-9]{2,5}$').hasMatch(cleaned)) {
      return null;
    }
    return cleaned;
  }

  /// Event id this message replies to (m.in_reply_to), if any.
  String? get replyToId {
    final rel = content['m.relates_to'];
    if (rel is Map) {
      final inReplyTo = rel['m.in_reply_to'];
      if (inReplyTo is Map) return inReplyTo['event_id'] as String?;
    }
    return null;
  }

  bool mentions(String userId) {
    final m = content['m.mentions'];
    if (m is Map && m['user_ids'] is List) {
      if ((m['user_ids'] as List).contains(userId)) return true;
    }
    // Plain-text fallbacks, as Elephano's local inbox scan does:
    // full MXID or @localpart.
    return body.contains(userId) || body.contains('@${_local(userId)}');
  }

  factory MxEvent.fromJson(Map<String, dynamic> j) => MxEvent(
        j['event_id'] as String? ?? '',
        j['type'] as String? ?? '',
        j['sender'] as String? ?? '',
        (j['origin_server_ts'] as num?)?.toInt() ?? 0,
        (j['content'] as Map?)?.cast<String, dynamic>() ?? {},
        stateKey: j['state_key'] as String?,
        prevContent: ((j['unsigned'] as Map?)?['prev_content'] as Map?)
                ?.cast<String, dynamic>() ??
            const {},
        redacted: (j['unsigned'] as Map?)?['redacted_because'] != null,
      );
}

/// One `m.space.child` state event: state_key is the child room id,
/// content carries `via` (servers to join through), optional
/// `suggested` and `order`. Empty content means the child was removed.
class MxSpaceChild {
  const MxSpaceChild(this.id,
      {this.via = const [], this.suggested = false, this.order});
  final String id;
  final List<String> via;
  final bool suggested;
  final String? order;
}

class MxRoom {
  MxRoom(this.id);
  final String id;
  String name = '';
  String? avatarMxc;
  String? topic;
  String? alias;

  /// Sticky: room type is immutable, and some subspaces (JuiceMC)
  /// carry no `type: m.space` in `m.room.create` — they are only
  /// recognizable from hierarchy `room_type` / `children_state` or
  /// from carrying `m.space.child` state. Once any of those says
  /// space, a later sync/hierarchy payload without the marker must
  /// not demote it back to an ordinary room.
  bool isSpace = false;

  /// Seen in sliding sync. Hierarchy may add unjoined rooms; those
  /// show inside their space, not Home (Elephano parity).
  bool joined = true;

  /// Member profile from `m.room.member` state, for sender avatars.
  final memberAvatars = <String, String>{};
  final memberNames = <String, String>{};

  /// Direct children from `m.space.child` state, keyed by child id.
  final spaceChildren = <String, MxSpaceChild>{};

  /// A room carrying space children is a space even if its
  /// `m.room.create` has not landed yet.
  bool get isSpaceRoom => isSpace || spaceChildren.isNotEmpty;
  bool encrypted = false;
  int notificationCount = 0;
  int highlightCount = 0;

  /// My m.read receipt event id from the sliding-sync receipts
  /// extension; drives inbox read state and jump-to-unread.
  String? readReceiptEventId;
  String? prevBatch;

  /// Pinned event ids from `m.room.pinned_events` state, in the
  /// order the state lists them. Read-only: this client never
  /// writes pin state.
  List<String> pinnedEventIds = [];

  /// Pinned events fetched singly for the pins panel, kept out of
  /// [events] so a preview fetch does not splice an old event into
  /// the timeline without its context. Jumping loads context.
  final pinnedCache = <String, MxEvent>{};
  MxEvent? eventById(String id) {
    for (final e in events) {
      if (e.id == id) return e;
    }
    return pinnedCache[id];
  }

  final events = <MxEvent>[];
  final _ids = <String>{};
  String get displayName => name.isNotEmpty ? name : (alias ?? id);
  int get lastTs => events.isEmpty ? 0 : events.last.ts;
  String get preview {
    for (final e in events.reversed) {
      if (e.type == 'm.room.message' || e.type == 'm.room.encrypted') {
        final who = memberNames[e.sender] ?? _local(e.sender);
        return '$who: ${e.previewText}';
      }
    }
    return topic ?? '';
  }

  /// Reactions aggregated by target event id: [(key, count)] in
  /// first-seen order (Elephano parity).
  Map<String, List<(String, int)>> get reactions {
    final byTarget = <String, Map<String, int>>{};
    for (final e in events) {
      if (!e.isReaction) continue;
      final counts = byTarget.putIfAbsent(e.relatesToId!, () => {});
      counts[e.reactionKey!] = (counts[e.reactionKey!] ?? 0) + 1;
    }
    return {
      for (final entry in byTarget.entries)
        entry.key: [for (final c in entry.value.entries) (c.key, c.value)],
    };
  }

  static String _local(String mxid) =>
      mxid.startsWith('@') ? mxid.substring(1).split(':').first : mxid;

  void addEvents(List<dynamic> raw, {bool prepend = false}) {
    final fresh = <MxEvent>[];
    for (final r in raw) {
      if (r is! Map) continue;
      final e = MxEvent.fromJson(r.cast<String, dynamic>());
      if (e.id.isEmpty || !_ids.add(e.id)) continue;
      fresh.add(e);
    }
    if (prepend) {
      events.insertAll(0, fresh);
    } else {
      // Stable merge by ts: List.sort is not stable, so same-ts
      // events could shuffle order on every sync.
      fresh.sort((a, b) => a.ts.compareTo(b.ts));
      final merged = <MxEvent>[];
      var i = 0, j = 0;
      while (i < events.length && j < fresh.length) {
        merged.add(events[i].ts <= fresh[j].ts ? events[i++] : fresh[j++]);
      }
      merged
        ..addAll(events.sublist(i))
        ..addAll(fresh.sublist(j));
      events
        ..clear()
        ..addAll(merged);
    }
  }
}

/// One entry from GET /_matrix/client/v3/notifications (the endpoint
/// Cinny's inbox uses via matrix-js-sdk), or a locally loaded mention
/// shaped the same way so the inbox can merge both sources.
class MxNotification {
  MxNotification({
    required this.roomId,
    required this.event,
    required this.read,
    required this.ts,
    this.actions = const [],
  });
  final String roomId;
  final MxEvent event;
  final bool read;

  /// Notification timestamp (ms); falls back to the event's own ts.
  final int ts;

  /// Raw push actions: strings ('notify', 'dont_notify') and tweak
  /// maps ({'set_tweak': 'highlight', 'value': true}, sound, ...).
  final List<dynamic> actions;

  String get key => '$roomId\u0000${event.id}';

  bool get highlight => actions.any(
      (a) => a is Map && a['set_tweak'] == 'highlight' && a['value'] != false);

  factory MxNotification.fromJson(Map<String, dynamic> j) {
    final event =
        MxEvent.fromJson((j['event'] as Map?)?.cast<String, dynamic>() ?? {});
    return MxNotification(
      roomId: j['room_id'] as String? ?? '',
      event: event,
      read: j['read'] as bool? ?? false,
      ts: (j['ts'] as num?)?.toInt() ?? event.ts,
      actions: (j['actions'] as List?) ?? const [],
    );
  }
}

class MxNotificationsPage {
  MxNotificationsPage(this.notifications, this.nextToken);
  final List<MxNotification> notifications;
  final String? nextToken;
}

/// Inbox list: server notifications merged with mentions already in
/// loaded timelines (which can be newer than the last server page),
/// deduped by room+event — the server entry wins, it carries the
/// real read flag — newest first.
List<MxNotification> mergeNotifications(
    List<MxNotification> server, Iterable<MxRoom> rooms, String userId) {
  final byKey = <String, MxNotification>{};
  for (final n in server) {
    if (n.roomId.isEmpty || n.event.id.isEmpty) continue;
    byKey.putIfAbsent(n.key, () => n);
  }
  if (userId.isNotEmpty) {
    for (final r in rooms) {
      final mine = {
        for (final e in r.events)
          if (e.sender == userId) e.id,
      };
      // Read state: my read receipt when known, else the same
      // unread-tail approximation as the timeline divider.
      final receiptAt = r.readReceiptEventId == null
          ? -1
          : r.events.indexWhere((e) => e.id == r.readReceiptEventId);
      final unreadStart = r.events.length - r.notificationCount;
      for (var i = 0; i < r.events.length; i++) {
        final e = r.events[i];
        if (e.sender == userId || e.type != 'm.room.message') continue;
        final isReplyToMe = e.replyToId != null && mine.contains(e.replyToId);
        if (!isReplyToMe && !e.mentions(userId)) continue;
        final n = MxNotification(
          roomId: r.id,
          event: e,
          read: receiptAt >= 0 ? i <= receiptAt : i < unreadStart,
          ts: e.ts,
          actions: const [
            'notify',
            {'set_tweak': 'highlight', 'value': true},
          ],
        );
        byKey.putIfAbsent(n.key, () => n);
      }
    }
  }
  return byKey.values.toList()..sort((a, b) => b.ts.compareTo(a.ts));
}

class Session {
  Session({
    required this.baseUrl,
    required this.accessToken,
    this.refreshToken,
    this.clientId = '',
    required this.deviceId,
    this.tokenEndpoint = '',
    this.revocationEndpoint,
    this.userId = '',
    this.expiresAt = 0,
  });
  String baseUrl, accessToken, clientId, deviceId, tokenEndpoint, userId;
  String? refreshToken, revocationEndpoint;
  int expiresAt;
  Map<String, dynamic> toJson() => {
        'baseUrl': baseUrl,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'clientId': clientId,
        'deviceId': deviceId,
        'tokenEndpoint': tokenEndpoint,
        'revocationEndpoint': revocationEndpoint,
        'userId': userId,
        'expiresAt': expiresAt,
      };
  factory Session.fromJson(Map<String, dynamic> j) => Session(
        baseUrl: j['baseUrl'] as String,
        accessToken: j['accessToken'] as String,
        refreshToken: j['refreshToken'] as String?,
        clientId: j['clientId'] as String? ?? '',
        deviceId: j['deviceId'] as String? ?? '',
        tokenEndpoint: j['tokenEndpoint'] as String? ?? '',
        revocationEndpoint: j['revocationEndpoint'] as String?,
        userId: j['userId'] as String? ?? '',
        expiresAt: (j['expiresAt'] as num?)?.toInt() ?? 0,
      );
}

typedef MatrixRequest = Future<dynamic> Function(String method, Uri uri,
    {Object? json, Map<String, String>? form, bool auth});
typedef MediaBytesRequest = Future<Uint8List> Function(Uri uri,
    {required bool auth});

class MatrixClient {
  MatrixClient(
      {FlutterSecureStorage? storage,
      MatrixRequest? request,
      MediaBytesRequest? mediaRequest})
      : _storage = storage ?? const FlutterSecureStorage(),
        _requestOverride = request,
        _mediaRequestOverride = mediaRequest;
  final FlutterSecureStorage _storage;
  final MatrixRequest? _requestOverride;
  final MediaBytesRequest? _mediaRequestOverride;
  final _mediaCache = <String, Future<Uint8List>>{};
  final _http = HttpClient();
  Session? session;
  final rooms = <String, MxRoom>{};
  String? _pos;
  bool _running = false;
  bool autoSync = true;
  String? selectedRoomId;

  /// Null = Home (all rooms). Set = room list filtered to this space.
  String? selectedSpaceId;

  /// Direct-child subspace probes already run or in flight, by
  /// child room id. A completed probe is a cached verdict (space
  /// or ordinary), so reopening a space does not re-probe rooms
  /// it already classified; joining a probed room evicts it.
  final _childProbes = <String, Future<void>>{};

  /// Unclassified direct children probed per hierarchy load.
  /// Ordinary rooms are indistinguishable from an untyped
  /// subspace before probing, so the cap bounds the request
  /// burst on opening a large space; the cache keeps progress,
  /// and the next load probes the next batch.
  static const childProbeCap = 20;

  final changes = StreamController<void>.broadcast();
  String? lastError;

  /// Last successful sliding sync, for the status line
  /// (syncing… -> synced HH:mm, Elephano parity).
  DateTime? lastSyncAt;

  static int _byRecency(MxRoom a, MxRoom b) {
    final byTs = b.lastTs.compareTo(a.lastTs);
    return byTs != 0
        ? byTs
        : a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
  }

  /// Home: every joined non-space room, most recent first.
  List<MxRoom> get roomList =>
      rooms.values.where((r) => r.joined && !r.isSpaceRoom).toList()
        ..sort(_byRecency);

  /// Rail: every joined space in tree order (see [spaceTree]).
  List<MxRoom> get spaces => [for (final (space, _) in spaceTree()) space];

  /// Space tree for the rail (Elephano parity): alphabetical
  /// roots, nested subspaces under their parent, each space once,
  /// cycle leftovers appended as roots.
  List<(MxRoom, int)> spaceTree() {
    final all = rooms.values.where((r) => r.joined && r.isSpaceRoom).toList()
      ..sort((a, b) =>
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()));
    final nested = <String>{
      for (final sp in all)
        for (final childId in sp.spaceChildren.keys)
          if (rooms[childId]?.joined == true &&
              (rooms[childId]?.isSpaceRoom ?? false))
            childId,
    };
    final result = <(MxRoom, int)>[];
    final visited = <String>{};
    void visit(MxRoom space, int depth) {
      if (!visited.add(space.id)) return;
      result.add((space, depth));
      for (final child in childSpacesOf(space.id)) {
        if (child.joined) visit(child, depth + 1);
      }
    }

    for (final sp in all.where((sp) => !nested.contains(sp.id))) {
      visit(sp, 0);
    }
    for (final sp in all) {
      visit(sp, 0);
    }
    return result;
  }

  /// Unread total under a space, for the rail badge.
  int spaceUnread(String spaceId) => descendantRoomIds(spaceId)
      .fold(0, (sum, id) => sum + (rooms[id]?.notificationCount ?? 0));

  /// Parent space of [spaceId] from known `m.space.child` state,
  /// for back-to-parent when the subspace was picked from the rail
  /// rather than drilled into. Joined parents win; name breaks ties
  /// so the target is stable. Null = no known parent (back = Home).
  MxRoom? parentSpaceOf(String spaceId) {
    final parents = rooms.values
        .where((r) =>
            r.id != spaceId &&
            r.isSpaceRoom &&
            r.spaceChildren.containsKey(spaceId))
        .toList()
      ..sort((a, b) {
        if (a.joined != b.joined) return a.joined ? -1 : 1;
        return a.displayName
            .toLowerCase()
            .compareTo(b.displayName.toLowerCase());
      });
    return parents.isEmpty ? null : parents.first;
  }

  /// Direct child spaces of [spaceId]: `order` hint first
  /// (lexicographic, unordered after), then name (Elephano parity).
  List<MxRoom> childSpacesOf(String spaceId) {
    final parent = rooms[spaceId];
    if (parent == null) return const [];
    final children = parent.spaceChildren.values
        .where((ch) => rooms[ch.id]?.isSpaceRoom ?? false)
        .toList()
      ..sort((a, b) {
        final byOrder = (a.order ?? '~').compareTo(b.order ?? '~');
        if (byOrder != 0) return byOrder;
        return rooms[a.id]!
            .displayName
            .toLowerCase()
            .compareTo(rooms[b.id]!.displayName.toLowerCase());
      });
    return [for (final ch in children) rooms[ch.id]!];
  }

  /// Every non-space room under [spaceId], recursing into nested
  /// spaces. Suggested children count the same as any other joined
  /// child; children we have not joined/loaded are skipped. Cycles
  /// in the hierarchy cannot loop this.
  Set<String> descendantRoomIds(String spaceId) {
    final result = <String>{};
    final visitedSpaces = <String>{};
    final stack = [spaceId];
    while (stack.isNotEmpty) {
      final id = stack.removeLast();
      if (!visitedSpaces.add(id)) continue;
      final space = rooms[id];
      if (space == null) continue;
      for (final child in space.spaceChildren.values) {
        final room = rooms[child.id];
        if (room == null) continue;
        if (room.isSpaceRoom) {
          stack.add(child.id);
        } else {
          result.add(child.id);
        }
      }
    }
    return result;
  }

  /// Rooms to show for [spaceId] (null = Home = all rooms), most
  /// recent first like [roomList].
  List<MxRoom> roomsForSpace(String? spaceId) {
    if (spaceId == null) return roomList;
    final ids = descendantRoomIds(spaceId);
    return rooms.values
        .where((r) => ids.contains(r.id) && !r.isSpaceRoom)
        .toList()
      ..sort(_byRecency);
  }

  Future<dynamic> _req(String method, Uri uri,
      {Object? json, Map<String, String>? form, bool auth = true}) async {
    if (_requestOverride != null) {
      return _requestOverride(method, uri, json: json, form: form, auth: auth);
    }
    final req = await _http.openUrl(method, uri);
    req.headers.set('accept', 'application/json');
    if (auth && session != null) {
      req.headers.set('authorization', 'Bearer ${session!.accessToken}');
    }
    if (json != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(json));
    } else if (form != null) {
      req.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      req.write(Uri(queryParameters: form).query);
    }
    final res = await req.close();
    final text = await utf8.decoder.bind(res).join();
    if (res.statusCode == 401 && auth && session?.refreshToken != null) {
      await _refresh();
      return _req(method, uri, json: json, form: form, auth: auth);
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      String detail = text;
      try {
        final j = jsonDecode(text);
        if (j is Map && j['error'] is String) {
          detail = j['errcode'] == null
              ? j['error'] as String
              : '${j['errcode']}: ${j['error']}';
        }
      } catch (_) {}
      throw Exception('HTTP ${res.statusCode}: $detail');
    }
    return text.isEmpty ? null : jsonDecode(text);
  }

  Future<void> restore() async {
    final raw = await _storage.read(key: 'eleflant_session');
    if (raw == null) return;
    session = Session.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    if (session!.expiresAt > 0 &&
        DateTime.now().millisecondsSinceEpoch > session!.expiresAt &&
        session!.refreshToken != null) {
      await _refresh();
    }
  }

  Future<void> _save() => _storage.write(
      key: 'eleflant_session', value: jsonEncode(session!.toJson()));

  Future<void> _refresh() async {
    final s = session!;
    final Map<String, dynamic> j;
    if (s.tokenEndpoint.isNotEmpty) {
      j = await _req('POST', Uri.parse(s.tokenEndpoint), auth: false, form: {
        'grant_type': 'refresh_token',
        'refresh_token': s.refreshToken!,
        'client_id': s.clientId,
      }) as Map<String, dynamic>;
    } else {
      j = await _req(
          'POST', Uri.parse('${s.baseUrl}/_matrix/client/v3/refresh'),
          auth: false,
          json: {'refresh_token': s.refreshToken}) as Map<String, dynamic>;
    }
    s.accessToken = j['access_token'] as String;
    if (j['refresh_token'] is String) s.refreshToken = j['refresh_token'];
    final expiresMs = (j['expires_in_ms'] as num?)?.toInt() ??
        ((j['expires_in'] as num?)?.toInt() ?? 300) * 1000;
    s.expiresAt = DateTime.now().millisecondsSinceEpoch + expiresMs;
    await _save();
  }

  String _rand(int bytes) {
    final r = Random.secure();
    return base64Url
        .encode(List.generate(bytes, (_) => r.nextInt(256)))
        .replaceAll('=', '');
  }

  Future<String> discoverHomeserver(String server) async {
    var base = server.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) throw Exception('Enter a homeserver');
    if (!base.startsWith('http://') && !base.startsWith('https://')) {
      base = 'https://$base';
    }
    try {
      final wk = await _req('GET', Uri.parse('$base/.well-known/matrix/client'),
          auth: false) as Map<String, dynamic>;
      final discovered = ((wk['m.homeserver'] as Map?)?['base_url'] as String?)
          ?.replaceAll(RegExp(r'/+$'), '');
      if (discovered != null && discovered.isNotEmpty) base = discovered;
    } catch (_) {/* base may already be the client URL */}
    return base;
  }

  /// Regular Matrix username/password login (m.login.password).
  Future<void> loginPassword(
      String server, String username, String password) async {
    final user = username.trim();
    if (user.isEmpty) throw Exception('Enter your username');
    if (password.isEmpty) throw Exception('Enter your password');
    var serverName = server.trim();
    if (user.startsWith('@') && user.contains(':')) {
      serverName = user.substring(user.indexOf(':') + 1);
    }
    final base = await discoverHomeserver(serverName);
    try {
      final flows = await _req(
              'GET', Uri.parse('$base/_matrix/client/v3/login'), auth: false)
          as Map<String, dynamic>;
      final offered = ((flows['flows'] as List?) ?? [])
          .whereType<Map>()
          .map((f) => f['type'])
          .toSet();
      if (offered.isNotEmpty && !offered.contains('m.login.password')) {
        throw Exception(
            'This homeserver does not offer password sign-in. Use SSO.');
      }
      final j = await _req('POST', Uri.parse('$base/_matrix/client/v3/login'),
          auth: false,
          json: {
            'type': 'm.login.password',
            'identifier': {'type': 'm.id.user', 'user': user},
            'password': password,
            'initial_device_display_name': 'Eleflant',
          }) as Map<String, dynamic>;
      final token = j['access_token'] as String?;
      if (token == null || token.isEmpty) {
        throw Exception('Sign-in failed: homeserver returned no token');
      }
      final expiresMs = (j['expires_in_ms'] as num?)?.toInt();
      session = Session(
        baseUrl: base,
        accessToken: token,
        refreshToken: j['refresh_token'] as String?,
        deviceId: j['device_id'] as String? ?? '',
        userId: j['user_id'] as String? ?? '',
        expiresAt: expiresMs == null
            ? 0
            : DateTime.now().millisecondsSinceEpoch + expiresMs,
      );
      await _save();
    } catch (e) {
      final msg = '$e';
      if (msg.contains('M_FORBIDDEN') || msg.contains('HTTP 403')) {
        throw Exception('Invalid username or password');
      }
      if (msg.contains('M_LIMIT_EXCEEDED') || msg.contains('HTTP 429')) {
        throw Exception('Too many sign-in attempts. Try again later.');
      }
      if (msg.startsWith('Exception: ')) {
        throw Exception(msg.substring('Exception: '.length));
      }
      rethrow;
    }
  }

  /// OIDC authorization-code + PKCE against MAS (matrix.org SSO).
  /// Windows/Linux: loopback redirect. Android: eleflant:// scheme.
  Future<void> login(String server) async {
    final base = await discoverHomeserver(server);
    final meta = await _req(
        'GET', Uri.parse('$base/_matrix/client/v1/auth_metadata'),
        auth: false) as Map<String, dynamic>;
    final isAndroid = Platform.isAndroid;
    final redirect = isAndroid
        ? 'eleflant://callback'
        : 'http://127.0.0.1/callback'; // registered port-less (RFC 8252)
    final reg = await _req(
        'POST', Uri.parse(meta['registration_endpoint'] as String),
        auth: false,
        json: {
          'client_name': 'Eleflant',
          'client_uri': 'https://github.com/MLG-SERBUR/matrix-client',
          'application_type': 'native',
          'token_endpoint_auth_method': 'none',
          'redirect_uris': [redirect],
          'grant_types': ['authorization_code', 'refresh_token'],
          'response_types': ['code'],
        }) as Map<String, dynamic>;
    final clientId = reg['client_id'] as String;
    final deviceId = List.generate(
        10,
        (_) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'[
            Random.secure().nextInt(36)]).join();
    final verifier = _rand(32);
    final challenge = base64Url
        .encode(sha256.convert(utf8.encode(verifier)).bytes)
        .replaceAll('=', '');
    final state = _rand(16);

    HttpServer? server_;
    var actualRedirect = redirect;
    Future<Uri> callbackFuture;
    if (isAndroid) {
      callbackFuture = AppLinks()
          .uriLinkStream
          .firstWhere((u) => u.scheme == 'eleflant')
          .timeout(const Duration(minutes: 5));
    } else {
      server_ = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      actualRedirect = 'http://127.0.0.1:${server_.port}/callback';
      callbackFuture = server_.first.then((req) async {
        req.response
          ..headers.contentType = ContentType.html
          ..write('<h2>Eleflant signed in. You can close this tab.</h2>');
        await req.response.close();
        return req.uri;
      }).timeout(const Duration(minutes: 5));
    }
    final authUri = Uri.parse(meta['authorization_endpoint'] as String)
        .replace(queryParameters: {
      'response_type': 'code',
      'response_mode': 'query',
      'client_id': clientId,
      'redirect_uri': actualRedirect,
      'scope': 'urn:matrix:client:api:* urn:matrix:client:device:$deviceId',
      'state': state,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
    });
    if (!await launchUrl(authUri, mode: LaunchMode.externalApplication)) {
      throw Exception('Could not open browser for sign-in');
    }
    final callback = await callbackFuture;
    await server_?.close(force: true);
    if (callback.queryParameters['state'] != state) {
      throw Exception('Sign-in state mismatch');
    }
    final code = callback.queryParameters['code'];
    if (code == null) {
      throw Exception(
          'Sign-in failed: ${callback.queryParameters['error'] ?? 'no code'}');
    }
    final tok = await _req('POST', Uri.parse(meta['token_endpoint'] as String),
        auth: false,
        form: {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': actualRedirect,
          'client_id': clientId,
          'code_verifier': verifier,
        }) as Map<String, dynamic>;
    session = Session(
      baseUrl: base,
      accessToken: tok['access_token'] as String,
      refreshToken: tok['refresh_token'] as String?,
      clientId: clientId,
      deviceId: deviceId,
      tokenEndpoint: meta['token_endpoint'] as String,
      revocationEndpoint: meta['revocation_endpoint'] as String?,
      expiresAt: DateTime.now().millisecondsSinceEpoch +
          ((tok['expires_in'] as num?)?.toInt() ?? 300) * 1000,
    );
    final who =
        await _req('GET', Uri.parse('$base/_matrix/client/v3/account/whoami'))
            as Map<String, dynamic>;
    session!.userId = who['user_id'] as String? ?? '';
    await _save();
  }

  Future<void> logout() async {
    stopSync();
    final s = session;
    if (s?.revocationEndpoint != null) {
      try {
        await _req('POST', Uri.parse(s!.revocationEndpoint!),
            auth: false,
            form: {
              'token': s.refreshToken ?? s.accessToken,
              'client_id': s.clientId,
            });
      } catch (_) {}
    } else if (s != null) {
      try {
        await _req('POST', Uri.parse('${s.baseUrl}/_matrix/client/v3/logout'),
            json: const <String, dynamic>{});
      } catch (_) {}
    }
    session = null;
    _mediaCache.clear();
    _childProbes.clear();
    rooms.clear();
    selectedRoomId = null;
    selectedSpaceId = null;
    lastError = null;
    lastSyncAt = null;
    _pos = null;
    await _storage.delete(key: 'eleflant_session');
    changes.add(null);
  }

  static const _requiredState = [
    ['m.room.name', ''],
    ['m.room.avatar', ''],
    ['m.room.topic', ''],
    ['m.room.create', ''],
    ['m.room.encryption', ''],
    ['m.room.canonical_alias', ''],
    ['m.room.pinned_events', ''],
    ['m.room.member', r'$LAZY'],
    // Every space child, so the hierarchy can filter the room list.
    // '*' = all state keys (each child room id is a state key).
    ['m.space.child', '*'],
  ];

  Map<String, dynamic> syncRequest() {
    // Subscribe to the open room and the selected space: the space
    // subscription delivers its m.space.child state even when the
    // space falls outside the list range.
    final subscriptions = <String, dynamic>{
      if (selectedSpaceId != null)
        selectedSpaceId!: {
          'timeline_limit': 20,
          'required_state': _requiredState,
        },
      if (selectedRoomId != null)
        selectedRoomId!: {
          'timeline_limit': 50,
          'required_state': _requiredState,
        },
    };
    return {
      'conn_id': 'eleflant',
      'lists': {
        'all': {
          'ranges': [
            [0, 199]
          ],
          'sort': ['by_recency', 'by_name'],
          'timeline_limit': 20,
          'required_state': _requiredState,
        }
      },
      if (subscriptions.isNotEmpty) 'room_subscriptions': subscriptions,
      'extensions': {
        'receipts': {'enabled': true},
      },
    };
  }

  String _roomSignature(MxRoom r) => [
        r.name,
        r.avatarMxc,
        r.topic,
        r.alias,
        r.isSpace,
        r.joined,
        r.encrypted,
        r.notificationCount,
        r.highlightCount,
        r.readReceiptEventId,
        r.prevBatch,
        r.events.length,
        r.events.isEmpty ? '' : r.events.last.id,
        for (final ch in r.spaceChildren.values) '${ch.id}:${ch.order}',
        for (final m in r.memberAvatars.entries) '${m.key}=${m.value}',
        for (final m in r.memberNames.entries) '${m.key}=${m.value}',
      ].join('|');

  void applySync(Map<String, dynamic> j) {
    _pos = j['pos'] as String? ?? _pos;
    // Heartbeat sync with no visible change touches nothing:
    // emitting here rebuilds the whole shell (flicker).
    final before = {
      for (final entry in rooms.entries) entry.key: _roomSignature(entry.value),
    };
    final rawRooms = (j['rooms'] as Map?) ?? {};
    rawRooms.forEach((id, raw) {
      if (raw is! Map) return;
      final roomId = id as String;
      final r = rooms.putIfAbsent(roomId, () => MxRoom(roomId));
      if (!r.joined) {
        // Joining can expose state a cached probe verdict could
        // not see (e.g. a forbidden unjoined subspace); re-probe
        // it on the next parent load.
        _childProbes.remove(roomId);
        r.joined = true;
      }
      final m = raw.cast<String, dynamic>();
      if (m['name'] is String) r.name = m['name'];
      if (m['avatar'] is String) r.avatarMxc = m['avatar'];
      r.notificationCount =
          (m['notification_count'] as num?)?.toInt() ?? r.notificationCount;
      r.highlightCount =
          (m['highlight_count'] as num?)?.toInt() ?? r.highlightCount;
      if (m['prev_batch'] is String) r.prevBatch = m['prev_batch'];
      for (final s in (m['required_state'] as List?) ?? []) {
        if (s is Map) _applyState(r, s.cast<String, dynamic>());
      }
      final timeline = (m['timeline'] as List?) ?? [];
      // State events in the timeline (a child added/removed, a
      // rename, ...) update the room the same way required_state
      // does, in timeline order so the latest wins.
      for (final s in timeline) {
        if (s is Map && s['state_key'] != null) {
          _applyState(r, s.cast<String, dynamic>());
        }
      }
      r.addEvents(timeline);
    });
    final receipts =
        ((j['extensions'] as Map?)?['receipts'] as Map?)?['rooms'] as Map?;
    receipts?.forEach((id, raw) {
      final room = rooms[id];
      if (room == null || raw is! Map) return;
      final mine = raw[session?.userId];
      if (mine is! Map) return;
      for (final kind in ['m.read', 'm.read.private']) {
        final eid = (mine[kind] as Map?)?['event_id'];
        if (eid is String) room.readReceiptEventId = eid;
      }
    });
    final changed = rooms.length != before.length ||
        rooms.entries.any((e) => before[e.key] != _roomSignature(e.value));
    if (changed) changes.add(null);
  }

  void _applyState(MxRoom r, Map<String, dynamic> s) {
    final c = (s['content'] as Map?)?.cast<String, dynamic>() ?? {};
    switch (s['type']) {
      case 'm.room.name':
        r.name = c['name'] as String? ?? '';
      case 'm.room.avatar':
        final url = c['url'] as String?;
        r.avatarMxc = (url == null || url.isEmpty) ? null : url;
      case 'm.room.topic':
        r.topic = c['topic'] as String?;
      case 'm.room.create':
        // Sticky (see MxRoom.isSpace): an untyped create must not
        // demote a subspace hierarchy already classified.
        if (c['type'] == 'm.space') r.isSpace = true;
      case 'm.room.encryption':
        r.encrypted = c['algorithm'] != null;
      case 'm.room.canonical_alias':
        r.alias = c['alias'] as String?;
      case 'm.room.pinned_events':
        // Latest state wins outright (required_state and timeline
        // both land here); empty/missing list = no pins. Dedupe,
        // keep state order.
        final seen = <String>{};
        r.pinnedEventIds = [
          for (final id in (c['pinned'] as List?) ?? [])
            if (id is String && id.isNotEmpty && seen.add(id)) id,
        ];
      case 'm.room.member':
        final userId = s['state_key'] as String?;
        if (userId == null || userId.isEmpty) return;
        final avatar = c['avatar_url'] as String?;
        if (avatar == null || avatar.isEmpty) {
          r.memberAvatars.remove(userId);
        } else {
          r.memberAvatars[userId] = avatar;
        }
        final display = c['displayname'] as String?;
        if (display == null || display.isEmpty) {
          r.memberNames.remove(userId);
        } else {
          r.memberNames[userId] = display;
        }
      case 'm.space.child':
        // Only spaces carry m.space.child state, so its presence
        // (sync required_state/timeline, or hierarchy
        // children_state) classifies the room as a space even when
        // m.room.create has no type and every child was removed.
        r.isSpace = true;
        final childId = s['state_key'] as String?;
        if (childId == null || childId.isEmpty) return;
        final via = ((c['via'] as List?) ?? [])
            .whereType<String>()
            .where((v) => v.isNotEmpty)
            .toList();
        if (c.isEmpty) {
          // Removed child. A child with no `via` still counts:
          // hierarchy/sync proved the parent-child link, and
          // dropping it hid JuiceMC's rooms from the filter.
          r.spaceChildren.remove(childId);
        } else {
          r.spaceChildren[childId] = MxSpaceChild(
            childId,
            via: via,
            suggested: c['suggested'] == true,
            order: c['order'] as String?,
          );
        }
    }
  }

  /// Space children via /hierarchy (Elephano parity): sliding sync
  /// only returns the first 200 rooms by recency, so a space's
  /// rooms may be missing locally. Server recurses into subspaces;
  /// populates name/avatar/topic/type and every space's direct
  /// children (children_state). Unjoined rooms found here show
  /// inside their space, not Home.
  ///
  /// Then probes unclassified direct children (see
  /// [_probeUnclassifiedChildren]): the server only recurses
  /// into rooms typed `m.space`, so an untyped subspace's entry
  /// here carries neither `room_type` nor `children_state` and
  /// looks like an ordinary room until probed as hierarchy root.
  Future<bool> loadSpaceHierarchy(String spaceId) async {
    final any = await _fetchHierarchy(spaceId, limit: 100, pages: 10);
    if (any) changes.add(null);
    await _probeUnclassifiedChildren(spaceId);
    return any;
  }

  /// One hierarchy walk rooted at [spaceId], up to [pages] pages
  /// of [limit] rooms. [maxDepth] 1 = root plus its direct
  /// children, root still carrying its `children_state`.
  Future<bool> _fetchHierarchy(String spaceId,
      {required int limit, required int pages, int? maxDepth}) async {
    final s = session!;
    String? from;
    var any = false;
    for (var page = 0; page < pages; page++) {
      final uri = Uri.parse(
              '${s.baseUrl}/_matrix/client/v1/rooms/${Uri.encodeComponent(spaceId)}/hierarchy')
          .replace(queryParameters: {
        'limit': '$limit',
        if (maxDepth != null) 'max_depth': '$maxDepth',
        if (from != null) 'from': from,
      });
      final j = await _req('GET', uri) as Map<String, dynamic>;
      for (final item in (j['rooms'] as List?) ?? []) {
        if (item is! Map) continue;
        final m = item.cast<String, dynamic>();
        final id = m['room_id'] as String?;
        if (id == null || id.isEmpty) continue;
        final room = rooms.putIfAbsent(id, () => MxRoom(id)..joined = false);
        if (m['name'] is String && (m['name'] as String).isNotEmpty) {
          room.name = m['name'] as String;
        }
        if (m['avatar_url'] is String &&
            (m['avatar_url'] as String).isNotEmpty) {
          room.avatarMxc = m['avatar_url'] as String;
        }
        if (m['topic'] is String && (m['topic'] as String).isNotEmpty) {
          room.topic = m['topic'] as String;
        }
        if (m['canonical_alias'] is String) {
          room.alias = m['canonical_alias'] as String;
        }
        // Classify from hierarchy alone: room_type m.space, or a
        // children_state carrying m.space.child entries (via
        // _applyState). Neither demotes a known space when absent
        // — a nested subspace entry may omit both on later pages.
        if (m['room_type'] == 'm.space') room.isSpace = true;
        for (final child in (m['children_state'] as List?) ?? []) {
          if (child is Map && child['type'] == 'm.space.child') {
            _applyState(room, child.cast<String, dynamic>());
          }
        }
        any = true;
      }
      from = j['next_batch'] as String?;
      if (from == null || from.isEmpty) break;
    }
    return any;
  }

  /// Classify direct children of [spaceId] that neither sync nor
  /// the parent hierarchy proved are spaces: probe each as
  /// hierarchy root (`max_depth=1`, one page), where its own
  /// `children_state` / `room_type` classifies an untyped
  /// subspace and populates its direct children for drill-in.
  /// An ordinary room's probe returns just itself.
  ///
  /// Capped at [childProbeCap] new probes per load, in child
  /// order; verdicts are cached in [_childProbes], so the next
  /// load resumes with the next batch instead of re-probing.
  /// A failed probe never fails the load: 403 (unjoined, not
  /// peekable) is a cached ordinary verdict, other failures
  /// retry next load, and rate-limiting stops the batch.
  Future<void> _probeUnclassifiedChildren(String spaceId) async {
    final parent = rooms[spaceId];
    if (parent == null) return;
    final children = parent.spaceChildren.values
        .where(
            (ch) => ch.id != spaceId && !(rooms[ch.id]?.isSpaceRoom ?? false))
        .toList()
      ..sort((a, b) {
        final byOrder = (a.order ?? '~').compareTo(b.order ?? '~');
        if (byOrder != 0) return byOrder;
        return (rooms[a.id]?.displayName ?? a.id)
            .toLowerCase()
            .compareTo((rooms[b.id]?.displayName ?? b.id).toLowerCase());
      });
    var probed = 0;
    for (final child in children) {
      // An earlier probe in this batch may have classified it
      // (shared child of two subspaces).
      if (rooms[child.id]?.isSpaceRoom ?? false) continue;
      final cached = _childProbes[child.id];
      if (cached != null) {
        // Verdict cached, or a concurrent load is probing it:
        // wait for that instead of issuing a duplicate request.
        try {
          await cached;
        } catch (_) {/* verdict handling is the owner's */}
        continue;
      }
      if (probed >= childProbeCap) break;
      probed++;
      final probe = _fetchHierarchy(child.id, limit: 100, pages: 1, maxDepth: 1)
          .then((_) {});
      _childProbes[child.id] = probe;
      try {
        await probe;
      } catch (e) {
        final msg = '$e';
        if (msg.contains('429') || msg.contains('M_LIMIT_EXCEEDED')) {
          // Rate limited: remaining probes would fail too. Keep
          // cached progress; the next load resumes the batch.
          _childProbes.remove(child.id);
          break;
        }
        if (!msg.contains('403') && !msg.contains('M_FORBIDDEN')) {
          _childProbes.remove(child.id); // transient: retry later
        }
        continue;
      }
      if (rooms[child.id]?.isSpaceRoom ?? false) {
        // Subspace row / rail entry appears as soon as its probe
        // lands, not after the whole batch.
        changes.add(null);
      }
    }
  }

  Future<void> syncOnce({int timeoutMs = 0}) async {
    final s = session!;
    final uri = Uri.parse(
            '${s.baseUrl}/_matrix/client/unstable/org.matrix.simplified_msc3575/sync')
        .replace(queryParameters: {
      if (_pos != null) 'pos': _pos!,
      'timeout': '$timeoutMs',
    });
    final j =
        await _req('POST', uri, json: syncRequest()) as Map<String, dynamic>;
    applySync(j);
    lastSyncAt = DateTime.now();
    lastError = null;
  }

  /// Returns how many events were added; prevBatch clears at the
  /// start of history so the UI can stop offering Load older.
  Future<int> loadOlder(MxRoom room) async {
    if (room.prevBatch == null) return 0;
    final s = session!;
    final uri = Uri.parse(
            '${s.baseUrl}/_matrix/client/v3/rooms/${Uri.encodeComponent(room.id)}/messages')
        .replace(queryParameters: {
      'dir': 'b',
      'from': room.prevBatch!,
      'limit': '50',
    });
    final j = await _req('GET', uri) as Map<String, dynamic>;
    final chunk = ((j['chunk'] as List?) ?? []).reversed.toList();
    final beforeCount = room.events.length;
    room.addEvents(chunk, prepend: true);
    room.prevBatch = j['end'] as String?;
    final added = room.events.length - beforeCount;
    if (added == 0) room.prevBatch = null;
    changes.add(null);
    return added;
  }

  /// GET /_matrix/client/v3/notifications, as Cinny's inbox does:
  /// limit 24 per page, only=highlight for mentions-only, paginate
  /// with the previous page's next_token passed back as `from`.
  Future<MxNotificationsPage> fetchNotifications(
      {bool onlyHighlight = false, int limit = 24, String? from}) async {
    final s = session!;
    final uri = Uri.parse('${s.baseUrl}/_matrix/client/v3/notifications')
        .replace(queryParameters: {
      if (onlyHighlight) 'only': 'highlight',
      'limit': '$limit',
      if (from != null) 'from': from,
    });
    final j = await _req('GET', uri) as Map<String, dynamic>;
    var next = j['next_token'] as String?;
    // A token repeating the one just used would page forever.
    if (next == null || next.isEmpty || next == from) next = null;
    return MxNotificationsPage(
      [
        for (final n in (j['notifications'] as List?) ?? [])
          if (n is Map) MxNotification.fromJson(n.cast<String, dynamic>()),
      ],
      next,
    );
  }

  /// Fetch an event plus surrounding context into its room, for
  /// jumping to a notification whose event is not loaded yet.
  /// Creates the room shell if sliding sync has not delivered it.
  Future<MxRoom> fetchEventContext(String roomId, String eventId,
      {int limit = 20}) async {
    final s = session!;
    final uri = Uri.parse(
            '${s.baseUrl}/_matrix/client/v3/rooms/${Uri.encodeComponent(roomId)}'
            '/context/${Uri.encodeComponent(eventId)}')
        .replace(queryParameters: {'limit': '$limit'});
    final j = await _req('GET', uri) as Map<String, dynamic>;
    final room = rooms.putIfAbsent(roomId, () => MxRoom(roomId));
    final wasEmpty = room.events.isEmpty;
    room.addEvents([
      ...((j['events_before'] as List?) ?? []),
      if (j['event'] is Map) j['event'],
      ...((j['events_after'] as List?) ?? []),
    ]);
    // Paging older from a jumped-to event starts at the context's
    // start token; don't clobber a live timeline's prev_batch.
    if (wasEmpty && j['start'] is String) room.prevBatch = j['start'];
    changes.add(null);
    return room;
  }

  /// Pinned events for the pins panel, in pinned order. Loaded
  /// timeline/cache hits need no request; the rest fetch singly
  /// (GET /rooms/{id}/event/{eventId}) so previews do not splice
  /// context into the timeline — jumping does that. An event that
  /// fails to load (redacted, no access, network) comes back null
  /// in its slot instead of failing the whole panel.
  Future<List<MxEvent?>> fetchPinnedEvents(MxRoom room) async {
    final out = <MxEvent?>[];
    for (final id in room.pinnedEventIds) {
      final known = room.eventById(id);
      if (known != null) {
        out.add(known);
        continue;
      }
      try {
        final s = session!;
        final uri = Uri.parse(
            '${s.baseUrl}/_matrix/client/v3/rooms/${Uri.encodeComponent(room.id)}'
            '/event/${Uri.encodeComponent(id)}');
        final j = await _req('GET', uri) as Map<String, dynamic>;
        final e = MxEvent.fromJson(j);
        if (e.id.isEmpty) {
          out.add(null);
        } else {
          room.pinnedCache[e.id] = e;
          out.add(e);
        }
      } catch (_) {
        out.add(null);
      }
    }
    return out;
  }

  /// Server-side message search (POST /search), as Elephano does;
  /// loaded-timeline search alone misses everything unloaded.
  /// Returns (roomId, event) hits, newest first. Rooms are created
  /// as shells when sliding sync has not delivered them.
  Future<List<(String, MxEvent)>> searchMessages(String term,
      {int limit = 30}) async {
    final s = session!;
    final j = await _req(
        'POST', Uri.parse('${s.baseUrl}/_matrix/client/v3/search'),
        json: {
          'search_categories': {
            'room_events': {
              'search_term': term,
              'order_by': 'recent',
              'filter': {'limit': limit},
            },
          },
        }) as Map<String, dynamic>;
    final results = (((j['search_categories'] as Map?)?['room_events']
            as Map?)?['results'] as List?) ??
        [];
    final hits = <(String, MxEvent)>[];
    for (final item in results) {
      final raw = (item as Map?)?['result'];
      if (raw is! Map) continue;
      final roomId = raw['room_id'] as String?;
      if (roomId == null) continue;
      rooms.putIfAbsent(roomId, () => MxRoom(roomId));
      hits.add((roomId, MxEvent.fromJson(raw.cast<String, dynamic>())));
    }
    return hits;
  }

  void startSync() {
    if (_running) return;
    _running = true;
    () async {
      var first = true;
      while (_running) {
        try {
          await syncOnce(timeoutMs: first ? 0 : 30000);
          first = false;
          lastError = null;
        } catch (e) {
          lastError = '$e';
          changes.add(null);
          await Future<void>.delayed(const Duration(seconds: 5));
        }
      }
    }();
  }

  void stopSync() => _running = false;

  Uri? mediaUri(String? mxc,
      {bool thumbnail = true,
      bool authenticated = true,
      int width = 800,
      int height = 600}) {
    if (mxc == null || !mxc.startsWith('mxc://')) return null;
    final parts = mxc.substring(6).split('/');
    if (parts.length < 2 || parts[0].isEmpty || parts[1].isEmpty) return null;
    final server = Uri.encodeComponent(parts[0]);
    final media = Uri.encodeComponent(parts.sublist(1).join('/'));
    final kind = thumbnail ? 'thumbnail' : 'download';
    // MSC3916 authenticated media (Matrix 1.11); legacy v3 is the
    // unauthenticated fallback for pre-freeze remote media.
    final base = authenticated
        ? '${session!.baseUrl}/_matrix/client/v1/media/$kind/$server/$media'
        : '${session!.baseUrl}/_matrix/media/v3/$kind/$server/$media';
    return Uri.parse(base).replace(
        queryParameters: thumbnail
            ? {'width': '$width', 'height': '$height', 'method': 'scale'}
            : null);
  }

  String? thumbnailUrl(String? mxc, {int width = 800, int height = 600}) =>
      mediaUri(mxc, width: width, height: height)?.toString();

  Map<String, String> get authHeaders =>
      {'authorization': 'Bearer ${session!.accessToken}'};

  Future<Uint8List> _fetchBytes(Uri uri,
      {required bool auth, bool retried = false}) async {
    if (_mediaRequestOverride != null) {
      return _mediaRequestOverride(uri, auth: auth);
    }
    final req = await _http.getUrl(uri);
    if (auth)
      req.headers.set('authorization', 'Bearer ${session!.accessToken}');
    final res = await req.close();
    final bytes = await res.fold<BytesBuilder>(
        BytesBuilder(), (b, chunk) => b..add(chunk));
    if (res.statusCode == 401 &&
        auth &&
        !retried &&
        session?.refreshToken != null) {
      await _refresh();
      return _fetchBytes(uri, auth: auth, retried: true);
    }
    final type = res.headers.contentType?.mimeType ?? '';
    if (res.statusCode < 200 ||
        res.statusCode >= 300 ||
        type.contains('json')) {
      throw Exception('media HTTP ${res.statusCode} $uri');
    }
    return bytes.takeBytes();
  }

  /// Authenticated thumbnail, then authenticated download (remote-media
  /// thumbnails often 404 while the file itself fetches), then legacy
  /// unauthenticated variants. Token only ever goes to our homeserver.
  Future<Uint8List> fetchMedia(String mxc,
      {bool thumbnail = true, int width = 800, int height = 600}) {
    final key = '$mxc|${thumbnail ? 'thumb${width}x$height' : 'full'}';
    return _mediaCache.putIfAbsent(key, () async {
      final attempts = <(Uri, bool)>[
        if (thumbnail) (mediaUri(mxc, width: width, height: height)!, true),
        (mediaUri(mxc, thumbnail: false)!, true),
        if (thumbnail)
          (
            mediaUri(mxc, authenticated: false, width: width, height: height)!,
            false
          ),
        (mediaUri(mxc, thumbnail: false, authenticated: false)!, false),
      ];
      Object? last;
      for (final (uri, auth) in attempts) {
        try {
          return await _fetchBytes(uri, auth: auth);
        } catch (e) {
          last = e;
        }
      }
      _mediaCache.remove(key);
      throw last ?? Exception('media fetch failed');
    });
  }
}
