import 'dart:convert';

import 'package:eleflant/matrix.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> fakeSync() => {
      'pos': 'p1',
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'notification_count': 2,
          'highlight_count': 1,
          'prev_batch': 't1',
          'required_state': [
            {
              'type': 'm.room.create',
              'content': {'type': 'm.space'}
            }
          ],
          'timeline': [
            {
              'event_id': r'$1',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {
                'msgtype': 'm.text',
                'body': 'hi @me:matrix.org',
                'm.mentions': {
                  'user_ids': ['@me:matrix.org']
                }
              }
            },
            {
              'event_id': r'$2',
              'type': 'm.room.message',
              'sender': '@jon:matrix.org',
              'origin_server_ts': 2000,
              'content': {
                'msgtype': 'm.image',
                'body': 'photo caption',
                'url': 'mxc://matrix.org/abc'
              }
            },
          ],
        },
        '!b:matrix.org': {
          'name': 'Random',
          'notification_count': 0,
          'timeline': [],
        },
      },
    };

void main() {
  passwordLoginTests();
  mediaTests();
  notificationsTests();
  parityTests();
  test('sliding sync parse rooms events counts mentions media', () {
    final c = MatrixClient();
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        clientId: 'c',
        deviceId: 'D',
        tokenEndpoint: 'https://account.matrix.org/oauth2/token',
        userId: '@me:matrix.org');
    c.applySync(fakeSync());
    expect(c.rooms['!a:matrix.org']!.isSpace, isTrue);
    expect(c.roomList.single.displayName, 'Random');
    final room = c.rooms['!a:matrix.org']!;
    expect(room.notificationCount, 2);
    expect(room.events.length, 2);
    expect(room.events.first.mentions('@me:matrix.org'), isTrue);
    expect(room.events.last.isMedia, isTrue);
    expect(c.thumbnailUrl(room.events.last.mxc),
        contains('/media/thumbnail/matrix.org/abc'));
    // dedup on re-apply
    c.applySync(fakeSync());
    expect(room.events.length, 2);
    final req = c.syncRequest();
    expect((req['lists'] as Map).containsKey('all'), isTrue);
  });
}

void passwordLoginTests() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final stored = <String, String?>{};

  setUp(() {
    stored.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map?) ?? {};
      switch (call.method) {
        case 'write':
          stored[args['key'] as String] = args['value'] as String?;
          return null;
        case 'read':
          return stored[args['key'] as String];
        case 'delete':
          stored.remove(args['key'] as String);
          return null;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('password login discovers homeserver and stores session', () async {
    final seen = <String>[];
    Object? loginBody;
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      seen.add('$method $uri');
      if (uri.path == '/.well-known/matrix/client') {
        return {
          'm.homeserver': {'base_url': 'https://matrix.example.org/'}
        };
      }
      if (method == 'GET' && uri.path == '/_matrix/client/v3/login') {
        return {
          'flows': [
            {'type': 'm.login.password'}
          ]
        };
      }
      if (method == 'POST' && uri.path == '/_matrix/client/v3/login') {
        loginBody = json;
        return {
          'access_token': 'tok',
          'refresh_token': 'ref',
          'expires_in_ms': 3600000,
          'user_id': '@me:example.org',
          'device_id': 'DEVICE',
        };
      }
      throw Exception('unexpected $method $uri');
    });

    await c.loginPassword('example.org', '@me:example.org', 'secret');

    expect(seen.first, 'GET https://example.org/.well-known/matrix/client');
    expect(c.session!.baseUrl, 'https://matrix.example.org');
    expect(c.session!.accessToken, 'tok');
    expect(c.session!.userId, '@me:example.org');
    expect((loginBody as Map)['type'], 'm.login.password');
    expect(
        ((loginBody as Map)['identifier'] as Map)['user'], '@me:example.org');
    final saved =
        jsonDecode(stored['eleflant_session']!) as Map<String, dynamic>;
    expect(saved['accessToken'], 'tok');
    expect(saved['deviceId'], 'DEVICE');
  });

  test('password login maps forbidden to friendly error', () async {
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      if (uri.path == '/.well-known/matrix/client') {
        throw Exception('HTTP 404: not found');
      }
      if (method == 'GET') {
        return {
          'flows': [
            {'type': 'm.login.password'}
          ]
        };
      }
      throw Exception('HTTP 403: M_FORBIDDEN: Invalid password');
    });

    await expectLater(
      c.loginPassword('example.org', 'me', 'wrong'),
      throwsA(predicate((e) => '$e'.contains('Invalid username or password'))),
    );
    expect(c.session, isNull);
    expect(stored, isEmpty);
  });
}

