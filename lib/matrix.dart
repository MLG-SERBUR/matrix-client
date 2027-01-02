import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:app_links/app_links.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'crypto.dart';
import 'rtc.dart';

// Real Matrix core, Dart HTTP implementation of MSC4186 simplified
// sliding sync (deployed unstable endpoint). Chosen over Rust FFI for
// this slice: no native build matrix, same code Windows/Android, and
// sliding-sync is a plain POST long-poll. Rust SDK remains the path
// when E2EE lands (Dart SDK has no sliding sync). Read-only: the
// composer is disabled and no chat/media is ever sent. The one
// write is MatrixRTC call membership, only from the explicit
// "Join listen-only" button (see rtc.dart / call_page.dart): no
// mic, camera, screen, or chat is published, ever.

class MxEvent {
  MxEvent(this.id, this.type, this.sender, this.ts, this.content,
      {this.stateKey,
      this.prevContent = const {},
      this.redacted = false,
      this.unsigned = const {},
      this.wasEdited = false});
  final String id, sender;
  // Mutable: a decrypted m.room.encrypted event takes on the inner
  // type/content in place, so timeline, search, inbox, media,
  // reactions and polls all see plaintext through the same model.
  String type;
  Map<String, dynamic> content;
  final int ts;

  /// True when this event arrived as m.room.encrypted (decrypted
  /// or not). [decryptError] is the honest reason when it could
  /// not be decrypted; session/sender key feed "request keys".
  bool wasEncrypted = false;
  String? decryptError;
  String? encryptedSessionId;
  String? encryptedSenderKey;
  final String? stateKey;
  final Map<String, dynamic> prevContent;

  /// Raw `unsigned`: bundled aggregations (m.relations thread
  /// summary), prev_content, redacted_because.
  final Map<String, dynamic> unsigned;

  /// unsigned.redacted_because present: content is stripped.
  final bool redacted;

  /// This row is an original with a later edit folded in
  /// ([MxRoom.timelineEvents]): content already carries the
  /// replacement, so only the "(edited)" marker remains.
  final bool wasEdited;
  String get body => (content['body'] ?? '') as String;
  String? get msgtype => content['msgtype'] as String?;

  /// Encrypted attachment info (`file`), when present instead of
  /// a plain `url`.
  Map<String, dynamic>? get fileInfo =>
      (content['file'] as Map?)?.cast<String, dynamic>();
  Map<String, dynamic>? get thumbnailFileInfo =>
      (info['thumbnail_file'] as Map?)?.cast<String, dynamic>();
  String? get mxc => content['url'] as String? ?? fileInfo?['url'] as String?;
  Map<String, dynamic> get info =>
      (content['info'] as Map?)?.cast<String, dynamic>() ?? {};
  String? get filename => content['filename'] as String?;
  String? get posterMxc =>
      info['thumbnail_url'] as String? ?? thumbnailFileInfo?['url'] as String?;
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

