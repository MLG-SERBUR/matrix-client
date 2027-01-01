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