void mediaTests() {
  MatrixClient client(MediaBytesRequest? media) {
    final c = MatrixClient(mediaRequest: media);
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    return c;
  }

  test('MSC3916 authenticated thumbnail/download endpoints encoded', () {
    final c = client(null);
    expect(
        c.mediaUri('mxc://kitty.haus/a+b/c').toString(),
        'https://matrix-client.matrix.org/_matrix/client/v1/media/thumbnail/'
        'kitty.haus/a%2Bb%2Fc?width=800&height=600&method=scale');
    expect(c.mediaUri('mxc://kitty.haus/abc', thumbnail: false).toString(),
        'https://matrix-client.matrix.org/_matrix/client/v1/media/download/kitty.haus/abc');
    expect(c.mediaUri('mxc://kitty.haus/abc', authenticated: false).toString(),
        contains('/_matrix/media/v3/thumbnail/kitty.haus/abc'));
  });

  test('media fetch falls back thumb -> download -> legacy, auth flags',
      () async {
    final seen = <String>[];
    final c = client((uri, {required auth}) async {
      seen.add('${uri.path} auth=$auth');
      if (seen.length < 3) throw Exception('HTTP 404');
      return Uint8List.fromList([1, 2, 3]);
    });
    expect(await c.fetchMedia('mxc://kitty.haus/abc'), [1, 2, 3]);
    expect(seen, [
      '/_matrix/client/v1/media/thumbnail/kitty.haus/abc auth=true',
      '/_matrix/client/v1/media/download/kitty.haus/abc auth=true',
      '/_matrix/media/v3/thumbnail/kitty.haus/abc auth=false',
    ]);
    // cached: no new requests
    await c.fetchMedia('mxc://kitty.haus/abc');
    expect(seen.length, 3);
  });

  test('caption vs filename, video poster mxc', () {
    MxEvent ev(Map<String, dynamic> content) => MxEvent.fromJson({
          'event_id': r'$x',
          'type': 'm.room.message',
          'sender': '@a:b',
          'origin_server_ts': 1,
          'content': content
        });
    expect(
        ev({'msgtype': 'm.image', 'body': 'shot.png', 'url': 'mxc://b/1'})
            .caption,
        isNull);
    expect(
        ev({
          'msgtype': 'm.image',
          'body': 'nice shot',
          'filename': 'shot.png',
          'url': 'mxc://b/1'
        }).caption,
        'nice shot');
    final v = ev({
      'msgtype': 'm.video',
      'body': 'clip.mp4',
      'url': 'mxc://b/v',
      'info': {'thumbnail_url': 'mxc://b/poster', 'w': 376, 'h': 78}
    });
    expect(v.posterMxc, 'mxc://b/poster');
    expect(v.caption, isNull);
    // Direct URL metadata is not a caption; real caption survives it.
    expect(
        ev({
          'msgtype': 'm.video',
          'body': '* Direct URL: https://mxc.example/clip.mp4 (0:44, 2.5 MiB)',
          'filename': 'clip.mp4',
          'url': 'mxc://b/v'
        }).caption,
        isNull);
    expect(
        ev({
          'msgtype': 'm.image',
          'body': 'look\nDirect URL: https://mxc.example/shot.png',
          'filename': 'shot.png',
          'url': 'mxc://b/1'
        }).caption,
        'look');
  });

  test('state events get human labels or hide, never raw type', () {
    MxEvent ev(String type, Map<String, dynamic> content,
            {String? stateKey, Map<String, dynamic>? prev}) =>
        MxEvent.fromJson({
          'event_id': r'$s',
          'type': type,
          'sender': '@mina:matrix.org',
          'origin_server_ts': 1,
          'state_key': stateKey,
          'content': content,
          if (prev != null) 'unsigned': {'prev_content': prev},
        });
    expect(
        ev('m.room.member', {'membership': 'join', 'displayname': 'Mina'},
                stateKey: '@mina:matrix.org')
            .systemLabel,
        'Mina joined the room');
    expect(
        ev('m.room.member', {'membership': 'leave'},
            stateKey: '@mina:matrix.org',
            prev: {'membership': 'join'}).systemLabel,
        'mina left the room');
    expect(
        ev('m.room.member', {'membership': 'join', 'displayname': 'Mina'},
            stateKey: '@mina:matrix.org',
            prev: {'membership': 'join', 'displayname': 'Mina'}).systemLabel,
        isNull);
    expect(
        ev(
                'org.matrix.msc3401.call.member',
                {
                  'memberships': [
                    {'application': 'm.call'}
                  ]
                },
                stateKey: '@mina:matrix.org')
            .systemLabel,
        'mina joined the call');
    expect(
        ev('org.matrix.msc3401.call.member', {'memberships': []},
                stateKey: '@mina:matrix.org')
            .systemLabel,
        'mina left the call');
    expect(
        ev('m.room.topic', {'topic': 'x'}, stateKey: '').systemLabel, isNull);
  });

  test('video poster display size preserves aspect, no upscale/crop', () {
    MxEvent v(Map<String, dynamic> info) => MxEvent.fromJson({
          'event_id': r'$v',
          'type': 'm.room.message',
          'sender': '@a:b',
          'origin_server_ts': 1,
          'content': {'msgtype': 'm.video', 'body': 'c.mp4', 'info': info}
        });
    expect(v({'w': 376, 'h': 78}).posterDisplaySize, (376.0, 78.0));
    expect(v({'w': 1920, 'h': 1080}).posterDisplaySize, (420.0, 236.25));
    expect(v({'w': 720, 'h': 1280}).posterDisplaySize, (180.0, 320.0));
    // thumbnail_info wins over video dims for the poster box
    expect(
        v({
          'w': 1920,
          'h': 1080,
          'thumbnail_info': {'w': 320, 'h': 180}
        }).posterDisplaySize,
        (320.0, 180.0));
    expect(v({}).posterDisplaySize, (420.0, 236.0));
  });
}

