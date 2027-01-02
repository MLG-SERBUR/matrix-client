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
  spaceTests();
  hierarchyTests();
  polishTests();
  pinsTests();
  batchTests();
  editDedupeTests();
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

void spaceTests() {
  Map<String, dynamic> room(String name,
          {bool space = false,
          String? avatar,
          List<Map<String, dynamic>> children = const [],
          int ts = 0}) =>
      {
        'name': name,
        'required_state': [
          {
            'type': 'm.room.create',
            'state_key': '',
            'content': {if (space) 'type': 'm.space'}
          },
          if (avatar != null)
            {
              'type': 'm.room.avatar',
              'state_key': '',
              'content': {'url': avatar}
            },
          ...children,
        ],
        'timeline': [
          if (ts > 0)
            {
              'event_id': '\$m$name',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': {'msgtype': 'm.text', 'body': 'hi from $name'}
            }
        ],
      };
  Map<String, dynamic> child(String id,
          {bool suggested = false, String? order}) =>
      {
        'type': 'm.space.child',
        'state_key': id,
        'content': {
          'via': ['matrix.org'],
          if (suggested) 'suggested': true,
          if (order != null) 'order': order,
        }
      };

  MatrixClient hierarchy() {
    final c = MatrixClient();
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!root:matrix.org': room('Root Space',
            space: true,
            ts: 1500,
            avatar: 'mxc://matrix.org/rootavatar',
            children: [
              child('!alpha:matrix.org', suggested: true, order: 'a'),
              child('!nested:matrix.org'),
              child('!gone:matrix.org'), // not joined/loaded: skipped
            ]),
        '!nested:matrix.org': room('Nested Space',
            space: true, ts: 2500, children: [child('!beta:matrix.org')]),
        '!alpha:matrix.org': room('Alpha Room', ts: 2000),
        '!beta:matrix.org': room('Beta Room', ts: 3000),
        '!outside:matrix.org': room('Outside Room', ts: 4000),
      },
    });
    return c;
  }

  test('space hierarchy: children parsed, recursive filter, Home = all', () {
    final c = hierarchy();
    final root = c.rooms['!root:matrix.org']!;
    expect(root.isSpaceRoom, isTrue);
    expect(root.avatarMxc, 'mxc://matrix.org/rootavatar');
    final alpha = root.spaceChildren['!alpha:matrix.org']!;
    expect(alpha.via, ['matrix.org']);
    expect(alpha.suggested, isTrue);
    expect(alpha.order, 'a');

    // Root includes direct + nested-subspace rooms, not outside.
    expect(c.roomsForSpace('!root:matrix.org').map((r) => r.displayName),
        ['Beta Room', 'Alpha Room']);
    expect(c.roomsForSpace('!nested:matrix.org').map((r) => r.displayName),
        ['Beta Room']);
    expect(c.roomsForSpace(null).map((r) => r.displayName),
        ['Outside Room', 'Beta Room', 'Alpha Room']);
    expect(
        c.childSpacesOf('!root:matrix.org').single.displayName, 'Nested Space');
    // Rail tree: alphabetical roots, nested under its parent.
    expect(c.spaces.map((r) => r.displayName), ['Root Space', 'Nested Space']);
    expect(c.spaceTree().map((t) => (t.$1.displayName, t.$2)),
        [('Root Space', 0), ('Nested Space', 1)]);
    c.rooms['!alpha:matrix.org']!.notificationCount = 3;
    c.rooms['!beta:matrix.org']!.notificationCount = 2;
    expect(c.spaceUnread('!root:matrix.org'), 5);
  });

  test('sync request asks m.space.child in list + space subscription', () {
    final c = hierarchy()
      ..selectedSpaceId = '!root:matrix.org'
      ..selectedRoomId = '!alpha:matrix.org';
    final req = c.syncRequest();
    final listState =
        ((req['lists'] as Map)['all'] as Map)['required_state'] as List;
    expect(listState, contains(equals(['m.space.child', '*'])));
    final subs = req['room_subscriptions'] as Map;
    expect(subs.keys, containsAll(['!root:matrix.org', '!alpha:matrix.org']));
    expect((subs['!root:matrix.org'] as Map)['required_state'],
        contains(equals(['m.space.child', '*'])));
  });

  test('child removal and hierarchy cycles', () {
    final c = hierarchy();
    // Empty content removes the child; a cycle back to root must
    // not loop the recursive filter.
    c.applySync({
      'rooms': {
        '!root:matrix.org': {
          'required_state': [
            {
              'type': 'm.space.child',
              'state_key': '!alpha:matrix.org',
              'content': {}
            }
          ]
        },
        '!nested:matrix.org': {
          'timeline': [
            {
              'event_id': r'$cycle',
              'type': 'm.space.child',
              'state_key': '!root:matrix.org',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 5000,
              'content': {
                'via': ['matrix.org']
              }
            }
          ]
        },
      },
    });
    expect(c.roomsForSpace('!root:matrix.org').map((r) => r.displayName),
        ['Beta Room']);
  });
}

