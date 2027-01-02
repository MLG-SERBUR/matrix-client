import 'dart:convert';

import 'package:crypto/crypto.dart';

// MatrixRTC (MSC4143) listen-only support: transport discovery
// shapes, call membership parsing (legacy org.matrix.msc3401.
// call.member state + sticky m.rtc.member / org.matrix.msc4143.
// rtc.member, MSC4354), LiveKit identity mapping, volume bounds.
//
// Stereo screenshare audio: nothing here (or in call_page.dart)
// downmixes. We subscribe to the screenShareAudio track as-is and
// set only its volume; channel count is whatever the publisher
// sent and Opus negotiated. Neither livekit_client nor
// flutter_webrtc exposes subscriber SDP munging (fmtp stereo=1 /
// sprop-stereo=1) or a channel-count API, so if the SFU/publisher
// negotiates mono for this subscriber we cannot force stereo from
// Dart. Preserving channels where the API allows = not touching
// the track beyond volume, which is what we do.

/// One advertised RTC transport. LiveKit forms:
/// - legacy JWT service: {type: livekit, livekit_service_url}
/// - MSC4195: {type: m.livekit|livekit, url: wss://sfu,
///   server_name?} (homeserver mints the token)
/// A transport may carry both urls (Element Call publishes both).
class RtcTransport {
  const RtcTransport({
    required this.type,
    this.livekitServiceUrl,
    this.url,
    this.serverName,
  });
  final String type;
  final String? livekitServiceUrl;
  final String? url;
  final String? serverName;

  bool get isLiveKit =>
      (type == 'livekit' || type == 'm.livekit') &&
      (livekitServiceUrl != null || url != null);

  /// Dedupe key across own discovery + other members' foci.
  String get key => '${livekitServiceUrl ?? ''}|${url ?? ''}';

  String get label => livekitServiceUrl ?? url ?? type;

  /// foci_preferred entry for our legacy membership. Element Call
  /// includes livekit_alias = room id on the legacy form.
  Map<String, dynamic> toFocusJson(String roomId) => {
        'type': 'livekit',
        if (livekitServiceUrl != null) 'livekit_service_url': livekitServiceUrl,
        if (url != null) 'url': url,
        if (serverName != null) 'server_name': serverName,
        'livekit_alias': roomId,
      };

  static bool _urlOk(String? u, String scheme, bool allowLoopback) {
    if (u == null || u.isEmpty) return u == null;
    final uri = Uri.tryParse(u);
    if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return false;
    }
    if (uri.scheme == scheme) return true;
    // Plain http/ws only to loopback, and only for transports our
    // own homeserver advertised (local dev SFUs). A transport from
    // another member's membership must never point us at loopback.
    final loopback =
        uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
    return allowLoopback &&
        loopback &&
        ((scheme == 'https' && uri.scheme == 'http') ||
            (scheme == 'wss' && uri.scheme == 'ws'));
  }

  /// Parse one transport object; null if not a usable LiveKit one.
  static RtcTransport? parse(Object? raw, {bool allowLoopback = false}) {
    if (raw is! Map) return null;
    final type = raw['type'] as String? ?? '';
    if (type != 'livekit' && type != 'm.livekit') return null;
    String? clean(Object? v) => v is String && v.trim().isNotEmpty
        ? v.trim().replaceAll(RegExp(r'/+$'), '')
        : null;
    final service = clean(raw['livekit_service_url']);
    final url = clean(raw['url']);
    if (service == null && url == null) return null;
    if (!_urlOk(service, 'https', allowLoopback)) return null;
    if (!_urlOk(url, 'wss', allowLoopback)) return null;
    return RtcTransport(
      type: type,
      livekitServiceUrl: service,
      url: url,
      serverName: clean(raw['server_name']),
    );
  }

  static List<RtcTransport> parseList(
    Object? raw, {
    bool allowLoopback = false,
  }) {
    final list = raw is List ? raw : (raw is Map ? [raw] : const []);
    final out = <RtcTransport>[];
    final seen = <String>{};
    for (final item in list.take(16)) {
      final t = parse(item, allowLoopback: allowLoopback);
      if (t != null && seen.add(t.key)) out.add(t);
    }
    return out;
  }
}

/// One active call participant device, from either membership form.
class RtcMember {
  const RtcMember({
    required this.userId,
    this.deviceId = '',
    this.membershipId = '',
    this.intent = '',
    this.createdTs = 0,
    this.expiresAt = 0,
    this.transports = const [],
    this.sticky = false,
  });
  final String userId;
  final String deviceId;
  final String membershipId;
  final String intent; // audio | video | ''
  final int createdTs;