void notificationsTests() {
  MatrixClient client(MatrixRequest req) {
    final c = MatrixClient(request: req);
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    return c;
  }

  Map<String, dynamic> notif(String room, String id, int ts,
          {bool read = false, bool highlight = true, String body = 'ping'}) =>
      {
        'room_id': room,
        'read': read,
        'ts': ts,
        'actions': [
          'notify',
          if (highlight) {'set_tweak': 'highlight', 'value': true},
        ],
        'event': {
          'event_id': id,
          'type': 'm.room.message',
          'sender': '@mina:matrix.org',
          'origin_server_ts': ts,
          'content': {'msgtype': 'm.text', 'body': body},
        },
      };

  test('fetchNotifications endpoint, only=highlight, limit/from, parse',
      () async {
    final seen = <Uri>[];
    final c = client((method, uri, {json, form, auth = true}) async {
      expect(method, 'GET');
      expect(auth, isTrue);
      seen.add(uri);
      if (uri.queryParameters['from'] == null) {
        return {
          'notifications': [
            notif('!a:matrix.org', r'$n1', 3000),
            notif('!b:matrix.org', r'$n2', 2000, read: true, highlight: false),
          ],
          'next_token': 'tok2',
        };
      }
      return {
        'notifications': [notif('!a:matrix.org', r'$n3', 1000, read: true)],
      };
    });

    final page = await c.fetchNotifications(onlyHighlight: true, limit: 24);
    expect(seen.single.path, '/_matrix/client/v3/notifications');
    expect(seen.single.queryParameters, {'only': 'highlight', 'limit': '24'});
    expect(page.nextToken, 'tok2');
    expect(page.notifications.length, 2);
    final first = page.notifications.first;
    expect(first.roomId, '!a:matrix.org');
    expect(first.event.id, r'$n1');
    expect(first.event.body, 'ping');
    expect(first.read, isFalse);
    expect(first.ts, 3000);
    expect(first.highlight, isTrue);
    expect(page.notifications.last.read, isTrue);
    expect(page.notifications.last.highlight, isFalse);

    final page2 = await c.fetchNotifications(from: page.nextToken);
    expect(seen.last.queryParameters, {'limit': '24', 'from': 'tok2'});
    expect(page2.nextToken, isNull);
    expect(page2.notifications.single.event.id, r'$n3');
  });

  test('merge server + loaded mentions dedupes room+event, sorts, read flags',
      () {
    final c = client((method, uri, {json, form, auth = true}) async => null);
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'notification_count': 1,
          'timeline': [
            {
              'event_id': r'$old-mention',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {
                'msgtype': 'm.text',
                'body': 'old @me:matrix.org',
                'm.mentions': {
                  'user_ids': ['@me:matrix.org']
                },
              },
            },
            {
              'event_id': r'$dup',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 4000,
              'content': {
                'msgtype': 'm.text',
                'body': 'dup @me:matrix.org',
                'm.mentions': {
                  'user_ids': ['@me:matrix.org']
                },
              },
            },
            {
              'event_id': r'$mine',
              'type': 'm.room.message',
              'sender': '@me:matrix.org',
              'origin_server_ts': 5000,
              'content': {'msgtype': 'm.text', 'body': '@me:matrix.org self'},
            },
          ],
        },
      },
    });
    final server = [
      // Same room+event as a loaded mention: server copy (read) wins.
      MxNotification.fromJson(
          notif('!a:matrix.org', r'$dup', 4000, read: true)),
      MxNotification.fromJson(notif('!z:matrix.org', r'$srv', 6000)),
    ];
    final merged = mergeNotifications(server, c.roomList, '@me:matrix.org');
    expect(merged.map((n) => n.event.id), [r'$srv', r'$dup', r'$old-mention']);
    expect(merged[1].read, isTrue); // server flag, not loaded unread tail
    expect(merged[2].read, isTrue); // before unread tail
    expect(merged[2].highlight, isTrue);
    expect(merged.first.read, isFalse);
  });

  test('fetchEventContext loads unloaded event into new room shell', () async {
    final seen = <Uri>[];
    final c = client((method, uri, {json, form, auth = true}) async {
      seen.add(uri);
      Map<String, dynamic> ev(String id, int ts, String body) => {
            'event_id': id,
            'type': 'm.room.message',
            'sender': '@mina:matrix.org',
            'origin_server_ts': ts,
            'content': {'msgtype': 'm.text', 'body': body},
          };
      return {
        'start': 's1',
        'end': 'e1',
        'events_before': [ev(r'$before', 1000, 'before')],
        'event': ev(r'$target', 2000, 'target ping'),
        'events_after': [ev(r'$after', 3000, 'after')],
      };
    });
    final room = await c.fetchEventContext('!b:matrix.org', r'$target');
    expect(seen.single.path,
        '/_matrix/client/v3/rooms/!b%3Amatrix.org/context/%24target');
    expect(c.rooms['!b:matrix.org'], same(room));
    expect(room.events.map((e) => e.id), [r'$before', r'$target', r'$after']);
    expect(room.prevBatch, 's1');
    // Re-fetch dedupes.
    await c.fetchEventContext('!b:matrix.org', r'$target');
    expect(room.events.length, 3);
  });
}