void hierarchyTests() {
  test('hierarchy load: unjoined child in space not Home, member avatar',
      () async {
    final seen = <String>[];
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      seen.add('$method $uri');
      if (uri.path.contains('secret')) {
        // Child probe: ordinary room, hierarchy root is itself.
        return {
          'rooms': [
            {'room_id': '!secret:matrix.org', 'name': 'Secret Room'},
          ],
        };
      }
      return {
        'rooms': [
          {
            'room_id': '!root:matrix.org',
            'name': 'Root Space',
            'room_type': 'm.space',
            'children_state': [
              {
                'type': 'm.space.child',
                'state_key': '!secret:matrix.org',
                'content': {
                  'via': ['matrix.org'],
                  'suggested': true
                }
              }
            ],
          },
          {
            'room_id': '!secret:matrix.org',
            'name': 'Secret Room',
            'avatar_url': 'mxc://matrix.org/secret',
            'canonical_alias': '#secret:matrix.org',
          },
        ],
      };
    });
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!root:matrix.org': {
          'name': 'Root Space',
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              'content': {'type': 'm.space'}
            },
            {
              'type': 'm.room.member',
              'state_key': '@mina:matrix.org',
              'content': {
                'membership': 'join',
                'displayname': 'Mina',
                'avatar_url': 'mxc://matrix.org/mina'
              }
            },
          ],
          'timeline': [],
        },
      },
    });
    expect(await c.loadSpaceHierarchy('!root:matrix.org'), isTrue);
    expect(seen.first,
        contains('/_matrix/client/v1/rooms/!root%3Amatrix.org/hierarchy'));
    expect(seen.first, contains('limit=100'));
    // Unclassified direct child probed once as hierarchy root.
    expect(seen, hasLength(2));
    expect(seen.last, contains('!secret%3Amatrix.org/hierarchy'));
    expect(seen.last, contains('max_depth=1'));
    // Reload: verdict cached, no second probe.
    expect(await c.loadSpaceHierarchy('!root:matrix.org'), isTrue);
    expect(seen, hasLength(3));
    expect(seen.last, contains('!root%3Amatrix.org/hierarchy'));
    // Unjoined hierarchy room: inside its space, not Home, not rail.
    expect(
        c.roomsForSpace('!root:matrix.org').single.displayName, 'Secret Room');
    expect(c.roomsForSpace(null), isEmpty);
    expect(c.spaces.single.displayName, 'Root Space');
    expect(c.rooms['!secret:matrix.org']!.alias, '#secret:matrix.org');
    expect(c.rooms['!secret:matrix.org']!.avatarMxc, 'mxc://matrix.org/secret');
    final root = c.rooms['!root:matrix.org']!;
    expect(root.memberAvatars['@mina:matrix.org'], 'mxc://matrix.org/mina');
    expect(root.memberNames['@mina:matrix.org'], 'Mina');
    expect(root.spaceChildren['!secret:matrix.org']!.suggested, isTrue);
  });

  test(
      'JuiceMC subspace: hierarchy children_state/room_type classify, '
      'sticky against untyped sync', () async {
    Map<String, dynamic> syncRoom(
      String name,
      int ts, {
      bool space = false,
      List<String> children = const [],
    }) =>
        {
          'name': name,
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              // JuiceMC's subspace create carries no type at all.
              'content': {if (space) 'type': 'm.space'},
            },
            for (final id in children)
              {
                'type': 'm.space.child',
                'state_key': id,
                'content': {
                  'via': ['matrix.org'],
                },
              },
          ],
          'timeline': [
            {
              'event_id': '\$m$ts',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': {'msgtype': 'm.text', 'body': 'hi $name'},
            },
          ],
        };
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        expect(uri.path, contains('/hierarchy'));
        if (uri.path.contains('alpha')) {
          // Child probe: Alpha is an ordinary room.
          return {
            'rooms': [
              {'room_id': '!alpha:matrix.org', 'name': 'Alpha Room'},
            ],
          };
        }
        return {
          'rooms': [
            {
              'room_id': '!parent:matrix.org',
              'name': 'Parent Space',
              'room_type': 'm.space',
              'children_state': [
                for (final id in [
                  '!juice:matrix.org',
                  '!alpha:matrix.org',
                  '!empty:matrix.org',
                ])
                  {
                    'type': 'm.space.child',
                    'state_key': id,
                    'content': {
                      'via': ['matrix.org'],
                    },
                  },
              ],
            },
            {
              // No room_type: children_state alone must classify it,
              // and its Beta child has no `via`.
              'room_id': '!juice:matrix.org',
              'name': 'JuiceMC',
              'children_state': [
                {
                  'type': 'm.space.child',
                  'state_key': '!beta:matrix.org',
                  'content': {'suggested': true},
                },
                {
                  'type': 'm.space.child',
                  'state_key': '!typed:matrix.org',
                  'content': {
                    'via': ['matrix.org'],
                  },
                },
              ],
            },
            {
              // room_type alone, no children_state.
              'room_id': '!typed:matrix.org',
              'name': 'Typed Space',
              'room_type': 'm.space',
            },
            {
              // children_state with only a removed child still
              // proves it is a space.
              'room_id': '!empty:matrix.org',
              'name': 'Empty Space',
              'children_state': [
                {
                  'type': 'm.space.child',
                  'state_key': '!gone:matrix.org',
                  'content': <String, dynamic>{},
                },
              ],
            },
            {'room_id': '!alpha:matrix.org', 'name': 'Alpha Room'},
            {'room_id': '!beta:matrix.org', 'name': 'Beta Room'},
          ],
        };
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    c.applySync({
      'rooms': {
        '!parent:matrix.org': syncRoom(
          'Parent Space',
          1500,
          space: true,
          children: ['!juice:matrix.org', '!alpha:matrix.org'],
        ),
        '!juice:matrix.org': syncRoom('JuiceMC', 2500),
        '!alpha:matrix.org': syncRoom('Alpha Room', 2000),
        '!beta:matrix.org': syncRoom('Beta Room', 3000),
        '!outside:matrix.org': syncRoom('Outside Room', 4000),
      },
    });
    // Bug repro: before hierarchy, JuiceMC is an ordinary room row.
    expect(c.rooms['!juice:matrix.org']!.isSpaceRoom, isFalse);
    expect(c.childSpacesOf('!parent:matrix.org'), isEmpty);

    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    final juice = c.rooms['!juice:matrix.org']!;
    expect(juice.isSpaceRoom, isTrue);
    expect(c.rooms['!typed:matrix.org']!.isSpaceRoom, isTrue);
    expect(c.rooms['!empty:matrix.org']!.isSpaceRoom, isTrue);
    // Child spaces: order hint, then name (Elephano parity).
    expect(c.childSpacesOf('!parent:matrix.org').map((r) => r.displayName), [
      'Empty Space',
      'JuiceMC',
    ]);
    expect(
      c.childSpacesOf('!juice:matrix.org').single.displayName,
      'Typed Space',
    );
    // Filter recurses through the subspace; subspace itself is
    // not a room row in parent, Home, or its own list.
    expect(c.roomsForSpace('!parent:matrix.org').map((r) => r.displayName), [
      'Beta Room',
      'Alpha Room',
    ]);
    expect(c.roomsForSpace('!juice:matrix.org').map((r) => r.displayName), [
      'Beta Room',
    ]);
    expect(c.roomsForSpace(null).map((r) => r.displayName), [
      'Outside Room',
      'Beta Room',
      'Alpha Room',
    ]);
    expect(c.parentSpaceOf('!juice:matrix.org')!.displayName, 'Parent Space');
    expect(c.parentSpaceOf('!parent:matrix.org'), isNull);

    // Later untyped sync create must not demote it again.
    c.applySync({
      'rooms': {'!juice:matrix.org': syncRoom('JuiceMC', 2500)},
    });
    expect(juice.isSpaceRoom, isTrue);
    expect(c.childSpacesOf('!parent:matrix.org').map((r) => r.displayName),
        contains('JuiceMC'));
  });

  test(
      'child probe: untyped subspace omitted by parent hierarchy '
      'classifies as subspace, verdicts cached', () async {
    final seen = <String>[];
    Map<String, dynamic> childState(String id) => {
          'type': 'm.space.child',
          'state_key': id,
          'content': {
            'via': ['matrix.org'],
          },
        };
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        seen.add('$uri');
        if (uri.path.contains('juice')) {
          // Probe root: untyped, but its children_state proves
          // it is a space and populates its direct children.
          return {
            'rooms': [
              {
                'room_id': '!juice:matrix.org',
                'name': 'JuiceMC',
                'children_state': [childState('!beta:matrix.org')],
              },
              {'room_id': '!beta:matrix.org', 'name': 'Beta Room'},
            ],
          };
        }
        if (uri.path.contains('alpha')) {
          return {
            'rooms': [
              {'room_id': '!alpha:matrix.org', 'name': 'Alpha Room'},
            ],
          };
        }
        // Parent hierarchy: server recurses only into typed
        // spaces, so JuiceMC's entry has neither room_type nor
        // children_state and Beta is absent entirely.
        return {
          'rooms': [
            {
              'room_id': '!parent:matrix.org',
              'name': 'Parent Space',
              'room_type': 'm.space',
              'children_state': [
                childState('!juice:matrix.org'),
                childState('!alpha:matrix.org'),
              ],
            },
            {'room_id': '!juice:matrix.org', 'name': 'JuiceMC'},
            {'room_id': '!alpha:matrix.org', 'name': 'Alpha Room'},
          ],
        };
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    Map<String, dynamic> syncRoom(String name, int ts,
            {bool space = false, List<String> children = const []}) =>
        {
          'name': name,
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              'content': {if (space) 'type': 'm.space'},
            },
            for (final id in children) childState(id),
          ],
          'timeline': [
            {
              'event_id': '\$m$ts',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': {'msgtype': 'm.text', 'body': 'hi $name'},
            },
          ],
        };
    c.applySync({
      'rooms': {
        '!parent:matrix.org': syncRoom('Parent Space', 1500,
            space: true, children: ['!juice:matrix.org', '!alpha:matrix.org']),
        '!juice:matrix.org': syncRoom('JuiceMC', 2500),
        '!alpha:matrix.org': syncRoom('Alpha Room', 2000),
        '!beta:matrix.org': syncRoom('Beta Room', 3000),
        '!outside:matrix.org': syncRoom('Outside Room', 4000),
      },
    });
    expect(c.rooms['!juice:matrix.org']!.isSpaceRoom, isFalse);
    expect(c.childSpacesOf('!parent:matrix.org'), isEmpty);

    var emissions = 0;
    final sub = c.changes.stream.listen((_) => emissions++);
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();
    // Parent hierarchy, then one capped probe per direct child;
    // Beta is not a direct child and is never probed.
    expect(seen, hasLength(3));
    expect(seen[0], contains('!parent%3Amatrix.org/hierarchy'));
    expect(seen.skip(1).every((u) => u.contains('max_depth=1')), isTrue);
    expect(seen.where((u) => u.contains('beta')), isEmpty);
    // Parent load + JuiceMC classification each emit.
    expect(emissions, greaterThanOrEqualTo(2));

    expect(c.rooms['!juice:matrix.org']!.isSpaceRoom, isTrue);
    expect(c.childSpacesOf('!parent:matrix.org').map((r) => r.displayName),
        ['JuiceMC']);
    expect(c.roomsForSpace('!parent:matrix.org').map((r) => r.displayName),
        ['Beta Room', 'Alpha Room']);
    expect(c.roomsForSpace('!juice:matrix.org').map((r) => r.displayName),
        ['Beta Room']);
    expect(c.roomsForSpace(null).map((r) => r.displayName),
        ['Outside Room', 'Beta Room', 'Alpha Room']);
    expect(c.parentSpaceOf('!juice:matrix.org')!.displayName, 'Parent Space');

    // Reload: both verdicts cached, only the parent refetches.
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(seen, hasLength(4));
    expect(seen.last, contains('!parent%3Amatrix.org/hierarchy'));
  });

  test('child probe cap: batch per load, cache resumes next load', () async {
    final total = MatrixClient.childProbeCap + 5;
    String id(int i) => '!r${i.toString().padLeft(2, '0')}:matrix.org';
    String name(int i) => 'Room ${i.toString().padLeft(2, '0')}';
    var probes = 0;
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        final roomId = uri.pathSegments[uri.pathSegments.length - 2];
        if (uri.queryParameters['max_depth'] == '1') {
          probes++;
          return {
            'rooms': [
              {'room_id': roomId, 'name': roomId},
            ],
          };
        }
        return {
          'rooms': [
            {
              'room_id': '!parent:matrix.org',
              'name': 'Parent Space',
              'room_type': 'm.space',
              'children_state': [
                for (var i = 0; i < total; i++)
                  {
                    'type': 'm.space.child',
                    'state_key': id(i),
                    'content': {
                      'via': ['matrix.org'],
                    },
                  },
              ],
            },
            for (var i = 0; i < total; i++) {'room_id': id(i), 'name': name(i)},
          ],
        };
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(probes, MatrixClient.childProbeCap);
    expect(c.childSpacesOf('!parent:matrix.org'), isEmpty);
    // Next load probes only the remaining children.
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(probes, total);
    // All verdicts cached: no more probes.
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(probes, total);
  });

  test(
      'child probe failures: isolated, 403 cached, transient '
      'retried, joining evicts', () async {
    final counts = <String, int>{};
    Map<String, dynamic> childState(String id, String order) => {
          'type': 'm.space.child',
          'state_key': id,
          'content': {
            'via': ['matrix.org'],
            'order': order,
          },
        };
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        final roomId = uri.pathSegments[uri.pathSegments.length - 2];
        counts[roomId] = (counts[roomId] ?? 0) + 1;
        if (roomId.contains('forbidden')) {
          throw Exception('HTTP 403: M_FORBIDDEN: not joined');
        }
        if (roomId.contains('flaky') && counts[roomId] == 1) {
          throw Exception('HTTP 500: boom');
        }
        if (roomId.contains('juice')) {
          return {
            'rooms': [
              {
                'room_id': '!juice:matrix.org',
                'name': 'JuiceMC',
                'children_state': [childState('!beta:matrix.org', 'a')],
              },
              {'room_id': '!beta:matrix.org', 'name': 'Beta Room'},
            ],
          };
        }
        if (uri.queryParameters['max_depth'] == '1') {
          return {
            'rooms': [
              {'room_id': roomId, 'name': roomId},
            ],
          };
        }
        return {
          'rooms': [
            {
              'room_id': '!parent:matrix.org',
              'name': 'Parent Space',
              'room_type': 'm.space',
              'children_state': [
                childState('!forbidden:matrix.org', 'a'),
                childState('!juice:matrix.org', 'b'),
                childState('!flaky:matrix.org', 'c'),
              ],
            },
            {'room_id': '!forbidden:matrix.org', 'name': 'Forbidden'},
            {'room_id': '!juice:matrix.org', 'name': 'JuiceMC'},
            {'room_id': '!flaky:matrix.org', 'name': 'Flaky Room'},
          ],
        };
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    // Forbidden first does not block JuiceMC or fail the load.
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(c.childSpacesOf('!parent:matrix.org').map((r) => r.displayName),
        ['JuiceMC']);
    expect(counts['!forbidden:matrix.org'], 1);
    expect(counts['!flaky:matrix.org'], 1);
    // Reload: 403 verdict cached, transient failure retried.
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(counts['!forbidden:matrix.org'], 1);
    expect(counts['!juice:matrix.org'], 1);
    expect(counts['!flaky:matrix.org'], 2);
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(counts['!flaky:matrix.org'], 2);
    // Joining the forbidden room evicts its cached verdict.
    c.applySync({
      'rooms': {
        '!forbidden:matrix.org': {'name': 'Forbidden', 'timeline': []},
      },
    });
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(counts['!forbidden:matrix.org'], 2);
  });

  test('child probe rate limit stops batch, next load resumes', () async {
    final counts = <String, int>{};
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        final roomId = uri.pathSegments[uri.pathSegments.length - 2];
        counts[roomId] = (counts[roomId] ?? 0) + 1;
        if (roomId.contains('aaa') && counts[roomId] == 1) {
          throw Exception('HTTP 429: M_LIMIT_EXCEEDED: slow down');
        }
        if (uri.queryParameters['max_depth'] == '1') {
          return {
            'rooms': [
              {'room_id': roomId, 'name': roomId},
            ],
          };
        }
        return {
          'rooms': [
            {
              'room_id': '!parent:matrix.org',
              'name': 'Parent Space',
              'room_type': 'm.space',
              'children_state': [
                for (final id in [
                  '!aaa:matrix.org',
                  '!bbb:matrix.org',
                  '!ccc:matrix.org',
                ])
                  {
                    'type': 'm.space.child',
                    'state_key': id,
                    'content': {
                      'via': ['matrix.org'],
                    },
                  },
              ],
            },
            {'room_id': '!aaa:matrix.org', 'name': 'Aaa Room'},
            {'room_id': '!bbb:matrix.org', 'name': 'Bbb Room'},
            {'room_id': '!ccc:matrix.org', 'name': 'Ccc Room'},
          ],
        };
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(counts['!aaa:matrix.org'], 1);
    expect(counts['!bbb:matrix.org'], isNull);
    expect(counts['!ccc:matrix.org'], isNull);
    expect(await c.loadSpaceHierarchy('!parent:matrix.org'), isTrue);
    expect(counts['!aaa:matrix.org'], 2);
    expect(counts['!bbb:matrix.org'], 1);
    expect(counts['!ccc:matrix.org'], 1);
  });
}