  /// Epoch ms after which this membership is stale; 0 = unknown.
  final int expiresAt;
  final List<RtcTransport> transports;
  final bool sticky;

  bool isActive(int nowMs) => expiresAt == 0 || expiresAt > nowMs;

  String get dedupeKey =>
      '$userId|${deviceId.isNotEmpty ? deviceId : membershipId}';

  /// LiveKit participant identities this member may appear under:
  /// legacy user:device, membershipID itself, lk-jwt-service
  /// get_token hash base64(sha256(user|device|member.id)), and the
  /// MSC4195 hash base64(sha256(canonical JSON [user, member_id]))
  /// unpadded. Identities are only used to label a participant we
  /// already received media from, never to trust it.
  Set<String> get liveKitIdentities {
    final ids = <String>{};
    if (deviceId.isNotEmpty) ids.add('$userId:$deviceId');
    if (membershipId.isNotEmpty) {
      ids.add(membershipId);
      ids.add(
        base64Encode(
          sha256.convert(utf8.encode('$userId|$deviceId|$membershipId')).bytes,
        ),
      );
      ids.add(
        base64Encode(
          sha256.convert(utf8.encode(jsonEncode([userId, membershipId]))).bytes,
        ).replaceAll('=', ''),
      );
      // Sticky member.id with no device: hash of [user, id] above;
      // also the pipe form with empty device some services mint.
      if (deviceId.isEmpty) {
        ids.add(
          base64Encode(
            sha256.convert(utf8.encode('$userId||$membershipId')).bytes,
          ),
        );
      }
    }
    return ids;
  }
}

const rtcCallMemberTypes = {'m.call.member', 'org.matrix.msc3401.call.member'};
const rtcStickyMemberTypes = {'m.rtc.member', 'org.matrix.msc4143.rtc.member'};

