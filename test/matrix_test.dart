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