void polishTests() {
  test('reactions aggregate, reply fallback stripped, edit/redacted, preview',
      () {
    final c = MatrixClient();
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    Map<String, dynamic> ev(
            String id, String type, int ts, Map<String, dynamic> content,
            {Map<String, dynamic>? unsigned}) =>
        {
          'event_id': id,
          'type': type,
          'sender': '@mina:matrix.org',
          'origin_server_ts': ts,
          'content': content,
          if (unsigned != null) 'unsigned': unsigned,
        };
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            ev(r'$orig', 'm.room.message', 1000,
                {'msgtype': 'm.text', 'body': 'original text'}),
            ev(r'$reply', 'm.room.message', 2000, {
              'msgtype': 'm.text',
              'body': '> <@mina:matrix.org> original text\n\nmy reply',
              'm.relates_to': {
                'm.in_reply_to': {'event_id': r'$orig'}
              },
            }),
            ev(r'$r1', 'm.reaction', 3000, {
              'm.relates_to': {
                'rel_type': 'm.annotation',
                'event_id': r'$orig',
                'key': '👍',
              }
            }),
            ev(r'$r2', 'm.reaction', 3100, {
              'm.relates_to': {
                'rel_type': 'm.annotation',
                'event_id': r'$orig',
                'key': '👍',
              }
            }),
            ev(r'$r3', 'm.reaction', 3200, {
              'm.relates_to': {
                'rel_type': 'm.annotation',
                'event_id': r'$orig',
                'key': '🎉',
              }
            }),
            ev(r'$edit', 'm.room.message', 4000, {
              'msgtype': 'm.text',
              'body': '* fixed text',
              'm.new_content': {'msgtype': 'm.text', 'body': 'fixed text'},
              'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'},
            }),
            ev(r'$gone', 'm.room.message', 5000, {}, unsigned: {
              'redacted_because': {'type': 'm.room.redaction'}
            }),
            ev(r'$img', 'm.room.message', 6000, {
              'msgtype': 'm.image',
              'body': 'IMG_1234.jpg',
              'url': 'mxc://matrix.org/img',
            }),
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    expect(room.reactions[r'$orig'], [('👍', 2), ('🎉', 1)]);
    final byId = {for (final e in room.events) e.id: e};
    expect(byId[r'$reply']!.displayBody, 'my reply');
    expect(byId[r'$edit']!.displayBody, 'fixed text');
    expect(byId[r'$edit']!.edited, isTrue);
    expect(byId[r'$gone']!.redacted, isTrue);
    expect(byId[r'$gone']!.previewText, 'Message deleted');
    // Preview: media kind label, never the bare filename.
    expect(room.preview, 'mina: 📷 Photo');
  });

  test('heartbeat sync with no visible change emits nothing', () async {
    final c = MatrixClient();
    var emissions = 0;
    final sub = c.changes.stream.listen((_) => emissions++);
    final sync = {
      'pos': 'p1',
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'notification_count': 1,
          'timeline': [
            {
              'event_id': r'$1',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {'msgtype': 'm.text', 'body': 'hi'},
            }
          ],
        },
      },
    };
    c.applySync(sync);
    await Future<void>.delayed(Duration.zero);
    expect(emissions, 1);
    c.applySync(sync); // identical heartbeat
    c.applySync({'pos': 'p2', 'rooms': <String, dynamic>{}});
    await Future<void>.delayed(Duration.zero);
    expect(emissions, 1);
    await sub.cancel();
  });

  test('child spaces sort by order hint then name', () {
    final c = MatrixClient();
    Map<String, dynamic> space(String name, List<(String, String?)> children) =>
        {
          'name': name,
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              'content': {'type': 'm.space'}
            },
            for (final (id, order) in children)
              {
                'type': 'm.space.child',
                'state_key': id,
                'content': {
                  'via': ['matrix.org'],
                  if (order != null) 'order': order,
                }
              },
          ],
          'timeline': [],
        };
    c.applySync({
      'rooms': {
        '!root:matrix.org': space('Root', [
          ('!zeta:matrix.org', null),
          ('!beta:matrix.org', 'b'),
          ('!alpha:matrix.org', 'a'),
        ]),
        '!alpha:matrix.org': space('Alpha', []),
        '!beta:matrix.org': space('Beta', []),
        '!zeta:matrix.org': space('Zeta', []),
      },
    });
    expect(c.childSpacesOf('!root:matrix.org').map((r) => r.displayName),
        ['Alpha', 'Beta', 'Zeta']);
  });
}