/// Parse active members from raw call-member events (state and/or
/// sticky/timeline shapes). Newest event per user+device wins; a
/// leave/empty content removes; expired memberships drop out.
/// Encrypted sticky memberships (m.room.encrypted) cannot be read
/// without Megolm and are skipped — the caller surfaces that.
List<RtcMember> parseRtcMembers(
  Iterable<Map<String, dynamic>> rawEvents, {
  required int nowMs,
}) {
  final byKey = <String, (int, RtcMember?)>{}; // key -> (ts, member?)
  void put(String key, int ts, RtcMember? member) {
    final prev = byKey[key];
    if (prev == null || ts >= prev.$1) byKey[key] = (ts, member);
  }

  for (final e in rawEvents) {
    final type = e['type'] as String? ?? '';
    final sender = e['sender'] as String? ?? '';
    if (sender.isEmpty) continue;
    final ts = (e['origin_server_ts'] as num?)?.toInt() ?? 0;
    final content = (e['content'] as Map?)?.cast<String, dynamic>() ?? const {};
    if (rtcStickyMemberTypes.contains(type)) {
      final slot = (content['slot_id'] as String? ?? '').toLowerCase();
      if (slot.isNotEmpty && slot != 'm.call#room') continue;
      final member = (content['member'] as Map?)?.cast<String, dynamic>();
      final id = member?['id'] as String? ??
          content['msc4354_sticky_key'] as String? ??
          content['sticky_key'] as String? ??
          '';
      if (id.isEmpty) continue;
      final key = '$sender|$id';
      if (member?['membership'] == 'leave' || content.isEmpty) {
        put(key, ts, null);
        continue;
      }
      final app = (content['application'] as Map?)?.cast<String, dynamic>();
      if (app != null && app['type'] != null && app['type'] != 'm.call') {
        continue;
      }
      final transportsRaw = (content['transports'] as Map?)?['published'] ??
          content['rtc_transports'];
      // Stickiness: unsigned remaining TTL is authoritative when
      // present; else duration from event ts, capped at 1h.
      final unsigned = (e['unsigned'] as Map?)?.cast<String, dynamic>();
      final remaining =
          (unsigned?['msc4354_sticky_duration_ttl_ms'] as num?)?.toInt() ??
              (unsigned?['sticky_duration_remaining_ms'] as num?)?.toInt();
      final duration =
          ((e['msc4354_sticky'] as Map?)?['duration_ms'] as num?)?.toInt() ??
              ((e['sticky'] as Map?)?['duration_ms'] as num?)?.toInt() ??
              3600000;
      final expiresAt = remaining != null
          ? nowMs + remaining
          : ts + (duration > 3600000 ? 3600000 : duration);
      put(
        key,
        ts,
        RtcMember(
          userId: sender,
          deviceId: member?['device_id'] as String? ?? '',
          membershipId: id,
          intent: _intent(app?['m.call.intent'] ?? app?['intent']),
          createdTs: ts,
          expiresAt: expiresAt,
          transports: RtcTransport.parseList(transportsRaw),
          sticky: true,
        ),
      );
    } else if (rtcCallMemberTypes.contains(type)) {
      // Two legacy shapes: content is one membership object
      // (state_key _@user_DEVICE_m.call), or {memberships: [...]}
      // (state_key = user id, MSC3401 original).
      final sessions = content['memberships'] is List
          ? (content['memberships'] as List)
              .whereType<Map>()
              .map((m) => m.cast<String, dynamic>())
              .toList()
          : [content];
      if (content.isEmpty || sessions.every((s) => s.isEmpty)) {
        // Leave: clears every device of this sender we know from
        // this state key. Keyed by sender+state_key so a leave on
        // one device does not kill another device's membership.
        put('$sender|state:${e['state_key'] ?? ''}', ts, null);
        continue;
      }
      for (final s in sessions) {
        if (s['application'] != null && s['application'] != 'm.call') {
          continue;
        }
        final deviceId = s['device_id'] as String? ?? '';
        final membershipId =
            s['membershipID'] as String? ?? s['membership_id'] as String? ?? '';
        if (deviceId.isEmpty && membershipId.isEmpty) continue;
        final created = (s['created_ts'] as num?)?.toInt() ?? ts;
        var expires = (s['expires'] as num?)?.toInt() ?? 14400000;
        if (expires > 7 * 24 * 3600000) expires = 7 * 24 * 3600000;
        final joinedAt = created < ts ? created : ts;
        put(
          '$sender|${deviceId.isNotEmpty ? deviceId : membershipId}',
          ts,
          RtcMember(
            userId: sender,
            deviceId: deviceId,
            membershipId: membershipId,
            intent: _intent(s['m.call.intent'] ?? s['intent']),
            createdTs: created,
            expiresAt: joinedAt + expires,
            transports: RtcTransport.parseList(s['foci_preferred']),
          ),
        );
      }
    }
  }
  // A legacy leave keyed by state_key must also remove the member
  // parsed from that same state event earlier. State keys embed
  // user+device (_@u:s_DEV_m.call) or are the user id; match by
  // checking whether the leave is newer than the member's event.
  final leaves = <(String, int)>[]; // (stateKey, ts)
  for (final entry in byKey.entries) {
    if (entry.value.$2 == null && entry.key.contains('|state:')) {
      leaves.add((entry.key.split('|state:').last, entry.value.$1));
    }
  }
  final out = <RtcMember>[];
  for (final entry in byKey.entries) {
    final (ts, member) = entry.value;
    if (member == null || !member.isActive(nowMs)) continue;
    final killed = leaves.any(
      (l) =>
          l.$2 >= ts &&
          (l.$1 == member.userId ||
              (member.deviceId.isNotEmpty &&
                  l.$1.contains('_${member.deviceId}_')) ||
              (member.membershipId.isNotEmpty &&
                  l.$1.contains(member.membershipId))),
    );
    if (!killed) out.add(member);
  }
  out.sort((a, b) => a.createdTs.compareTo(b.createdTs));
  return out;
}

String _intent(Object? v) {
  final s = v as String? ?? '';
  if (s.contains('video')) return 'video';
  if (s.contains('audio')) return 'audio';
  return '';
}

/// Distinct transports to subscribe to: our own first, then each
/// other member's published transport (multi-SFU: every member
/// publishes on their own homeserver's focus, listeners subscribe
/// to each). Capped so a hostile room cannot fan us out.
List<RtcTransport> subscribeTransports(
  RtcTransport? own,
  Iterable<RtcMember> members, {
  int cap = 4,
}) {
  final out = <RtcTransport>[];
  final seen = <String>{};
  void add(RtcTransport? t) {
    if (t != null && out.length < cap && seen.add(t.key)) out.add(t);
  }

  add(own);
  for (final m in members) {
    for (final t in m.transports) {
      add(t);
    }
  }
  return out;
}

/// Per-track volume bounds: 0%..200%. Above 100% is a gain boost;
/// whether native actually boosts past 1.0 is platform/device
/// behaviour (flutter_webrtc Helper.setVolume), unverified here.
double clampTrackVolume(double v) => v.isNaN ? 1.0 : v.clamp(0.0, 2.0);