void parityTests() {
  test('local merge: replies to me, @localpart, read receipt state', () {
    final c =
        MatrixClient(request: (m, u, {json, form, auth = true}) async => null);
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    Map<String, dynamic> ev(String id, String sender, int ts, String body,
            {String? replyTo}) =>
        {
          'event_id': id,
          'type': 'm.room.message',
          'sender': sender,
          'origin_server_ts': ts,
          'content': {
            'msgtype': 'm.text',
            'body': body,
            if (replyTo != null)
              'm.relates_to': {
                'm.in_reply_to': {'event_id': replyTo}
              },
          },
        };
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'notification_count': 5,
          'timeline': [
            ev(r'$mine', '@me:matrix.org', 1000, 'my message'),
            ev(r'$reply', '@mina:matrix.org', 2000, 'replying',
                replyTo: r'$mine'),
            ev(r'$local', '@jon:matrix.org', 3000, 'hey @me look'),
            ev(r'$after', '@mina:matrix.org', 4000, 'hey @me again'),
            ev(r'$noise', '@jon:matrix.org', 5000, 'nothing'),
          ],
        },
      },
      'extensions': {
        'receipts': {
          'rooms': {
            '!a:matrix.org': {
              '@me:matrix.org': {
                'm.read': {'event_id': r'$local'}
              }
            }
          }
        }
      },
    });
    expect(c.rooms['!a:matrix.org']!.readReceiptEventId, r'$local');
    final merged = mergeNotifications([], c.roomList, '@me:matrix.org');
    expect(merged.map((n) => n.event.id), [r'$after', r'$local', r'$reply']);
    expect(merged.map((n) => n.read), [false, true, true]);
  });

  test('searchMessages posts /search and parses room hits', () async {
    Uri? seenUri;
    Object? seenBody;
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      seenUri = uri;
      seenBody = json;
      return {
        'search_categories': {
          'room_events': {
            'results': [
              {
                'result': {
                  'event_id': r'$hit',
                  'room_id': '!z:matrix.org',
                  'type': 'm.room.message',
                  'sender': '@mina:matrix.org',
                  'origin_server_ts': 7000,
                  'content': {'msgtype': 'm.text', 'body': 'needle here'},
                }
              }
            ]
          }
        }
      };
    });
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    final hits = await c.searchMessages('needle');
    expect(seenUri!.path, '/_matrix/client/v3/search');
    expect(
        (((seenBody as Map)['search_categories'] as Map)['room_events']
            as Map)['search_term'],
        'needle');
    expect(hits.single.$1, '!z:matrix.org');
    expect(hits.single.$2.body, 'needle here');
    expect(c.rooms.containsKey('!z:matrix.org'), isTrue);
  });

  test('fetchNotifications repeating next_token ends pagination', () async {
    final c = MatrixClient(
        request: (m, u, {json, form, auth = true}) async => {
              'notifications': [],
              'next_token': 'same',
            });
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    final page = await c.fetchNotifications(from: 'same');
    expect(page.nextToken, isNull);
  });
}