void pinsTests() {
  Map<String, dynamic> pinState(
    List<String> ids, {
    List<String>? prev,
    String sender = '@mod:matrix.org',
  }) =>
      {
        'event_id': r'$pins',
        'type': 'm.room.pinned_events',
        'state_key': '',
        'sender': sender,
        'origin_server_ts': 5000,
        'content': {'pinned': ids},
        if (prev != null)
          'unsigned': {
            'prev_content': {'pinned': prev},
          },
      };

  test('pinned_events required_state, parse/dedupe/replace/clear, labels', () {
    final c = MatrixClient();
    final req = c.syncRequest();
    final listState =
        (((req['lists'] as Map)['all'] as Map)['required_state'] as List);
    expect(listState, contains(equals(['m.room.pinned_events', ''])));
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'required_state': [
            pinState([r'$p1', r'$p2', r'$p1', '']),
          ],
          'timeline': [],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    expect(room.pinnedEventIds, [r'$p1', r'$p2']);
    // Timeline state replaces outright, order as listed.
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'timeline': [
            pinState([r'$p2', r'$p3'], prev: [r'$p1', r'$p2']),
          ],
        },
      },
    });
    expect(room.pinnedEventIds, [r'$p2', r'$p3']);
    // Empty list clears; missing key clears too.
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'required_state': [pinState([])],
        },
      },
    });
    expect(room.pinnedEventIds, isEmpty);
    // Human labels, never the raw type.
    expect(
      MxEvent.fromJson(pinState([r'$x'], prev: [])).systemLabel,
      'mod pinned a message',
    );
    expect(
      MxEvent.fromJson(pinState([], prev: [r'$x', r'$y'])).systemLabel,
      'mod unpinned 2 messages',
    );
    expect(
      MxEvent.fromJson(pinState([r'$x'], prev: [r'$x'])).systemLabel,
      isNull,
    );
  });

  test(
      'fetchPinnedEvents: loaded free, unloaded fetched+cached, '
      'failure is a null slot, order kept', () async {
    final seen = <String>[];
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        seen.add('$method $uri');
        if (uri.pathSegments.last == r'$old') {
          return {
            'event_id': r'$old',
            'type': 'm.room.message',
            'sender': '@mina:matrix.org',
            'origin_server_ts': 100,
            'content': {'msgtype': 'm.text', 'body': 'old pinned'},
          };
        }
        throw Exception('HTTP 404: not found');
      },
    );
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'required_state': [
            pinState([r'$old', r'$gone', r'$loaded']),
          ],
          'timeline': [
            {
              'event_id': r'$loaded',
              'type': 'm.room.message',
              'sender': '@jon:matrix.org',
              'origin_server_ts': 9000,
              'content': {'msgtype': 'm.text', 'body': 'loaded pinned'},
            },
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    final pins = await c.fetchPinnedEvents(room);
    expect(pins.map((e) => e?.body), ['old pinned', null, 'loaded pinned']);
    expect(seen.length, 2);
    expect(seen.first, contains(r'/rooms/!a%3Amatrix.org/event/%24old'));
    // Preview fetch does not splice the old event into the timeline.
    expect(room.events.map((e) => e.id), [r'$loaded']);
    // Cached: only the failing one retries.
    await c.fetchPinnedEvents(room);
    expect(seen.length, 3);
    expect(seen.last, contains(r'/event/%24gone'));
  });
}