  /// Sticker box: fit within 256x256, never upscale.
  (double, double) get stickerDisplaySize {
    final w = mediaWidth, h = mediaHeight;
    if (w == null || h == null || w <= 0 || h <= 0) return (192, 192);
    final scale = [256 / w, 256 / h, 1.0].reduce((a, b) => a < b ? a : b);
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

  bool get isSticker => type == 'm.sticker' || msgtype == 'm.sticker';
  bool get isPollStart =>
      type == 'm.poll.start' || type == 'org.matrix.msc3381.poll.start';
  bool get isPollResponse =>
      type == 'm.poll.response' || type == 'org.matrix.msc3381.poll.response';
  bool get isPollEnd =>
      type == 'm.poll.end' || type == 'org.matrix.msc3381.poll.end';

  /// Renders as a timeline message (not a system line, not hidden
  /// aggregation fodder like reactions / poll votes / edits).
  bool get isMessageLike =>
      type == 'm.room.message' ||
      type == 'm.room.encrypted' ||
      isSticker ||
      isPollStart;
  bool get isSystemEvent => !isMessageLike;
  bool get isMedia =>
      msgtype == 'm.image' ||
      msgtype == 'm.video' ||
      msgtype == 'm.file' ||
      msgtype == 'm.audio' ||
      isSticker;

  /// MSC4193 spoiler media: stable `m.spoiler` (+ `m.spoiler.reason`)
  /// or the deployed unstable `page.codeberg.everypizza.msc4193.*`
  /// keys (Cinny/Sable/mautrix-discord). Discord-bridge
  /// `SPOILER_` filename prefix counts too. Value is `true` or a
  /// map carrying `reason`.
  bool get isSpoiler {
    for (final key in [
      'm.spoiler',
      'page.codeberg.everypizza.msc4193.spoiler',
    ]) {
      final v = content[key] ?? _newContent?[key];
      if (v == true || v is Map) return true;
    }
    return (filename ?? body).startsWith('SPOILER_');
  }

  String? get spoilerReason {
    for (final key in [
      'm.spoiler.reason',
      'page.codeberg.everypizza.msc4193.spoiler.reason',
    ]) {
      final v = content[key] ?? _newContent?[key];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    for (final key in [
      'm.spoiler',
      'page.codeberg.everypizza.msc4193.spoiler',
    ]) {
      final v = content[key] ?? _newContent?[key];
      if (v is Map && v['reason'] is String) {
        final r = (v['reason'] as String).trim();
        if (r.isNotEmpty) return r;
      }
    }
    return null;
  }

  /// Custom emoticons in this message (MSC2545): shortcode without
  /// colons -> mxc, from `<img data-mx-emoticon src="mxc://..."
  /// alt=":code:">` in formatted_body (edit replacement wins).
  Map<String, String> get emoticons {
    final html = (_newContent?['formatted_body'] as String?) ??
        (content['formatted_body'] as String?);
    if (html == null || !html.contains('data-mx-emoticon')) return const {};
    final out = <String, String>{};
    for (final tag
        in RegExp(r'<img\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final t = tag.group(0)!;
      if (!t.contains('data-mx-emoticon')) continue;
      String? attr(String name) =>
          RegExp('$name\\s*=\\s*"([^"]*)"', caseSensitive: false)
              .firstMatch(t)
              ?.group(1) ??
          RegExp("$name\\s*=\\s*'([^']*)'", caseSensitive: false)
              .firstMatch(t)
              ?.group(1);
      final src = attr('src');
      final alt = attr('alt') ?? attr('title') ?? '';
      final code = alt.replaceAll(':', '').trim();
      if (src != null && src.startsWith('mxc://') && code.isNotEmpty) {
        out[code] = src;
      }
    }
    return out;
  }

  /// http(s) URLs in the shown body, deduped, trailing sentence
  /// punctuation stripped — link-preview candidates.
  List<String> get urls => urlsIn(displayBody);

  static List<String> urlsIn(String text) {
    final out = <String>[];
    for (final m in RegExp(r'https?://[^\s<>"]+').allMatches(text)) {
      var url = m.group(0)!;
      while (url.isNotEmpty && '.,;:!?)'.contains(url[url.length - 1])) {
        url = url.substring(0, url.length - 1);
      }
      if (url.isNotEmpty && !out.contains(url)) out.add(url);
    }
    return out;
  }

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

  String? get relType {
    final rel = content['m.relates_to'];
    return rel is Map ? rel['rel_type'] as String? : null;
  }

  /// Thread root this event replies in (rel_type m.thread), if any.
  /// Thread replies render in the thread view, not the main
  /// timeline — including is_falling_back ones, which only exist
  /// so non-thread clients still show something.
  String? get threadRootId {
    if (relType == 'm.thread') return relatesToId;
    // An edit's replacement may carry the thread relation.
    final rel = _newContent?['m.relates_to'];
    if (rel is Map && rel['rel_type'] == 'm.thread') {
      return rel['event_id'] as String?;
    }
    return null;
  }

  bool get isThreadReply => threadRootId != null;

  Map<String, dynamic> get _bundledThread {
    final rel = (unsigned['m.relations'] as Map?)?['m.thread'];
    return rel is Map ? rel.cast<String, dynamic>() : const {};
  }

  /// Server-bundled thread summary on a root event: reply count,
  /// latest reply, whether I participated. Zero/null when the
  /// server sent no bundle (loaded replies still count locally).
  int get bundledThreadCount => (_bundledThread['count'] as num?)?.toInt() ?? 0;
  bool get threadParticipated =>
      _bundledThread['current_user_participated'] == true;
  MxEvent? get bundledThreadLatest {
    final latest = _bundledThread['latest_event'];
    return latest is Map
        ? MxEvent.fromJson(latest.cast<String, dynamic>())
        : null;
  }

  /// Parsed poll (MSC3381, stable `m.poll` + unstable
  /// `org.matrix.msc3381.poll.start` wire forms), null if this is
  /// not a well-formed poll start. An edit's m.new_content wins.
  MxPoll? get poll {
    if (!isPollStart && _newContent == null) return null;
    for (final c in [_newContent, content]) {
      if (c == null) continue;
      final block =
          (c['m.poll'] as Map?) ?? (c['org.matrix.msc3381.poll.start'] as Map?);
      if (block == null) continue;
      final question = _pollText(block['question']);
      final answers = <(String, String)>[];
      for (final a in (block['answers'] as List?) ?? []) {
        if (a is! Map) continue;
        final id = (a['m.id'] ?? a['id']) as String?;
        final text = _pollText(a);
        if (id != null && id.isNotEmpty && text.isNotEmpty) {
          answers.add((id, text));
        }
        if (answers.length >= 20) break;
      }
      if (question.isEmpty || answers.isEmpty) continue;
      final kind = block['kind'] as String? ?? '';
      return MxPoll(
        question: question,
        answers: answers,
        // Unknown/missing kind = undisclosed (MSC3381); note
        // 'undisclosed' contains 'disclosed', check it first.
        disclosed: !kind.endsWith('undisclosed') && kind.contains('disclosed'),
        maxSelections:
            ((block['max_selections'] as num?)?.toInt() ?? 1).clamp(1, 20),
      );
    }
    return null;
  }

  /// Answer ids chosen by a poll response (stable `m.selections`,
  /// unstable `org.matrix.msc3381.poll.response.answers`).
  List<String> get pollSelections {
    final raw = content['m.selections'] ??
        (content['org.matrix.msc3381.poll.response'] as Map?)?['answers'] ??
        content['answers'];
    return [
      for (final s in (raw as List?) ?? [])
        if (s is String) s
    ];
  }

  /// Extensible-event text: plain string, `org.matrix.msc1767.text`
  /// string, or `m.text` list of {body, mimetype} (text/plain wins).
  static String _pollText(Object? v) {
    if (v is String) return v.trim();
    if (v is Map) {
      final unstable = v['org.matrix.msc1767.text'];
      if (unstable is String && unstable.trim().isNotEmpty) {
        return unstable.trim();
      }
      final mText = v['m.text'];
      if (mText is String) return mText.trim();
      if (mText is List) {
        String? first;
        for (final item in mText) {
          if (item is! Map || item['body'] is! String) continue;
          first ??= (item['body'] as String).trim();
          if (item['mimetype'] == 'text/plain' || item['mimetype'] == null) {
            return (item['body'] as String).trim();
          }
        }
        if (first != null) return first;
      }
      if (v['body'] is String) return (v['body'] as String).trim();
    }
    return '';
  }

  /// Edited replacement content (m.new_content), if this is an edit.
  Map<String, dynamic>? get _newContent {
    final rel = content['m.relates_to'];
    if (rel is Map && rel['rel_type'] == 'm.replace') {
      final nc = content['m.new_content'];
      if (nc is Map) return nc.cast<String, dynamic>();
    }
    return null;
  }

  /// An edit event (m.replace): the same message as its
  /// original, never a row of its own when the original is
  /// loaded. Elephano 24661f3 canonicalizes it to the original
  /// for inbox/search dedupe; the timeline folds it in.
  bool get isEdit =>
      relType == 'm.replace' && (relatesToId?.isNotEmpty ?? false);

  /// Id this event is shown/jumped to as: an edit is its
  /// original.
  String get canonicalId => isEdit ? relatesToId! : id;

  bool get edited => wasEdited || isEdit;

  /// Same event under another id (an edit shown as its
  /// original, so taps/highlights land on the message).
  MxEvent withId(String newId) => MxEvent(newId, type, sender, ts, content,
      stateKey: stateKey,
      prevContent: prevContent,
      redacted: redacted,
      unsigned: unsigned,
      wasEdited: wasEdited)
    ..wasEncrypted = wasEncrypted
    ..decryptError = decryptError
    ..encryptedSessionId = encryptedSessionId
    ..encryptedSenderKey = encryptedSenderKey;

  /// This original with [edit]'s replacement folded in: newer
  /// body/content, original id/ts/sender and reply/thread
  /// relation. m.new_content is the complete replacement
  /// content; without it the edit's '* ...' fallback body is.
  MxEvent foldedWith(MxEvent edit) {
    final replacement = edit._newContent;
    final merged = <String, dynamic>{
      ...content,
      if (replacement != null) ...replacement,
      if (replacement == null) 'body': edit.displayBody,
    }..remove('m.new_content');
    // The original's relation (reply/thread) wins; a
    // replacement rarely carries one, and m.replace itself
    // must not survive or this row reads as an edit again.
    final rel = content['m.relates_to'];
    if (rel != null) {
      merged['m.relates_to'] = rel;
    } else if ((merged['m.relates_to'] as Map?)?['rel_type'] == 'm.replace') {
      merged.remove('m.relates_to');
    }
    return MxEvent(id, type, sender, ts, merged,
        stateKey: stateKey,
        prevContent: prevContent,
        redacted: redacted,
        unsigned: unsigned,
        wasEdited: true)
      ..wasEncrypted = wasEncrypted
      ..decryptError = decryptError
      ..encryptedSessionId = encryptedSessionId
      ..encryptedSenderKey = encryptedSenderKey;
  }

  /// Body as shown: edit replacement wins over the '* ...'
  /// fallback, and the rich-reply fallback quote ('> <@..> ...'
  /// lines before a blank line) is stripped — the reply quote
  /// renders separately (Elephano parity).
  String get displayBody {
    var text = (_newContent?['body'] as String?) ?? body;
    // Edit without m.new_content: body is the '* new text'
    // fallback; the marker is not part of the message.
    if (isEdit && _newContent == null && text.startsWith('* ')) {
      text = text.substring(2);
    }
    // Bridges append a literal '(edited)' to the replacement
    // body; the shell adds its own marker, so strip the body's
    // trailing one(s) or it shows twice.
    if (edited) {
      while (RegExp(r'\s*\(edited\)\s*$').hasMatch(text)) {
        text = text.replaceFirst(RegExp(r'\s*\(edited\)\s*$'), '');
      }
    }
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
    if (type == 'm.room.encrypted') {
      return decryptError == null
          ? '🔒 Encrypted message'
          : '🔒 Encrypted message ($decryptError)';
    }
    if (redacted) return 'Message deleted';
    if (isPollStart) return '📊 ${poll?.question ?? 'Poll'}';
    if (isSticker) return body.isEmpty ? 'Sticker' : 'Sticker: $body';
    // Spoiler previews never leak the caption/filename.
    if (isSpoiler) {
      return msgtype == 'm.video' ? 'Spoiler video' : 'Spoiler photo';
    }
    final cap = caption;
    if (cap != null) return cap;
    return switch (msgtype) {
      'm.image' => '📷 Photo',
      'm.video' => '🎥 Video',
      'm.audio' => '🎵 Audio',
      'm.file' => '📎 ${filename ?? body}',
      _ => displayBody,
    };
  }

  /// Caption text only: filename-as-body is not a caption.
  String? get caption {
    // Sticker body is its alt-text description, not a caption.
    if (isSticker) return null;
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
  /// An edit's replacement may carry it instead.
  String? get replyToId {
    for (final c in [content, _newContent]) {
      final rel = c?['m.relates_to'];
      if (rel is Map) {
        final inReplyTo = rel['m.in_reply_to'];
        if (inReplyTo is Map) return inReplyTo['event_id'] as String?;
      }
    }
    return null;
  }

  bool mentions(String userId) {
    // Replacement mentions win outright: an edit that removes
    // the mention must not resurrect it from the outer content.
    final m = (_newContent ?? content)['m.mentions'];
    if (m is Map && m['user_ids'] is List) {
      if ((m['user_ids'] as List).contains(userId)) return true;
    }
    // Plain-text fallbacks, as Elephano's local inbox scan does:
    // full MXID or @localpart, in the body as shown (an edit
    // that adds/removes the mention counts by its new body).
    final text = displayBody;
    return text.contains(userId) || text.contains('@${_local(userId)}');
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
        unsigned: (j['unsigned'] as Map?)?.cast<String, dynamic>() ?? const {},
      );
}

/// Parsed poll start (MSC3381): question, [(answerId, text)],
/// disclosed = live results, undisclosed = hidden until ended.
class MxPoll {
  const MxPoll({
    required this.question,
    required this.answers,
    required this.disclosed,
    required this.maxSelections,
  });
  final String question;
  final List<(String, String)> answers;
  final bool disclosed;
  final int maxSelections;
}

/// Tallied poll: votes per answer id, voter count, my selections,
/// ended flag. Results are visible when disclosed or ended.
class MxPollResult {
  const MxPollResult({
    required this.poll,
    required this.votes,
    required this.voters,
    required this.mySelections,
    required this.ended,
  });
  final MxPoll poll;
  final Map<String, int> votes;
  final int voters;
  final List<String> mySelections;
  final bool ended;
  bool get resultsVisible => poll.disclosed || ended;
  int get totalVotes => votes.values.fold(0, (a, b) => a + b);
}

/// One thread: root (null until loaded/fetched), loaded replies
/// oldest first, total reply count (server bundle wins when it
/// knows more than we have loaded), latest reply for previews.
class MxThread {
  const MxThread({
    required this.rootId,
    required this.root,
    required this.replies,
    required this.count,
    required this.latest,
    required this.participated,
  });
  final String rootId;
  final MxEvent? root;
  final List<MxEvent> replies;
  final int count;
  final MxEvent? latest;
  final bool participated;
}

/// One user's public read receipt in a room (m.read). Private
/// receipts of other users never reach us; mine stays separate
/// (MxRoom.readReceiptEventId).
class MxReceipt {
  const MxReceipt(this.eventId, this.ts, {this.threadId});
  final String eventId;
  final int ts;
  final String? threadId;
}

/// m.presence for one user: online / unavailable / offline.
class MxPresence {
  const MxPresence(this.status,
      {this.statusMsg, this.lastActiveAgo, this.currentlyActive = false});
  final String status;
  final String? statusMsg;
  final int? lastActiveAgo;
  final bool currentlyActive;
  bool get online => status == 'online' || currentlyActive;
  String get label => switch (status) {
        'online' => statusMsg?.isNotEmpty == true ? statusMsg! : 'Online',
        'unavailable' => statusMsg?.isNotEmpty == true ? statusMsg! : 'Away',
        _ => 'Offline',
      };
}

/// OpenGraph link preview from the homeserver preview_url API.
class MxLinkPreview {
  const MxLinkPreview({
    required this.url,
    this.title,
    this.description,
    this.siteName,
    this.imageMxc,
  });
  final String url;
  final String? title, description, siteName, imageMxc;
  bool get isEmpty =>
      (title == null || title!.isEmpty) &&
      (description == null || description!.isEmpty) &&
      imageMxc == null;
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

  /// Thread roots fetched from /threads, kept out of [events]
  /// like [pinnedCache] so listing threads does not splice old
  /// roots into the timeline. Opening a thread loads context.
  final threadCache = <String, MxEvent>{};

  /// Canonical id for a loaded event id: an edit id resolves
  /// to its original; unknown ids pass through.
  String canonicalIdOf(String id) {
    for (final e in events) {
      if (e.id == id) return e.canonicalId;
    }
    return id;
  }

  /// Timeline rows with edits canonicalized to their original
  /// (Elephano 24661f3): the latest same-sender edit folds into
  /// the original row (newer body, original id/ts), the edit
  /// event itself gets no row. An edit whose original is not
  /// loaded still shows once, under the original's id, so the
  /// message is not lost and jumps land on it. A redacted
  /// original stays deleted; a redacted or other-sender edit
  /// changes nothing.
  List<MxEvent> get timelineEvents {
    final byId = {for (final e in events) e.id: e};
    final latestEdit = <String, MxEvent>{};
    for (final e in events) {
      if (!e.isEdit || e.redacted) continue;
      // Only the original's sender can edit it; a bogus edit
      // must not shadow an earlier valid one.
      final orig = byId[e.canonicalId];
      if (orig != null && e.sender != orig.sender) continue;
      final prev = latestEdit[e.canonicalId];
      if (prev == null || e.ts >= prev.ts) latestEdit[e.canonicalId] = e;
    }
    final out = <MxEvent>[];
    for (final e in events) {
      if (e.isEdit) {
        // Orphan edit (original unloaded): latest one shows as
        // the original. Otherwise it folded into that row.
        if (!byId.containsKey(e.canonicalId) &&
            identical(latestEdit[e.canonicalId], e)) {
          out.add(e.withId(e.canonicalId));
        }
        continue;
      }
      final edit = latestEdit[e.id];
      out.add(edit != null && !e.redacted && edit.sender == e.sender
          ? e.foldedWith(edit)
          : e);
    }
    return out;
  }

  MxEvent? eventById(String id) {
    for (final e in timelineEvents) {
      if (e.id == id) return e;
    }
    return pinnedCache[id] ?? threadCache[id];
  }

  /// Other users' public read receipts by user id (receipts
  /// extension), for the avatar stack under messages.
  final readReceipts = <String, MxReceipt>{};

  /// Room image packs (MSC2545 im.ponies.room_emotes /
  /// m.room.image_pack state): shortcode (no colons) -> mxc,
  /// split by usage. A pack/image with no usage counts as both.
  final emoticons = <String, String>{};
  final stickerPack = <String, String>{};

  /// org.matrix.room.preview_urls state with disable: true.
  bool previewUrlsDisabled = false;

  /// Power levels needed to validate a poll end by a moderator:
  /// redact level, per-user levels, default user level.
  int redactPowerLevel = 50;
  int usersDefaultPowerLevel = 0;
  final userPowerLevels = <String, int>{};
  int powerLevelOf(String userId) =>
      userPowerLevels[userId] ?? usersDefaultPowerLevel;

  final events = <MxEvent>[];
  final _ids = <String>{};

  /// Set by MatrixClient: decrypts m.room.encrypted events in
  /// place as they land (sync, load-older, context, relations).
  void Function(String roomId, MxEvent event)? decryptor;

  /// Raw MatrixRTC membership events by dedupe key (state:
  /// type|state_key; sticky: sender|sticky_key), latest delivery
  /// wins. Raw maps because sticky expiry fields live outside
  /// content (msc4354_sticky, unsigned TTL).
  final rtcRawEvents = <String, Map<String, dynamic>>{};

  void noteRtcEvent(Map<String, dynamic> raw) {
    final type = raw['type'] as String? ?? '';
    final content = (raw['content'] as Map?)?.cast<String, dynamic>();
    final String key;
    if (rtcCallMemberTypes.contains(type)) {
      key = 'state:$type|${raw['state_key'] ?? ''}';
    } else if (rtcStickyMemberTypes.contains(type)) {
      final stickyKey = content?['msc4354_sticky_key'] ??
          content?['sticky_key'] ??
          (content?['member'] as Map?)?['id'] ??
          raw['event_id'];
      key = 'sticky:${raw['sender']}|$stickyKey';
    } else {
      return;
    }
    final ts = (raw['origin_server_ts'] as num?)?.toInt() ?? 0;
    final prev = rtcRawEvents[key];
    final prevTs = (prev?['origin_server_ts'] as num?)?.toInt() ?? -1;
    if (ts >= prevTs) rtcRawEvents[key] = raw;
  }

  /// Active call participants (legacy + sticky), expired dropped.
  List<RtcMember> callMembers({int? nowMs}) =>
      parseRtcMembers(rtcRawEvents.values,
          nowMs: nowMs ?? DateTime.now().millisecondsSinceEpoch);
  String get displayName => name.isNotEmpty ? name : (alias ?? id);
  int get lastTs => events.isEmpty ? 0 : events.last.ts;
  String get preview {
    for (final e in timelineEvents.reversed) {
      if (e.isMessageLike && !e.isThreadReply) {
        final who = memberNames[e.sender] ?? _local(e.sender);
        return '$who: ${e.previewText}';
      }
    }
    return topic ?? '';
  }

  /// Threads known locally: loaded m.thread replies grouped by
  /// root, plus roots carrying a bundled thread summary, plus
  /// /threads-fetched roots. Newest activity first.
  List<MxThread> get threads {
    // Folded rows: an edited root/reply shows its new body,
    // the edit itself is neither a reply nor a root.
    final rows = timelineEvents;
    final repliesByRoot = <String, List<MxEvent>>{};
    for (final e in rows) {
      final rootId = e.threadRootId;
      if (rootId != null && e.isMessageLike) {
        repliesByRoot.putIfAbsent(rootId, () => []).add(e);
      }
    }
    final rootIds = <String>{
      ...repliesByRoot.keys,
      for (final e in [...rows, ...threadCache.values])
        if (e.bundledThreadCount > 0) e.id,
    };
    final rowById = {for (final e in rows) e.id: e};
    final out = <MxThread>[];
    for (final rootId in rootIds) {
      final root =
          rowById[rootId] ?? pinnedCache[rootId] ?? threadCache[rootId];
      final replies = repliesByRoot[rootId] ?? const <MxEvent>[];
      final bundledLatest = root?.bundledThreadLatest;
      final latest = replies.isNotEmpty &&
              (bundledLatest == null || replies.last.ts >= bundledLatest.ts)
          ? replies.last
          : bundledLatest;
      out.add(MxThread(
        rootId: rootId,
        root: root,
        replies: replies,
        count: [
          replies.length,
          root?.bundledThreadCount ?? 0,
        ].reduce((a, b) => a > b ? a : b),
        latest: latest,
        participated: root?.threadParticipated ?? false,
      ));
    }
    out.sort((a, b) => (b.latest?.ts ?? b.root?.ts ?? 0)
        .compareTo(a.latest?.ts ?? a.root?.ts ?? 0));
    return out;
  }

  MxThread? threadFor(String rootId) {
    for (final t in threads) {
      if (t.rootId == rootId) return t;
    }
    return null;
  }

  /// Tally a poll from loaded responses/ends/edits (MSC3381):
  /// latest response per voter wins, selections past
  /// max_selections and unknown ids are cut, an empty/invalid
  /// response spoils (removes) that voter's earlier choice,
  /// responses after a valid end are ignored. A valid end comes
  /// from the poll sender or a user with redact power. The
  /// question/answers come from the sender's latest valid edit.
  MxPollResult? tallyPoll(MxEvent start, String myUserId) {
    var poll = start.poll;
    if (poll == null) return null;
    MxEvent? end;
    final responses = <MxEvent>[];
    for (final e in events) {
      if (e.relatesToId != start.id || e.redacted) continue;
      if (e.isPollResponse) {
        responses.add(e);
      } else if (e.isPollEnd &&
          (e.sender == start.sender ||
              powerLevelOf(e.sender) >= redactPowerLevel)) {
        if (end == null || e.ts < end.ts) end = e;
      } else if (e.relType == 'm.replace' && e.sender == start.sender) {
        final edited = e.poll;
        if (edited != null) {
          // Once undisclosed, always undisclosed: an edit must
          // not reveal results voters cast expecting secrecy.
          poll = MxPoll(
            question: edited.question,
            answers: edited.answers,
            disclosed: poll!.disclosed && edited.disclosed,
            maxSelections: edited.maxSelections,
          );
        }
      }
    }
    final validIds = {for (final a in poll!.answers) a.$1};
    final latestByVoter = <String, MxEvent>{};
    for (final r in responses) {
      if (end != null && r.ts > end.ts) continue;
      final prev = latestByVoter[r.sender];
      if (prev == null || r.ts >= prev.ts) latestByVoter[r.sender] = r;
    }
    final votes = {for (final a in poll.answers) a.$1: 0};
    var voters = 0;
    var mySelections = const <String>[];
    for (final entry in latestByVoter.entries) {
      final selections = entry.value.pollSelections
          .where(validIds.contains)
          .take(poll.maxSelections)
          .toList();
      if (entry.key == myUserId) mySelections = selections;
      if (selections.isEmpty) continue; // spoiled / cleared vote
      voters++;
      for (final id in selections) {
        votes[id] = votes[id]! + 1;
      }
    }
    return MxPollResult(
      poll: poll,
      votes: votes,
      voters: voters,
      mySelections: mySelections,
      ended: end != null,
    );
  }

  /// Read-receipt avatar stack targets: visible main-timeline
  /// message id -> user ids whose latest public receipt lands
  /// there. A receipt pointing at a hidden event (reaction,
  /// thread reply, system) attaches to the last visible message
  /// at or before it; a receipt for an unloaded event is skipped
  /// rather than guessed. Thread receipts stay in their thread.
  Map<String, List<String>> receiptsByEvent(String myUserId) {
    final rows = timelineEvents;
    final indexById = {for (var i = 0; i < rows.length; i++) rows[i].id: i};
    final out = <String, List<String>>{};
    for (final entry in readReceipts.entries) {
      if (entry.key == myUserId) continue;
      final receipt = entry.value;
      if (receipt.threadId != null && receipt.threadId != 'main') continue;
      // A receipt on an edit lands on the original's row.
      final at = indexById[canonicalIdOf(receipt.eventId)];
      if (at == null) continue;
      for (var i = at; i >= 0; i--) {
        final e = rows[i];
        if (e.isMessageLike && !e.isThreadReply) {
          out.putIfAbsent(e.id, () => []).add(entry.key);
          break;
        }
      }
    }
    for (final users in out.values) {
      users.sort();
    }
    return out;
  }

  /// Gallery items: loaded media (images/videos/stickers/
  /// audio/files, Elephano parity), newest first.
  List<MxEvent> get mediaItems => [
        for (final e in timelineEvents.reversed)
          if (!e.redacted && e.mxc != null && e.isMedia) e,
      ];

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

  /// Forget dedupe ids for events no longer in [events] (sync
  /// replace / eviction), so a later /context fetch can re-add
  /// them instead of deduping the jump target away.
  void allowReadd(Iterable<String> ids) {
    final present = {for (final e in events) e.id};
    _ids.removeWhere((id) => ids.contains(id) && !present.contains(id));
  }

  void addEvents(List<dynamic> raw, {bool prepend = false}) {
    final fresh = <MxEvent>[];
    for (final r in raw) {
      if (r is! Map) continue;
      final e = MxEvent.fromJson(r.cast<String, dynamic>());
      if (e.id.isEmpty || !_ids.add(e.id)) continue;
      decryptor?.call(id, e);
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

  /// Dedupe key: an edit is its original (Elephano 24661f3),
  /// so original+edit never show as two inbox rows.
  String get key => '$roomId\u0000${event.canonicalId}';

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
/// deduped by room+canonical event — an edit is its original
/// (Elephano 24661f3), so original+edit from the server page and
/// the local scan collapse to one row: the newer (edited) body,
/// under the original id so the row jumps to the message, with
/// the server entry's read/highlight flags. Newest first.
List<MxNotification> mergeNotifications(
    List<MxNotification> server, Iterable<MxRoom> rooms, String userId) {
  final byKey = <String, MxNotification>{};
  MxNotification canonical(MxNotification n) => n.event.isEdit
      ? MxNotification(
          roomId: n.roomId,
          event: n.event.withId(n.event.canonicalId),
          read: n.read,
          ts: n.ts,
          actions: n.actions)
      : n;
  List<dynamic> withHighlight(MxNotification n, bool highlight) =>
      highlight && !n.highlight
          ? [
              ...n.actions,
              {'set_tweak': 'highlight', 'value': true},
            ]
          : n.actions;
  void add(MxNotification n, {required bool fromServer}) {
    final existing = byKey[n.key];
    if (existing == null) {
      byKey[n.key] = canonical(n);
    } else if ((n.event.isEdit && n.ts >= existing.ts) ||
        // A locally folded row carries the edited body at the
        // original's ts; it still beats a stale server body.
        (n.event.wasEdited && !existing.event.edited)) {
      // Newer edited body wins; a local edit keeps the server
      // entry's read flag, highlight is sticky either way.
      byKey[n.key] = MxNotification(
        roomId: n.roomId,
        event: n.event.withId(n.event.canonicalId),
        read: fromServer ? n.read : existing.read,
        ts: n.event.isEdit ? n.ts : existing.ts,
        actions: withHighlight(n, existing.highlight),
      );
    } else if (fromServer && !n.event.isEdit) {
      // Server original after its edit (pages are newest
      // first): it must not downgrade the edited body or the
      // edit's read state, only contribute its highlight flag.
      byKey[n.key] = existing.event.edited
          ? MxNotification(
              roomId: existing.roomId,
              event: existing.event,
              read: existing.read,
              ts: existing.ts,
              actions: withHighlight(n, existing.highlight))
          : n;
    }
    // A local duplicate of a server entry changes nothing.
  }

  for (final n in server) {
    if (n.roomId.isEmpty || n.event.id.isEmpty) continue;
    add(n, fromServer: true);
  }
  if (userId.isNotEmpty) {
    for (final r in rooms) {
      // Folded rows: a mention the edit added counts, one it
      // removed does not, and original+edit scan once.
      final rows = r.timelineEvents;
      final mine = {
        for (final e in rows)
          if (e.sender == userId) e.id,
      };
      // Read state: my read receipt when known, else the same
      // unread-tail approximation as the timeline divider.
      final receiptAt = r.readReceiptEventId == null
          ? -1
          : rows.indexWhere(
              (e) => e.id == r.canonicalIdOf(r.readReceiptEventId!));
      final unreadStart = rows.length - r.notificationCount;
      for (var i = 0; i < rows.length; i++) {
        final e = rows[i];
        if (e.sender == userId || !e.isMessageLike) continue;
        final isReplyToMe = e.replyToId != null && mine.contains(e.replyToId);
        if (!isReplyToMe && !e.mentions(userId)) continue;
        add(
            MxNotification(
              roomId: r.id,
              event: e,
              read: receiptAt >= 0 ? i <= receiptAt : i < unreadStart,
              ts: e.ts,
              actions: const [
                'notify',
                {'set_tweak': 'highlight', 'value': true},
              ],
            ),
            fromServer: false);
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
      MediaBytesRequest? mediaRequest,
      CryptoStore? cryptoStore})
      : _storage = storage ?? const FlutterSecureStorage(),
        _requestOverride = request,
        _mediaRequestOverride = mediaRequest {
    crypto = CryptoEngine(
      store: cryptoStore ?? _SecureFileCryptoStore(_storage),
      request: (method, uri, {json}) => _req(method, uri, json: json),
      accountData: fetchAccountData,
      onChanged: _onCryptoChanged,
    );
  }
  final FlutterSecureStorage _storage;

  /// E2EE engine (crypto.dart). Decryption/key plumbing only;
  /// sending room events stays disabled.
  late final CryptoEngine crypto;

  /// Global account data by type (SSSS descriptions/secrets,
  /// m.direct, image packs, ...), from the sync extension with
  /// GET fallback in [fetchAccountData].
  final globalAccountData = <String, Map<String, dynamic>>{};
  final _pendingCryptoExtensions = <Map<String, dynamic>>[];
  bool _cryptoExtensions = true;

  MxRoom _room(String roomId, {bool joined = true}) {
    final room =
        rooms.putIfAbsent(roomId, () => MxRoom(roomId)..joined = joined);
    room.decryptor ??= _decryptEvent;
    return room;
  }

  void _decryptEvent(String roomId, MxEvent e) {
    if (e.type != 'm.room.encrypted') return;
    e.wasEncrypted = true;
    e.encryptedSessionId = e.content['session_id'] as String?;
    e.encryptedSenderKey = e.content['sender_key'] as String?;
    try {
      final decrypted = crypto.decryptRoomEvent(roomId, e.content);
      e.type = decrypted.type;
      e.content = decrypted.content;
      e.decryptError = null;
    } on CryptoDecryptException catch (err) {
      e.decryptError = err.reason;
      e.encryptedSessionId = err.sessionId ?? e.encryptedSessionId;
      e.encryptedSenderKey = err.senderKey ?? e.encryptedSenderKey;
      if (crypto.ready && e.encryptedSessionId != null) {
        // Once per session per run (engine dedupes): ask own
        // other devices for the key.
        crypto
            .requestKeys(roomId, e.encryptedSessionId, e.encryptedSenderKey)
            .catchError((_) {});
      }
    }
  }

  /// New keys/secrets/verification state: retry every event that
  /// is still encrypted, then rebuild.
  void _onCryptoChanged() {
    for (final room in rooms.values) {
      for (final e in [
        ...room.events,
        ...room.pinnedCache.values,
        ...room.threadCache.values
      ]) {
        if (e.type == 'm.room.encrypted') _decryptEvent(room.id, e);
      }
    }
    changes.add(null);
  }

  Future<Map<String, dynamic>?> fetchAccountData(String type) async {
    final cached = globalAccountData[type];
    if (cached != null) return cached;
    final s = session;
    if (s == null) return null;
    try {
      final j = await _req(
          'GET',
          Uri.parse('${s.baseUrl}/_matrix/client/v3/user/'
              '${Uri.encodeComponent(s.userId)}/account_data/'
              '${Uri.encodeComponent(type)}')) as Map<String, dynamic>;
      globalAccountData[type] = j;
      return j;
    } catch (_) {
      return null;
    }
  }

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
  bool _stickyExtension = true;

  /// Discovered MatrixRTC transports (own homeserver), cached.
  List<RtcTransport>? rtcTransports;
  String? rtcDiscoveryNote;

  /// m.presence by user id, from sync payloads when present and
  /// GET /presence/{userId}/status otherwise (sliding sync has
  /// no presence extension). Fetched values are TTL-cached.
  final presence = <String, MxPresence>{};
  final _presenceFetchedAt = <String, DateTime>{};
  final _presenceInFlight = <String, Future<void>>{};

  /// Direct-message rooms from m.direct account data:
  /// room id -> the other user's id.
  final directRooms = <String, String>{};
  String? directPeer(String roomId) => directRooms[roomId];

  /// My own image pack (im.ponies.user_emotes account data):
  /// shortcode (no colons) -> mxc, split by usage.
  final userEmoticons = <String, String>{};
  final userStickers = <String, String>{};

  /// Link previews by URL, cached for the session (the server
  /// caches too; ts pins the preview to the message's time).
  final _linkPreviews = <String, Future<MxLinkPreview?>>{};

  /// Poll/thread relation fetches already attempted, so a poll
  /// card rebuild does not refetch its votes every frame.
  final _relationsFetched = <String>{};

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
    _linkPreviews.clear();
    _relationsFetched.clear();
    presence.clear();
    _presenceFetchedAt.clear();
    directRooms.clear();
    userEmoticons.clear();
    userStickers.clear();
    _childProbes.clear();
    rtcTransports = null;
    rtcDiscoveryNote = null;
    rooms.clear();
    selectedRoomId = null;
    selectedSpaceId = null;
    lastError = null;
    lastSyncAt = null;
    _pos = null;
    await _storage.delete(key: 'eleflant_session');
    globalAccountData.clear();
    await crypto.wipe();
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
    ['m.room.power_levels', ''],
    ['org.matrix.room.preview_urls', ''],
    // MSC2545 image packs, one per state key.
    ['im.ponies.room_emotes', '*'],
    ['m.room.image_pack', '*'],
    ['m.room.member', r'$LAZY'],
    // Every space child, so the hierarchy can filter the room list.
    // '*' = all state keys (each child room id is a state key).
    ['m.space.child', '*'],
    // MatrixRTC legacy call membership, every device state key.
    ['org.matrix.msc3401.call.member', '*'],
    ['m.call.member', '*'],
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
        // MSC4480 sticky events (MatrixRTC sticky memberships).
        // Dropped after a sync failure in case a server rejects
        // the unknown extension instead of ignoring it.
        if (_stickyExtension)
          'org.matrix.msc4354.sticky_events': {
            'enabled': true,
            'limit': 100,
          },
        // m.direct (DM peers for presence) + my image pack.
        'account_data': {'enabled': true},
        // MSC4186 to-device + e2ee extensions: room keys, secret
        // sharing, verification, one-time-key counts. Dropped if
        // a server rejects them (see syncOnce).
        if (_cryptoExtensions) ...{
          'to_device': {
            'enabled': true,
            if (crypto.toDeviceSince != null) 'since': crypto.toDeviceSince,
          },
          'e2ee': {'enabled': true},
        },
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
        r.events.fold<int>(
            0, (h, e) => h ^ Object.hash(e.id, e.type, e.decryptError)),
        for (final ch in r.spaceChildren.values) '${ch.id}:${ch.order}',
        for (final m in r.memberAvatars.entries) '${m.key}=${m.value}',
        for (final m in r.memberNames.entries) '${m.key}=${m.value}',
        r.previewUrlsDisabled,
        for (final m in r.readReceipts.entries) '${m.key}@${m.value.eventId}',
        for (final m in r.emoticons.entries) ':${m.key}:=${m.value}',
        for (final m in r.rtcRawEvents.entries)
          'rtc:${m.key}@${m.value['origin_server_ts']}',
      ].join('|');

  String get _clientSignature => [
        for (final p in presence.entries)
          '${p.key}=${p.value.status}/${p.value.statusMsg}',
        for (final d in directRooms.entries) '${d.key}=${d.value}',
        for (final m in userEmoticons.entries) ':${m.key}:=${m.value}',
      ].join('|');

  void applySync(Map<String, dynamic> j) {
    _pos = j['pos'] as String? ?? _pos;
    // Heartbeat sync with no visible change touches nothing:
    // emitting here rebuilds the whole shell (flicker).
    final before = {
      for (final entry in rooms.entries) entry.key: _roomSignature(entry.value),
    };
    final clientBefore = _clientSignature;
    final rawRooms = (j['rooms'] as Map?) ?? {};
    rawRooms.forEach((id, raw) {
      if (raw is! Map) return;
      final roomId = id as String;
      final r = _room(roomId);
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
        if (s is Map) r.noteRtcEvent(s.cast<String, dynamic>());
      }
      r.addEvents(timeline);
    });
    final extensions = (j['extensions'] as Map?) ?? {};
    // MSC4480 sticky extension (unstable + stable spellings).
    for (final extName in [
      'org.matrix.msc4354.sticky_events',
      'sticky_events',
    ]) {
      final stickyRooms =
          ((extensions[extName] as Map?)?['rooms'] as Map?) ?? const {};
      stickyRooms.forEach((id, raw) {
        final room = rooms[id];
        if (room == null || raw is! Map) return;
        for (final e in (raw['events'] as List?) ?? []) {
          if (e is Map) room.noteRtcEvent(e.cast<String, dynamic>());
        }
      });
    }
    final receipts = (extensions['receipts'] as Map?)?['rooms'] as Map?;
    receipts?.forEach((id, raw) {
      final room = rooms[id];
      if (room == null || raw is! Map) return;
      raw.forEach((userId, kinds) {
        if (kinds is! Map) return;
        // Public receipt for the avatar stack; only my private
        // receipt is ever visible to me, and it only moves my
        // own read marker.
        final pub = kinds['m.read'] as Map?;
        final eid = pub?['event_id'];
        if (eid is String && userId is String) {
          final data = (pub?['data'] as Map?) ?? {};
          room.readReceipts[userId] = MxReceipt(
            eid,
            (data['ts'] as num?)?.toInt() ?? 0,
            threadId: data['thread_id'] as String?,
          );
        }
        if (userId == session?.userId) {
          for (final kind in ['m.read', 'm.read.private']) {
            final mine = (kinds[kind] as Map?)?['event_id'];
            if (mine is String) room.readReceiptEventId = mine;
          }
        }
      });
    });
    // Account data extension (MSC4548): global entries replace
    // by type. m.direct names DM peers; im.ponies.user_emotes /
    // m.image_pack is my own emoticon/sticker pack.
    final accountData = extensions['account_data'] as Map?;
    for (final entry in (accountData?['global'] as List?) ?? []) {
      if (entry is! Map) continue;
      final content = (entry['content'] as Map?)?.cast<String, dynamic>() ?? {};
      if (entry['type'] is String) {
        globalAccountData[entry['type'] as String] = content;
      }
      switch (entry['type']) {
        case 'm.direct':
          directRooms.clear();
          content.forEach((userId, roomIds) {
            for (final roomId in (roomIds as List?) ?? []) {
              if (roomId is String) directRooms[roomId] = userId;
            }
          });
        case 'im.ponies.user_emotes' || 'm.image_pack':
          userEmoticons.clear();
          userStickers.clear();
          _parseImagePack(content, userEmoticons, userStickers);
      }
    }
    // Presence, when a server sends it (classic /sync shape or a
    // sliding-sync extension): m.presence events with the user
    // in content.user_id. Otherwise fetchPresence fills this in.
    final presenceEvents =
        ((extensions['presence'] as Map?)?['events'] as List?) ??
            ((j['presence'] as Map?)?['events'] as List?) ??
            const [];
    for (final raw in presenceEvents) {
      if (raw is! Map) continue;
      final content = (raw['content'] as Map?)?.cast<String, dynamic>() ?? {};
      final userId = content['user_id'] as String? ?? raw['sender'] as String?;
      if (userId != null) _applyPresence(userId, content);
    }
    final changed = rooms.length != before.length ||
        clientBefore != _clientSignature ||
        rooms.entries.any((e) => before[e.key] != _roomSignature(e.value));
    if (changed) changes.add(null);
    // To-device/e2ee extensions: process after the timeline so
    // keys arriving in the same sync re-decrypt what just landed
    // (engine onChanged retries still-encrypted events).
    if (extensions.containsKey('to_device') || extensions.containsKey('e2ee')) {
      if (crypto.ready) {
        crypto
            .handleSyncExtensions(extensions.cast<String, dynamic>())
            .catchError((_) => false);
      } else {
        _pendingCryptoExtensions.add(extensions.cast<String, dynamic>());
      }
    }
  }

  void _applyState(MxRoom r, Map<String, dynamic> s) {
    r.noteRtcEvent(s);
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
      case 'org.matrix.room.preview_urls':
        r.previewUrlsDisabled = c['disable'] == true;
      case 'm.room.power_levels':
        r.redactPowerLevel = (c['redact'] as num?)?.toInt() ?? 50;
        r.usersDefaultPowerLevel = (c['users_default'] as num?)?.toInt() ?? 0;
        r.userPowerLevels
          ..clear()
          ..addEntries([
            for (final u in ((c['users'] as Map?) ?? {}).entries)
              if (u.value is num)
                MapEntry(u.key as String, (u.value as num).toInt()),
          ]);
      case 'im.ponies.room_emotes' || 'm.room.image_pack':
        // Latest pack state for a state key wins; packs merge
        // into the room maps (a removed image in one pack does
        // not evict another pack's same shortcode — acceptable
        // for read-only rendering, newest state overwrites).
        _parseImagePack(c, r.emoticons, r.stickerPack);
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

  /// MSC2545 image pack content -> emoticon/sticker maps.
  /// Per-image `usage` overrides the pack's; absent/empty usage
  /// means both. Shortcodes are stored without colons.
  static void _parseImagePack(Map<String, dynamic> content,
      Map<String, String> emoticons, Map<String, String> stickers) {
    final packUsage = ((content['pack'] as Map?)?['usage'] as List?)
        ?.whereType<String>()
        .toList();
    final images = (content['images'] as Map?) ?? {};
    images.forEach((code, raw) {
      if (raw is! Map) return;
      final url = raw['url'] as String?;
      if (url == null || !url.startsWith('mxc://')) return;
      final usage = (raw['usage'] as List?)?.whereType<String>().toList();
      final effective = (usage == null || usage.isEmpty) ? packUsage : usage;
      final name = (code as String).replaceAll(':', '');
      if (name.isEmpty) return;
      if (effective == null ||
          effective.isEmpty ||
          effective.contains('emoticon')) {
        emoticons[name] = url;
      }
      if (effective == null ||
          effective.isEmpty ||
          effective.contains('sticker')) {
        stickers[name] = url;
      }
    });
  }

  void _applyPresence(String userId, Map<String, dynamic> content) {
    presence[userId] = MxPresence(
      content['presence'] as String? ?? 'offline',
      statusMsg: content['status_msg'] as String?,
      lastActiveAgo: (content['last_active_ago'] as num?)?.toInt(),
      currentlyActive: content['currently_active'] == true,
    );
    _presenceFetchedAt[userId] = DateTime.now();
  }

  /// Presence for [userIds] via GET /presence/{id}/status —
  /// sliding sync carries no presence. TTL-cached (60s) and
  /// deduped in flight so sync rebuilds cannot hammer it; a
  /// failure leaves the last known value (or unknown).
  Future<void> fetchPresence(Iterable<String> userIds) async {
    if (session == null) return;
    final now = DateTime.now();
    final wanted = userIds
        .where((id) =>
            id.isNotEmpty &&
            (_presenceFetchedAt[id] == null ||
                now.difference(_presenceFetchedAt[id]!) >
                    const Duration(seconds: 60)))
        .toSet()
        .take(50);
    await Future.wait([
      for (final userId in wanted)
        _presenceInFlight.putIfAbsent(userId, () async {
          try {
            final s = session!;
            final j = await _req(
                    'GET',
                    Uri.parse(
                        '${s.baseUrl}/_matrix/client/v3/presence/${Uri.encodeComponent(userId)}/status'))
                as Map<String, dynamic>;
            final before = presence[userId]?.label;
            _applyPresence(userId, j);
            if (presence[userId]?.label != before) changes.add(null);
          } catch (_) {
            // Unknown stays unknown; retry after the TTL.
            _presenceFetchedAt[userId] = DateTime.now();
          } finally {
            _presenceInFlight.remove(userId);
          }
        }),
    ]);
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
        final room = _room(id, joined: false);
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
    Map<String, dynamic> j;
    try {
      j = await _req('POST', uri, json: syncRequest()) as Map<String, dynamic>;
    } catch (e) {
      if (!_stickyExtension && !_cryptoExtensions) rethrow;
      // A server that rejects an optional extension must not take
      // sync down with it; drop sticky first, then the crypto
      // extensions, retrying once each and staying off.
      if (_stickyExtension) {
        _stickyExtension = false;
      } else {
        _cryptoExtensions = false;
        crypto.statusNote = 'Server rejected to-device/e2ee sync extensions; '
            'encrypted rooms will show placeholders.';
      }
      j = await _req('POST', uri, json: syncRequest()) as Map<String, dynamic>;
    }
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
    final page = MxNotificationsPage(
      [
        for (final n in (j['notifications'] as List?) ?? [])
          if (n is Map) MxNotification.fromJson(n.cast<String, dynamic>()),
      ],
      next,
    );
    // Server notifications carry ciphertext for encrypted rooms;
    // decrypt in place so the inbox shows real previews/mentions.
    for (final n in page.notifications) {
      _decryptEvent(n.roomId, n.event);
    }
    return page;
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
    final room = _room(roomId);
    final wasEmpty = room.events.isEmpty;
    room.allowReadd([
      for (final key in ['events_before', 'events_after'])
        for (final e in (j[key] as List?) ?? [])
          if (e is Map && e['event_id'] is String) e['event_id'] as String,
      if (j['event'] is Map && j['event']['event_id'] is String)
        j['event']['event_id'] as String,
    ]);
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
        _decryptEvent(room.id, e);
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

  /// Thread roots for a room from GET /rooms/{id}/threads
  /// (include=all), merged with locally known threads. Roots
  /// land in [MxRoom.threadCache], not the timeline. Throws on
  /// failure so the panel can show loaded threads + the error.
  Future<List<MxThread>> fetchThreads(MxRoom room, {int limit = 50}) async {
    final s = session!;
    final uri = Uri.parse(
            '${s.baseUrl}/_matrix/client/v1/rooms/${Uri.encodeComponent(room.id)}/threads')
        .replace(queryParameters: {'include': 'all', 'limit': '$limit'});
    final j = await _req('GET', uri) as Map<String, dynamic>;
    for (final raw in (j['chunk'] as List?) ?? []) {
      if (raw is! Map) continue;
      final e = MxEvent.fromJson(raw.cast<String, dynamic>());
      if (e.id.isNotEmpty && !room.events.any((known) => known.id == e.id)) {
        room.threadCache[e.id] = e;
      }
    }
    changes.add(null);
    return room.threads;
  }

  /// Relations of one event (GET /rooms/{id}/relations/{eventId}
  /// /{relType}), paged newest-first, merged into the room.
  /// Returns how many were newly added. With [recurse], nested
  /// relations (reactions/edits on thread replies) come along;
  /// servers without recurse get one plain retry.
  Future<int> fetchRelations(MxRoom room, String eventId, String relType,
      {bool recurse = false, int pages = 5}) async {
    final s = session!;
    var added = 0;
    String? from;
    for (var page = 0; page < pages; page++) {
      final uri = Uri.parse(
              '${s.baseUrl}/_matrix/client/v1/rooms/${Uri.encodeComponent(room.id)}'
              '/relations/${Uri.encodeComponent(eventId)}/${Uri.encodeComponent(relType)}')
          .replace(queryParameters: {
        'dir': 'b',
        'limit': '100',
        if (recurse) 'recurse': 'true',
        if (from != null) 'from': from,
      });
      Map<String, dynamic> j;
      try {
        j = await _req('GET', uri) as Map<String, dynamic>;
      } catch (_) {
        if (!recurse) rethrow;
        recurse = false;
        page--;
        continue;
      }
      final before = room.events.length;
      room.addEvents((j['chunk'] as List?) ?? []);
      added += room.events.length - before;
      from = j['next_batch'] as String?;
      if (from == null || from.isEmpty) break;
    }
    if (added > 0) changes.add(null);
    return added;
  }

  /// Open a thread: root context when the root is not loaded,
  /// then every m.thread reply via /relations. Returns the
  /// merged thread (root + replies oldest first).
  Future<MxThread> fetchThread(MxRoom room, String rootId) async {
    if (!room.events.any((e) => e.id == rootId)) {
      await fetchEventContext(room.id, rootId);
    }
    await fetchRelations(room, rootId, 'm.thread', recurse: true);
    return room.threadFor(rootId) ??
        MxThread(
          rootId: rootId,
          root: room.eventById(rootId),
          replies: const [],
          count: 0,
          latest: null,
          participated: false,
        );
  }

  /// Poll votes/ends for a poll start, once per poll per
  /// session: m.reference relations merged into the room, where
  /// [MxRoom.tallyPoll] picks them up. Failure is silent — the
  /// tally from loaded events still renders.
  Future<void> fetchPollRelations(MxRoom room, String pollId) async {
    if (!_relationsFetched.add('poll:$pollId')) return;
    try {
      await fetchRelations(room, pollId, 'm.reference');
    } catch (_) {/* loaded tally still shows */}
  }

  /// Link preview via the homeserver: authenticated
  /// /_matrix/client/v1/media/preview_url first, legacy
  /// /_matrix/media/v3/preview_url as fallback. Cached per URL;
  /// empty/failed previews come back null (no card). [ts] is the
  /// message time so previews stay stable.
  Future<MxLinkPreview?> fetchLinkPreview(String url, {int? ts}) {
    return _linkPreviews.putIfAbsent(url, () async {
      final s = session;
      if (s == null) return null;
      for (final base in [
        '${s.baseUrl}/_matrix/client/v1/media/preview_url',
        '${s.baseUrl}/_matrix/media/v3/preview_url',
      ]) {
        try {
          final uri = Uri.parse(base).replace(queryParameters: {
            'url': url,
            if (ts != null && ts > 0) 'ts': '$ts',
          });
          final j = await _req('GET', uri) as Map<String, dynamic>;
          String? field(String key) {
            final v = j[key];
            return v is String && v.trim().isNotEmpty ? v.trim() : null;
          }

          final image = field('og:image');
          final preview = MxLinkPreview(
            url: url,
            title: field('og:title'),
            description: field('og:description'),
            siteName: field('og:site_name'),
            imageMxc:
                image != null && image.startsWith('mxc://') ? image : null,
          );
          if (!preview.isEmpty) return preview;
          return null; // server answered: no preview for this URL
        } catch (_) {
          continue; // try the legacy endpoint
        }
      }
      return null;
    });
  }

  /// Server search gets this long before the UI falls back to
  /// local results / honest no-results; matrix.org search can
  /// hang far longer than anyone will wait at a spinner.
  static const searchTimeout = Duration(seconds: 8);

  /// Server-side message search (POST /search), as Elephano does;
  /// loaded-timeline search alone misses everything unloaded.
  /// Returns (roomId, event) hits, newest first. Rooms are created
  /// as shells when sliding sync has not delivered them. Throws
  /// [TimeoutException] after [searchTimeout].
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
        }).timeout(searchTimeout) as Map<String, dynamic>;
    final results = (((j['search_categories'] as Map?)?['room_events']
            as Map?)?['results'] as List?) ??
        [];
    // Deduped by room+canonical event (Elephano 24661f3):
    // original+edit hits collapse to the newer body under the
    // original id, so the hit jumps to the message.
    final hits = <String, (String, MxEvent)>{};
    for (final item in results) {
      final raw = (item as Map?)?['result'];
      if (raw is! Map) continue;
      final roomId = raw['room_id'] as String?;
      if (roomId == null) continue;
      _room(roomId);
      final e = MxEvent.fromJson(raw.cast<String, dynamic>());
      _decryptEvent(roomId, e);
      if (e.id.isEmpty) continue;
      final key = '$roomId\u0000${e.canonicalId}';
      final prev = hits[key];
      if (prev == null ||
          e.ts > prev.$2.ts ||
          (e.isEdit && e.ts == prev.$2.ts)) {
        hits[key] = (roomId, e.withId(e.canonicalId));
      }
    }
    return hits.values.toList();
  }

  void startSync() {
    if (_running) return;
    _running = true;
    () async {
      // Crypto identity + persisted to-device token before the
      // first sync, so no to-device batch is acked unprocessed.
      // Failure leaves unencrypted rooms fully working.
      final s = session;
      if (s != null && s.deviceId.isNotEmpty && s.userId.isNotEmpty) {
        await crypto.init(
            baseUrl: s.baseUrl, userId: s.userId, deviceId: s.deviceId);
        for (final extensions in _pendingCryptoExtensions) {
          await crypto
              .handleSyncExtensions(extensions)
              .catchError((_) => false);
        }
        _pendingCryptoExtensions.clear();
        _onCryptoChanged();
      }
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

  // ---- MatrixRTC listen-only (MSC4143/MSC4195) ----
  // The only writes in this client: legacy call membership state
  // (join/leave) and its MSC4140 delayed leave, both only from
  // the explicit Join listen-only button. No chat, mic, camera,
  // or screen is ever published.

  String get _serverName {
    final uid = session?.userId ?? '';
    final at = uid.indexOf(':');
    return at >= 0 ? uid.substring(at + 1) : '';
  }

  /// Discover own homeserver's RTC transports: stable
  /// /v1/rtc/transports, unstable MSC4143 path, then well-known
  /// org.matrix.msc4143.rtc_foci (dropped from current Element
  /// Call, still published by some servers). Cached; [force]
  /// re-runs. Empty list + [rtcDiscoveryNote] when none found.
  Future<List<RtcTransport>> discoverRtcTransports({bool force = false}) async {
    if (!force && rtcTransports != null) return rtcTransports!;
    final s = session!;
    final notes = <String>[];
    Future<List<RtcTransport>> attempt(
        String label, Future<dynamic> Function() run) async {
      try {
        final j = await run();
        if (j is Map) {
          final list = RtcTransport.parseList(
              j['transports'] ?? j['rtc_transports'],
              allowLoopback: true);
          if (list.isNotEmpty) return list;
          notes.add('$label: no livekit transport');
        } else {
          notes.add('$label: unexpected response');
        }
      } catch (e) {
        notes.add('$label: $e');
      }
      return const [];
    }

    var found = await attempt(
        'GET /_matrix/client/v1/rtc/transports',
        () => _req(
            'GET', Uri.parse('${s.baseUrl}/_matrix/client/v1/rtc/transports')));
    if (found.isEmpty) {
      found = await attempt(
          'GET unstable rtc/transports',
          () => _req(
              'GET',
              Uri.parse(
                  '${s.baseUrl}/_matrix/client/unstable/org.matrix.msc4143/rtc/transports')));
    }
    if (found.isEmpty) {
      // Well-known lives on the server name, not necessarily the
      // client API host (matrix.org vs matrix-client.matrix.org).
      final hosts = <String>{
        if (_serverName.isNotEmpty) 'https://$_serverName',
        s.baseUrl,
      };
      for (final host in hosts) {
        try {
          final j = await _req(
              'GET', Uri.parse('$host/.well-known/matrix/client'),
              auth: false) as Map<String, dynamic>;
          found = RtcTransport.parseList(j['org.matrix.msc4143.rtc_foci'],
              allowLoopback: true);
          if (found.isNotEmpty) break;
          notes.add('well-known $host: no rtc_foci');
        } catch (e) {
          notes.add('well-known $host: $e');
        }
      }
    }
    rtcTransports = found;
    rtcDiscoveryNote = found.isEmpty ? notes.join('; ') : null;
    return found;
  }

  String get _callStateKey => '_${session!.userId}_${session!.deviceId}_m.call';
  String get _membershipId => '${session!.userId}:${session!.deviceId}';

  /// Legacy membership content (Element Call compatibility form).
  /// intent audio: we publish nothing, we only listen/watch.
  Map<String, dynamic> callMembershipContent(
          String roomId, RtcTransport transport, int createdTs) =>
      {
        'application': 'm.call',
        'call_id': '',
        'scope': 'm.room',
        'device_id': session!.deviceId,
        'membershipID': _membershipId,
        'created_ts': createdTs,
        'expires': 14400000, // 4h backstop; delayed leave is primary
        'm.call.intent': 'audio',
        'focus_active': {
          'type': 'livekit',
          'focus_selection': 'multi_sfu',
        },
        'foci_preferred': [transport.toFocusJson(roomId)],
      };

  Uri _callStateUri(String roomId, {Map<String, String>? query}) => Uri.parse(
          '${session!.baseUrl}/_matrix/client/v3/rooms/${Uri.encodeComponent(roomId)}/state/org.matrix.msc3401.call.member/${Uri.encodeComponent(_callStateKey)}')
      .replace(queryParameters: query);

  /// Schedule the MSC4140 delayed leave (empty membership after
  /// [delayMs] unless restarted/cancelled). Returns delay_id, or
  /// null when the server does not support delayed events — join
  /// still proceeds, expiry is then the only cleanup.
  Future<String?> scheduleDelayedCallLeave(String roomId,
      {int delayMs = 18000}) async {
    try {
      final j = await _req(
          'PUT',
          _callStateUri(roomId, query: {
            'org.matrix.msc4140.delay': '$delayMs',
          }),
          json: const <String, dynamic>{}) as Map<String, dynamic>;
      return j['delay_id'] as String?;
    } catch (_) {
      try {
        final j = await _req(
            'PUT',
            Uri.parse(
                    '${session!.baseUrl}/_matrix/client/v1/rooms/${Uri.encodeComponent(roomId)}/state/org.matrix.msc3401.call.member/${Uri.encodeComponent(_callStateKey)}')
                .replace(queryParameters: {'delay': '$delayMs'}),
            json: const <String, dynamic>{}) as Map<String, dynamic>;
        return j['delay_id'] as String?;
      } catch (_) {
        return null;
      }
    }
  }

  Future<bool> restartDelayedCallLeave(String delayId) async {
    for (final path in [
      '/_matrix/client/unstable/org.matrix.msc4140/delayed_events/$delayId',
      '/_matrix/client/v1/delayed_events/$delayId',
    ]) {
      try {
        await _req('POST', Uri.parse('${session!.baseUrl}$path'),
            json: {'action': 'restart'});
        return true;
      } catch (_) {/* try next spelling */}
    }
    return false;
  }

  Future<void> cancelDelayedCallLeave(String delayId) async {
    for (final path in [
      '/_matrix/client/unstable/org.matrix.msc4140/delayed_events/$delayId',
      '/_matrix/client/v1/delayed_events/$delayId',
    ]) {
      try {
        await _req('POST', Uri.parse('${session!.baseUrl}$path'),
            json: {'action': 'cancel'});
        return;
      } catch (_) {/* best effort */}
    }
  }

  /// Publish our listen-only membership. THE write; callers must
  /// only invoke from the explicit Join button.
  Future<void> publishCallMembership(
      String roomId, RtcTransport transport, int createdTs) async {
    await _req('PUT', _callStateUri(roomId),
        json: callMembershipContent(roomId, transport, createdTs));
    rooms[roomId]?.noteRtcEvent({
      'type': 'org.matrix.msc3401.call.member',
      'sender': session!.userId,
      'state_key': _callStateKey,
      'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
      'content': callMembershipContent(roomId, transport, createdTs),
    });
    changes.add(null);
  }

  Future<void> leaveCallMembership(String roomId) async {
    await _req('PUT', _callStateUri(roomId), json: const <String, dynamic>{});
    rooms[roomId]?.noteRtcEvent({
      'type': 'org.matrix.msc3401.call.member',
      'sender': session!.userId,
      'state_key': _callStateKey,
      'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
      'content': const <String, dynamic>{},
    });
    changes.add(null);
  }

  /// LiveKit SFU credentials for [transport]: (wss url, jwt).
  /// - livekit_service_url: OpenID token -> POST {service}/get_token
  ///   (MSC4195 shape), falling back to legacy /sfu/get.
  /// - url only (m.livekit): homeserver MSC4195 get_token.
  /// The homeserver access token never goes to the JWT service;
  /// only the short-lived OpenID token does.
  Future<(String, String)> liveKitCredentials(
      String roomId, RtcTransport transport) async {
    final s = session!;
    if (transport.livekitServiceUrl != null) {
      final openId = await _req(
          'POST',
          Uri.parse(
              '${s.baseUrl}/_matrix/client/v3/user/${Uri.encodeComponent(s.userId)}/openid/request_token'),
          json: const <String, dynamic>{}) as Map<String, dynamic>;
      final service = transport.livekitServiceUrl!;
      Object? lastError;
      // New shape first; member.id = membershipID so other
      // clients can map the hashed identity back to us.
      try {
        final j = await _req('POST', Uri.parse('$service/get_token'),
            auth: false,
            json: {
              'room_id': roomId,
              'slot_id': 'm.call#room',
              'openid_token': {
                'access_token': openId['access_token'],
                'token_type': openId['token_type'] ?? 'Bearer',
                'matrix_server_name':
                    openId['matrix_server_name'] ?? _serverName,
                'expires_in': openId['expires_in'] ?? 3600,
              },
              'member': {
                'id': _membershipId,
                'claimed_user_id': s.userId,
                'claimed_device_id': s.deviceId,
              },
            }) as Map<String, dynamic>;
        return _sfuPair(j, transport);
      } catch (e) {
        lastError = e;
      }
      try {
        final j = await _req('POST', Uri.parse('$service/sfu/get'),
            auth: false,
            json: {
              'room': roomId,
              'openid_token': openId,
              'device_id': s.deviceId,
            }) as Map<String, dynamic>;
        return _sfuPair(j, transport);
      } catch (e) {
        throw Exception(
            'LiveKit token failed (get_token: $lastError; sfu/get: $e)');
      }
    }
    // m.livekit: homeserver mints for the SFU at transport.url.
    Object? lastError;
    for (final path in [
      '/_matrix/client/v1/rtc/livekit/get_token',
      '/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token',
    ]) {
      try {
        final j = await _req('POST', Uri.parse('${s.baseUrl}$path'), json: {
          'url': transport.url,
          'room_id': roomId,
          'slot_id': 'm.call#room',
          'member_id': _membershipId,
          if (transport.serverName != null) 'server_name': transport.serverName,
        }) as Map<String, dynamic>;
        final jwt = j['jwt'] as String?;
        if (jwt == null || jwt.isEmpty) {
          throw Exception('get_token returned no jwt');
        }
        return (transport.url!, jwt);
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception('LiveKit token failed (homeserver get_token: $lastError)');
  }

  (String, String) _sfuPair(Map<String, dynamic> j, RtcTransport t) {
    final url = (j['url'] as String?) ?? t.url;
    final jwt = j['jwt'] as String?;
    if (url == null || jwt == null || jwt.isEmpty) {
      throw Exception('LiveKit token response missing url/jwt');
    }
    final uri = Uri.tryParse(url);
    final loopback = uri?.host == 'localhost' || uri?.host == '127.0.0.1';
    if (uri == null ||
        !(uri.scheme == 'wss' || (loopback && uri.scheme == 'ws'))) {
      throw Exception('LiveKit token response has non-wss SFU url: $url');
    }
    return (url, jwt);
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

  /// Media bytes for an event, decrypting encrypted attachments
  /// (AES-256-CTR + SHA-256 check) when the event carries a
  /// `file` / `info.thumbnail_file` instead of a plain URL.
  /// Thumbnail requests use the encrypted thumbnail when present,
  /// else the full encrypted file (images) — never a server
  /// thumbnail of ciphertext.
  Future<Uint8List> fetchEventMedia(MxEvent event,
      {bool thumbnail = true, String? mxcOverride}) {
    // Encrypted thumbnail wins for posters; the full encrypted
    // file serves downloads and image thumbnails without one. A
    // plain poster URL on an encrypted video stays a plain fetch.
    final fileInfo = thumbnail
        ? (event.thumbnailFileInfo ??
            (event.msgtype == 'm.video' && mxcOverride != null
                ? null
                : event.fileInfo))
        : event.fileInfo;
    if (fileInfo == null) {
      return fetchMedia(mxcOverride ?? event.mxc!, thumbnail: thumbnail);
    }
    final mxc = fileInfo['url'] as String?;
    if (mxc == null) {
      return Future.error(const FormatException('encrypted media has no URL'));
    }
    final key = 'enc|$mxc|${thumbnail ? 'thumb' : 'full'}';
    return _mediaCache.putIfAbsent(key, () async {
      try {
        final ciphertext = await fetchMedia(mxc, thumbnail: false);
        return decryptEncryptedMedia(ciphertext, fileInfo);
      } catch (e) {
        _mediaCache.remove(key);
        rethrow;
      }
    });
  }
}

/// Crypto persistence: pickle/store keys in platform secure
/// storage; the engine-encrypted state blob in the app support
/// directory (atomic tmp+rename).
class _SecureFileCryptoStore implements CryptoStore {
  _SecureFileCryptoStore(this._storage);
  final FlutterSecureStorage _storage;

  Future<File> _blobFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/eleflant_crypto.json');
  }

  @override
  Future<String?> readSecret(String key) => _storage.read(key: key);
  @override
  Future<void> writeSecret(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> deleteSecret(String key) => _storage.delete(key: key);
  @override
  Future<String?> readBlob() async {
    try {
      final file = await _blobFile();
      if (!await file.exists()) return null;
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeBlob(String value) async {
    final file = await _blobFile();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(value, flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> deleteBlob() async {
    try {
      final file = await _blobFile();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