/// Threads, polls, custom emoji/stickers, read receipts,
/// presence, media gallery data, spoiler media, link previews.
/// All read-only: no test (or code path) sends an event.
void batchTests() {
  MatrixClient clientWith(
      Future<dynamic> Function(String, Uri,
              {Object? json, Map<String, String>? form, bool auth})?
          handler) {
    final c = MatrixClient(request: handler)..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    return c;
  }

  Map<String, dynamic> ev(
          String id, String sender, int ts, Map<String, dynamic> content,
          {String type = 'm.room.message', Map<String, dynamic>? unsigned}) =>
      {
        'event_id': id,
        'type': type,
        'sender': sender,
        'origin_server_ts': ts,
        'content': content,
        if (unsigned != null) 'unsigned': unsigned,
      };

  test(
      'threads: loaded grouping, bundled summary, /threads + '
      '/relations fetch with root context', () async {
    final seen = <String>[];
    final c = clientWith((method, uri, {json, form, auth = true}) async {
      seen.add(uri.toString());
      if (uri.path.endsWith('/threads')) {
        return {
          'chunk': [
            ev(r'$root2', '@jon:matrix.org', 500, {
              'msgtype': 'm.text',
              'body': 'old root'
            }, unsigned: {
              'm.relations': {
                'm.thread': {
                  'count': 3,
                  'current_user_participated': true,
                  'latest_event': ev(r'$t9', '@mina:matrix.org', 900,
                      {'msgtype': 'm.text', 'body': 'latest reply'}),
                }
              }
            }),
          ]
        };
      }
      if (uri.path.contains('/context/')) {
        return {
          'event': ev(r'$root2', '@jon:matrix.org', 500,
              {'msgtype': 'm.text', 'body': 'old root'}),
          'events_before': [],
          'events_after': [],
          'start': 's1',
        };
      }
      if (uri.path.contains('/relations/')) {
        return {
          'chunk': [
            ev(r'$t9', '@mina:matrix.org', 900, {
              'msgtype': 'm.text',
              'body': 'latest reply',
              'm.relates_to': {
                'rel_type': 'm.thread',
                'event_id': r'$root2',
                'is_falling_back': true,
                'm.in_reply_to': {'event_id': r'$root2'},
              },
            }),
            ev(r'$t8', '@me:matrix.org', 800, {
              'msgtype': 'm.text',
              'body': 'my reply',
              'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root2'},
            }),
          ]
        };
      }
      throw Exception('unexpected $uri');
    });
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            ev(r'$root', '@mina:matrix.org', 1000,
                {'msgtype': 'm.text', 'body': 'root message'}),
            ev(r'$r1', '@jon:matrix.org', 2000, {
              'msgtype': 'm.text',
              'body': 'thread reply',
              'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'},
            }),
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    expect(room.threads.single.count, 1);
    expect(room.threads.single.latest!.body, 'thread reply');
    // Room preview skips thread replies.
    expect(room.preview, contains('root message'));

    final threads = await c.fetchThreads(room);
    expect(seen.single, contains('/v1/rooms/!a%3Amatrix.org/threads'));
    expect(seen.single, contains('include=all'));
    expect(threads.length, 2);
    final fetched = threads.firstWhere((t) => t.rootId == r'$root2');
    expect(fetched.count, 3); // bundle knows more than loaded
    expect(fetched.participated, isTrue);
    expect(fetched.latest!.body, 'latest reply');
    // Listing threads does not splice the old root in.
    expect(room.events.map((e) => e.id), isNot(contains(r'$root2')));

    final thread = await c.fetchThread(room, r'$root2');
    expect(seen[1], contains('/context/%24root2'));
    expect(seen[2], contains('/relations/%24root2/m.thread'));
    expect(seen[2], contains('recurse=true'));
    expect(thread.root!.body, 'old root');
    expect(thread.replies.map((e) => e.body),
        ['my reply', 'latest reply']); // oldest first
  });

  test(
      'polls: stable+unstable parse, tally rules, undisclosed, '
      'valid end, spoiled vote', () {
    final c = clientWith(null);
    Map<String, dynamic> pollStart(String id, int ts,
            {bool stable = true, String kind = 'm.disclosed'}) =>
        ev(
            id,
            '@mina:matrix.org',
            ts,
            stable
                ? {
                    'm.poll': {
                      'question': {
                        'm.text': [
                          {'body': 'Best pet?', 'mimetype': 'text/plain'}
                        ]
                      },
                      'kind': kind,
                      'max_selections': 1,
                      'answers': [
                        {
                          'm.id': 'cats',
                          'm.text': [
                            {'body': 'Cats'}
                          ]
                        },
                        {
                          'm.id': 'dogs',
                          'm.text': [
                            {'body': 'Dogs'}
                          ]
                        },
                      ],
                    },
                    'm.text': [
                      {'body': 'Best pet?'}
                    ],
                  }
                : {
                    'org.matrix.msc3381.poll.start': {
                      'question': {'org.matrix.msc1767.text': 'Best pet?'},
                      'kind': 'org.matrix.msc3381.poll.$kind',
                      'max_selections': 1,
                      'answers': [
                        {'id': 'cats', 'org.matrix.msc1767.text': 'Cats'},
                        {'id': 'dogs', 'org.matrix.msc1767.text': 'Dogs'},
                      ],
                    },
                  },
            type: stable ? 'm.poll.start' : 'org.matrix.msc3381.poll.start');
    Map<String, dynamic> vote(String id, String sender, int ts,
            List<String> answers, String pollId, {bool stable = true}) =>
        ev(
            id,
            sender,
            ts,
            stable
                ? {
                    'm.selections': answers,
                    'm.relates_to': {
                      'rel_type': 'm.reference',
                      'event_id': pollId
                    },
                  }
                : {
                    'org.matrix.msc3381.poll.response': {'answers': answers},
                    'm.relates_to': {
                      'rel_type': 'm.reference',
                      'event_id': pollId
                    },
                  },
            type: stable
                ? 'm.poll.response'
                : 'org.matrix.msc3381.poll.response');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            pollStart(r'$poll', 1000),
            vote(r'$v1', '@jon:matrix.org', 2000, ['cats', 'dogs'], r'$poll'),
            // Latest per voter wins; unknown id cut.
            vote(r'$v2', '@jon:matrix.org', 3000, ['dogs', 'fish'], r'$poll'),
            vote(r'$v3', '@me:matrix.org', 4000, ['cats'], r'$poll'),
            // Spoiled/cleared vote removes the voter.
            vote(r'$v4', '@amy:matrix.org', 4000, ['cats'], r'$poll'),
            vote(r'$v5', '@amy:matrix.org', 5000, [], r'$poll'),
            // End by a random user is invalid; creator end counts,
            // and votes after it are ignored.
            ev(
                r'$end0',
                '@jon:matrix.org',
                6000,
                {
                  'm.relates_to': {
                    'rel_type': 'm.reference',
                    'event_id': r'$poll'
                  }
                },
                type: 'm.poll.end'),
            ev(
                r'$end',
                '@mina:matrix.org',
                7000,
                {
                  'm.relates_to': {
                    'rel_type': 'm.reference',
                    'event_id': r'$poll'
                  }
                },
                type: 'm.poll.end'),
            vote(r'$v6', '@jon:matrix.org', 8000, ['cats'], r'$poll'),
            // Undisclosed unstable poll: results hidden while open.
            pollStart(r'$poll2', 9000, stable: false, kind: 'undisclosed'),
            vote(r'$v7', '@jon:matrix.org', 9500, ['cats'], r'$poll2',
                stable: false),
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    final start = room.eventById(r'$poll')!;
    expect(start.isMessageLike, isTrue);
    expect(start.previewText, '📊 Best pet?');
    final result = room.tallyPoll(start, '@me:matrix.org')!;
    expect(result.poll.question, 'Best pet?');
    expect(result.poll.answers, [('cats', 'Cats'), ('dogs', 'Dogs')]);
    expect(result.votes, {'cats': 1, 'dogs': 1});
    expect(result.voters, 2);
    expect(result.mySelections, ['cats']);
    expect(result.ended, isTrue);
    expect(result.resultsVisible, isTrue);

    final hidden =
        room.tallyPoll(room.eventById(r'$poll2')!, '@me:matrix.org')!;
    expect(hidden.poll.disclosed, isFalse);
    expect(hidden.resultsVisible, isFalse);
    expect(hidden.votes, {'cats': 1, 'dogs': 0});
  });

  test(
      'custom emoji/stickers: formatted_body, room+user packs, '
      'm.sticker event, gallery items', () {
    final c = clientWith(null);
    c.applySync({
      'extensions': {
        'account_data': {
          'global': [
            {
              'type': 'm.direct',
              'content': {
                '@mina:matrix.org': ['!a:matrix.org']
              },
            },
            {
              'type': 'im.ponies.user_emotes',
              'content': {
                'images': {
                  'wave': {'url': 'mxc://matrix.org/wave'}
                },
              },
            },
          ],
        },
      },
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'required_state': [
            {
              'type': 'im.ponies.room_emotes',
              'state_key': 'pack1',
              'sender': '@mina:matrix.org',
              'content': {
                'pack': {
                  'display_name': 'Room pack',
                  'usage': ['emoticon', 'sticker'],
                },
                'images': {
                  'cat': {'url': 'mxc://matrix.org/cat'},
                  'bigcat': {
                    'url': 'mxc://matrix.org/bigcat',
                    'usage': ['sticker'],
                  },
                },
              },
            },
          ],
          'timeline': [
            ev(r'$m', '@mina:matrix.org', 1000, {
              'msgtype': 'm.text',
              'body': 'hi :cat: :wave:',
              'format': 'org.matrix.custom.html',
              'formatted_body':
                  'hi <img data-mx-emoticon src="mxc://matrix.org/cat" '
                      'alt=":cat:" title=":cat:" height="32"> :wave:',
            }),
            ev(
                r'$st',
                '@jon:matrix.org',
                2000,
                {
                  'body': 'a big cat',
                  'url': 'mxc://matrix.org/bigcat',
                  'info': {'w': 512, 'h': 256},
                },
                type: 'm.sticker'),
            ev(r'$img', '@jon:matrix.org', 3000, {
              'msgtype': 'm.image',
              'body': 'shot.png',
              'url': 'mxc://matrix.org/shot',
              'info': {'w': 800, 'h': 600},
            }),
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    expect(c.directPeer('!a:matrix.org'), '@mina:matrix.org');
    expect(c.userEmoticons, {'wave': 'mxc://matrix.org/wave'});
    expect(room.emoticons, {'cat': 'mxc://matrix.org/cat'});
    expect(room.stickerPack,
        {'cat': 'mxc://matrix.org/cat', 'bigcat': 'mxc://matrix.org/bigcat'});
    final msg = room.eventById(r'$m')!;
    expect(msg.emoticons, {'cat': 'mxc://matrix.org/cat'});
    final sticker = room.eventById(r'$st')!;
    expect(sticker.isSticker, isTrue);
    expect(sticker.isMessageLike, isTrue);
    expect(sticker.previewText, 'Sticker: a big cat');
    expect(sticker.caption, isNull);
    expect(sticker.stickerDisplaySize, (256.0, 128.0));
    // Gallery: newest first, sticker included.
    expect(room.mediaItems.map((e) => e.id), [r'$img', r'$st']);
    // Sync asks for packs + account data.
    final req = c.syncRequest();
    expect((req['extensions'] as Map).containsKey('account_data'), isTrue);
    final listState =
        (((req['lists'] as Map)['all'] as Map)['required_state'] as List);
    expect(listState, contains(equals(['im.ponies.room_emotes', '*'])));
  });

  test(
      'read receipts: all users parsed, stack targets, thread '
      'receipts excluded, mine still drives read marker', () {
    final c = clientWith(null);
    c.applySync({
      'extensions': {
        'receipts': {
          'rooms': {
            '!a:matrix.org': {
              '@me:matrix.org': {
                'm.read': {'event_id': r'$m1'}
              },
              '@mina:matrix.org': {
                'm.read': {
                  'event_id': r'$react',
                  'data': {'ts': 5000}
                }
              },
              '@jon:matrix.org': {
                'm.read': {
                  'event_id': r'$m2',
                  'data': {'ts': 6000, 'thread_id': 'main'}
                }
              },
              '@amy:matrix.org': {
                'm.read': {
                  'event_id': r'$m2',
                  'data': {'ts': 6000, 'thread_id': r'$root'}
                }
              },
              '@ghost:matrix.org': {
                'm.read': {'event_id': r'$unloaded'}
              },
            },
          },
        },
      },
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            ev(r'$m1', '@mina:matrix.org', 1000,
                {'msgtype': 'm.text', 'body': 'one'}),
            ev(
                r'$react',
                '@jon:matrix.org',
                2000,
                {
                  'm.relates_to': {
                    'rel_type': 'm.annotation',
                    'event_id': r'$m1',
                    'key': '👍',
                  },
                },
                type: 'm.reaction'),
            ev(r'$m2', '@mina:matrix.org', 3000,
                {'msgtype': 'm.text', 'body': 'two'}),
          ],
        },
      },
    });
    final room = c.rooms['!a:matrix.org']!;
    expect(room.readReceiptEventId, r'$m1');
    expect(room.readReceipts.length, 5);
    // Mina's receipt on the reaction attaches to $m1; Jon's main
    // receipt stacks on $m2; Amy's thread receipt and the
    // unloaded one are skipped; mine never stacks.
    expect(room.receiptsByEvent('@me:matrix.org'), {
      r'$m1': ['@mina:matrix.org'],
      r'$m2': ['@jon:matrix.org'],
    });
  });

  test('presence: sync payload parse + /presence fetch with TTL', () async {
    var fetches = 0;
    final c = clientWith((method, uri, {json, form, auth = true}) async {
      fetches++;
      expect(
          uri.path, '/_matrix/client/v3/presence/%40jon%3Amatrix.org/status');
      return {
        'presence': 'unavailable',
        'status_msg': 'brb',
        'last_active_ago': 60000,
        'currently_active': false,
      };
    });
    c.applySync({
      'presence': {
        'events': [
          {
            'type': 'm.presence',
            'sender': '@mina:matrix.org',
            'content': {'user_id': '@mina:matrix.org', 'presence': 'online'},
          },
        ],
      },
      'rooms': {},
    });
    expect(c.presence['@mina:matrix.org']!.online, isTrue);
    expect(c.presence['@mina:matrix.org']!.label, 'Online');
    await c.fetchPresence(['@jon:matrix.org']);
    expect(c.presence['@jon:matrix.org']!.label, 'brb');
    await c.fetchPresence(['@jon:matrix.org']); // TTL: no refetch
    expect(fetches, 1);
  });

  test(
      'spoiler media: stable + unstable keys, reason, preview '
      'does not leak', () {
    final stable = MxEvent.fromJson(ev(r'$s1', '@mina:matrix.org', 1000, {
      'msgtype': 'm.image',
      'body': 'ending.png',
      'filename': 'ending.png',
      'url': 'mxc://matrix.org/x',
      'm.spoiler': true,
      'm.spoiler.reason': 'finale',
    }));
    expect(stable.isSpoiler, isTrue);
    expect(stable.spoilerReason, 'finale');
    expect(stable.previewText, 'Spoiler photo');
    final unstable = MxEvent.fromJson(ev(r'$s2', '@mina:matrix.org', 1000, {
      'msgtype': 'm.video',
      'body': 'clip.mp4',
      'url': 'mxc://matrix.org/y',
      'page.codeberg.everypizza.msc4193.spoiler': true,
      'page.codeberg.everypizza.msc4193.spoiler.reason': 'jump scare',
    }));
    expect(unstable.isSpoiler, isTrue);
    expect(unstable.spoilerReason, 'jump scare');
    expect(unstable.previewText, 'Spoiler video');
    final plain = MxEvent.fromJson(ev(r'$s3', '@mina:matrix.org', 1000, {
      'msgtype': 'm.image',
      'body': 'cat.png',
      'url': 'mxc://matrix.org/z',
    }));
    expect(plain.isSpoiler, isFalse);
  });

  test(
      'link previews: authenticated preview_url, legacy '
      'fallback, cache, empty = no card, url extraction', () async {
    final seen = <String>[];
    final c = clientWith((method, uri, {json, form, auth = true}) async {
      seen.add(uri.toString());
      if (uri.path.contains('/client/v1/media/preview_url')) {
        throw Exception('HTTP 404: unknown');
      }
      return {
        'og:title': 'Example Title',
        'og:description': 'An example page',
        'og:site_name': 'Example',
        'og:image': 'mxc://matrix.org/og',
        'og:image:width': 1200,
      };
    });
    final p = await c.fetchLinkPreview('https://example.com/a?b=1', ts: 1234);
    expect(seen.length, 2);
    expect(seen.first, contains('/_matrix/client/v1/media/preview_url'));
    expect(seen.last, contains('/_matrix/media/v3/preview_url'));
    expect(seen.last, contains('ts=1234'));
    expect(p!.title, 'Example Title');
    expect(p.imageMxc, 'mxc://matrix.org/og');
    await c.fetchLinkPreview('https://example.com/a?b=1', ts: 1234);
    expect(seen.length, 2); // cached

    final empty = clientWith(
        (method, uri, {json, form, auth = true}) async => <String, dynamic>{});
    expect(await empty.fetchLinkPreview('https://example.com/'), isNull);

    final msg = MxEvent.fromJson(ev(r'$u', '@mina:matrix.org', 1000, {
      'msgtype': 'm.text',
      'body': 'see https://example.com/a, and (https://example.com/b). '
          'again https://example.com/a',
    }));
    expect(msg.urls, ['https://example.com/a', 'https://example.com/b']);
  });
}

/// Edited-message dedupe (Elephano 24661f3 parity): an m.replace
/// edit is its original in the timeline, inbox, and search —
/// newer body, original id, server flags — never two rows.
void editDedupeTests() {
  Map<String, dynamic> ev(
          String id, String sender, int ts, Map<String, dynamic> content,
          {String type = 'm.room.message', Map<String, dynamic>? unsigned}) =>
      {
        'event_id': id,
        'type': type,
        'sender': sender,
        'origin_server_ts': ts,
        'content': content,
        if (unsigned != null) 'unsigned': unsigned
      };
  Map<String, dynamic> edit(
          String id, String sender, int ts, String orig, String body,
          {bool newContent = true}) =>
      ev(id, sender, ts, {
        'msgtype': 'm.text',
        'body': '* $body',
        if (newContent) 'm.new_content': {'msgtype': 'm.text', 'body': body},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': orig}
      });
  MatrixClient clientWith(List<Map<String, dynamic>> timeline,
      {MatrixRequest? request}) {
    final c = MatrixClient(
        request: request ?? (m, u, {json, form, auth = true}) async => null);
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'notification_count': 0,
          'timeline': timeline
        }
      }
    });
    return c;
  }

  test('timeline folds edit into original, latest same-sender wins', () {
    final c = clientWith([
      ev(r'$orig', '@mina:matrix.org', 1000,
          {'msgtype': 'm.text', 'body': 'original text'}),
      edit(r'$edit1', '@mina:matrix.org', 2000, r'$orig', 'first fix'),
      edit(r'$edit2', '@mina:matrix.org', 3000, r'$orig', 'final text'),
      // Another sender cannot edit Mina's message.
      edit(r'$bogus', '@jon:matrix.org', 4000, r'$orig', 'hijacked'),
      ev(r'$after', '@jon:matrix.org', 5000,
          {'msgtype': 'm.text', 'body': 'after'})
    ]);
    final room = c.rooms['!a:matrix.org']!;
    final rows = room.timelineEvents;
    expect(rows.map((e) => e.id), [r'$orig', r'$after']);
    expect(rows.first.displayBody, 'final text');
    expect(rows.first.edited, isTrue);
    expect(rows.first.ts, 1000); // original position/time
    expect(room.eventById(r'$orig')!.displayBody, 'final text');
    expect(room.canonicalIdOf(r'$edit2'), r'$orig');
    expect(room.preview, 'jon: after');
  });

  test('orphan edit shows once under original id; fallback body', () {
    final c = clientWith([
      edit(r'$edit1', '@mina:matrix.org', 2000, r'$orig', 'first fix'),
      edit(r'$edit2', '@mina:matrix.org', 3000, r'$orig', 'final text',
          newContent: false)
    ]);
    final rows = c.rooms['!a:matrix.org']!.timelineEvents;
    expect(rows.single.id, r'$orig'); // jump lands on the message
    expect(rows.single.displayBody, 'final text');
    expect(rows.single.edited, isTrue);
    expect(rows.single.canonicalId, r'$orig');
  });

  test('redacted original stays deleted, its edit hidden', () {
    final c = clientWith([
      ev(r'$orig', '@mina:matrix.org', 1000, {}, unsigned: {
        'redacted_because': {'type': 'm.room.redaction'}
      }),
      edit(r'$edit', '@mina:matrix.org', 2000, r'$orig', 'zombie text')
    ]);
    final rows = c.rooms['!a:matrix.org']!.timelineEvents;
    expect(rows.single.id, r'$orig');
    expect(rows.single.previewText, 'Message deleted');
  });

  test('edited thread reply folds in thread, not main timeline', () {
    final c = clientWith([
      ev(r'$root', '@mina:matrix.org', 1000,
          {'msgtype': 'm.text', 'body': 'root'}),
      ev(r'$reply', '@jon:matrix.org', 2000, {
        'msgtype': 'm.text',
        'body': 'reply v1',
        'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'}
      }),
      edit(r'$edit', '@jon:matrix.org', 3000, r'$reply', 'reply v2')
    ]);
    final room = c.rooms['!a:matrix.org']!;
    expect(room.timelineEvents.map((e) => e.id), [r'$root', r'$reply']);
    final thread = room.threadFor(r'$root')!;
    expect(thread.replies.single.displayBody, 'reply v2');
    expect(thread.latest!.displayBody, 'reply v2');
  });

  test('inbox: server original+edit+local scan collapse to one row', () {
    final c = clientWith([
      ev(r'$orig', '@mina:matrix.org', 1000, {
        'msgtype': 'm.text',
        'body': 'hey @me:matrix.org v1',
        'm.mentions': {
          'user_ids': ['@me:matrix.org']
        }
      }),
      ev(r'$edit', '@mina:matrix.org', 2000, {
        'msgtype': 'm.text',
        'body': '* hey @me:matrix.org v2',
        'm.new_content': {
          'msgtype': 'm.text',
          'body': 'hey @me:matrix.org v2',
          'm.mentions': {
            'user_ids': ['@me:matrix.org']
          }
        },
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'}
      })
    ]);
    Map<String, dynamic> notif(String id, int ts,
            {required bool read,
            required bool highlight,
            required Map<String, dynamic> content}) =>
        {
          'room_id': '!a:matrix.org',
          'read': read,
          'ts': ts,
          'actions': [
            'notify',
            if (highlight) {'set_tweak': 'highlight', 'value': true}
          ],
          'event': {
            'event_id': id,
            'type': 'm.room.message',
            'sender': '@mina:matrix.org',
            'origin_server_ts': ts,
            'content': content
          }
        };
    // Server page is newest first: edit (unread, no highlight
    // tweak), then original (read, highlight).
    final server = [
      MxNotification.fromJson(
          notif(r'$edit', 2000, read: false, highlight: false, content: {
        'msgtype': 'm.text',
        'body': '* hey @me:matrix.org v2',
        'm.new_content': {'msgtype': 'm.text', 'body': 'hey @me:matrix.org v2'},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'}
      })),
      MxNotification.fromJson(notif(r'$orig', 1000,
          read: true,
          highlight: true,
          content: {'msgtype': 'm.text', 'body': 'hey @me:matrix.org v1'}))
    ];
    final merged = mergeNotifications(server, c.roomList, '@me:matrix.org');
    expect(merged.single.event.id, r'$orig'); // jumps to the message
    expect(merged.single.event.previewText, 'hey @me:matrix.org v2');
    expect(merged.single.read, isFalse); // newest event's read state
    expect(merged.single.highlight, isTrue); // original's flag kept
    expect(merged.single.ts, 2000);
  });

  test('inbox: local scan counts edited mention state once', () {
    final c = clientWith([
      // Mention added by the edit counts.
      ev(r'$a', '@mina:matrix.org', 1000,
          {'msgtype': 'm.text', 'body': 'plain v1'}),
      edit(r'$a-edit', '@mina:matrix.org', 2000, r'$a', 'hey @me v2'),
      // Mention removed by the edit does not count.
      ev(r'$b', '@mina:matrix.org', 3000,
          {'msgtype': 'm.text', 'body': 'hey @me v1'}),
      edit(r'$b-edit', '@mina:matrix.org', 4000, r'$b', 'plain v2')
    ]);
    final merged = mergeNotifications([], c.roomList, '@me:matrix.org');
    expect(merged.single.event.id, r'$a');
    expect(merged.single.event.previewText, 'hey @me v2');
  });

  test('search dedupes original+edit to newer body, original id', () async {
    final c = clientWith([], request: (m, u, {json, form, auth = true}) async {
      Map<String, dynamic> hit(String id, int ts, Map<String, dynamic> c) => {
            'result': {
              'event_id': id,
              'room_id': '!a:matrix.org',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': c
            }
          };
      return {
        'search_categories': {
          'room_events': {
            'results': [
              hit(r'$edit', 2000, {
                'msgtype': 'm.text',
                'body': '* needle v2',
                'm.new_content': {'msgtype': 'm.text', 'body': 'needle v2'},
                'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'}
              }),
              hit(r'$orig', 1000, {'msgtype': 'm.text', 'body': 'needle v1'}),
              hit(r'$other', 500, {'msgtype': 'm.text', 'body': 'needle x'})
            ]
          }
        }
      };
    });
    final hits = await c.searchMessages('needle');
    expect(hits.map((h) => h.$2.id), [r'$orig', r'$other']);
    expect(hits.first.$2.previewText, 'needle v2');
  });
}
