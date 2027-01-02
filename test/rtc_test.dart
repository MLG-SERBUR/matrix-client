import 'package:eleflant/call_page.dart';
import 'package:eleflant/matrix.dart';
import 'package:eleflant/rtc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

const now = 1800000000000;

Map<String, dynamic> legacy(String user, String device,
        {int ts = now - 60000,
        int created = now - 60000,
        String service = 'https://rtc.example.org/livekit/jwt',
        bool leave = false}) =>
    {
      'type': 'org.matrix.msc3401.call.member',
      'sender': user,
      'state_key': '_${user}_${device}_m.call',
      'origin_server_ts': ts,
      'content': leave
          ? <String, dynamic>{}
          : {
              'application': 'm.call',
              'call_id': '',
              'scope': 'm.room',
              'device_id': device,
              'membershipID': '$user:$device',
              'created_ts': created,
              'expires': 14400000,
              'm.call.intent': 'video',
              'focus_active': {
                'type': 'livekit',
                'focus_selection': 'multi_sfu'
              },
              'foci_preferred': [
                {
                  'type': 'livekit',
                  'livekit_service_url': service,
                  'livekit_alias': '!room:example.org'
                }
              ],
            },
    };

void main() {
  group('transport parsing', () {
    test('legacy + m.livekit forms, junk and loopback rules', () {
      final list = RtcTransport.parseList([
        {
          'type': 'livekit',
          'livekit_service_url': 'https://rtc.example.org/jwt/'
        },
        {
          'type': 'm.livekit',
          'url': 'wss://sfu.example.org',
          'server_name': 'example.org'
        },
        {'type': 'livekit', 'livekit_service_url': 'http://127.0.0.1:8080'},
        {'type': 'other', 'url': 'wss://x.example.org'},
        {
          'type': 'livekit',
          'livekit_service_url': 'https://user:pw@rtc.example.org'
        },
        {'type': 'livekit'},
        'junk',
      ]);
      expect(list, hasLength(2));
      expect(list.first.livekitServiceUrl, 'https://rtc.example.org/jwt');
      expect(list.last.url, 'wss://sfu.example.org');
      // Own homeserver may advertise loopback dev SFU.
      final own = RtcTransport.parseList([
        {'type': 'livekit', 'livekit_service_url': 'http://127.0.0.1:8080'}
      ], allowLoopback: true);
      expect(own, hasLength(1));
    });

    test('subscribe transports: own first, multi-sfu dedupe, capped', () {
      final own = RtcTransport.parse(
          {'type': 'livekit', 'livekit_service_url': 'https://a.example.org'})!;
      final members = parseRtcMembers([
        legacy('@a:example.org', 'A', service: 'https://a.example.org'),
        legacy('@b:other.org', 'B', service: 'https://b.other.org'),
        legacy('@c:other.org', 'C', service: 'https://b.other.org'),
      ], nowMs: now);
      final targets = subscribeTransports(own, members);
      expect(targets.map((t) => t.livekitServiceUrl),
          ['https://a.example.org', 'https://b.other.org']);
    });
  });

  group('membership parsing', () {
    test('legacy single + memberships list + leave + expiry', () {
      final members = parseRtcMembers([
        legacy('@mina:example.org', 'PHONE'),
        {
          'type': 'm.call.member',
          'sender': '@jon:example.org',
          'state_key': '@jon:example.org',
          'origin_server_ts': now - 1000,
          'content': {
            'memberships': [
              {
                'application': 'm.call',
                'call_id': '',
                'device_id': 'DESKTOP',
                'created_ts': now - 1000,
                'expires': 14400000,
                'foci_preferred': [
                  {
                    'type': 'livekit',
                    'livekit_service_url': 'https://rtc.example.org/jwt'
                  }
                ],
              }
            ]
          },
        },
        // Expired (created 5h ago, 4h expiry).
        legacy('@old:example.org', 'OLD',
            ts: now - 5 * 3600000, created: now - 5 * 3600000),
        // Joined then left.
        legacy('@gone:example.org', 'GONE', ts: now - 5000),
        legacy('@gone:example.org', 'GONE', ts: now - 1000, leave: true),
      ], nowMs: now);
      expect(members.map((m) => m.userId),
          ['@mina:example.org', '@jon:example.org']);
      expect(members.first.intent, 'video');
      expect(
          members.first.liveKitIdentities, contains('@mina:example.org:PHONE'));
    });

    test('sticky join/leave, slot filter, TTL expiry', () {
      Map<String, dynamic> sticky(String user, String id,
              {String membership = 'join', int ts = now - 1000, int? ttl}) =>
          {
            'type': 'org.matrix.msc4143.rtc.member',
            'sender': user,
            'origin_server_ts': ts,
            'content': {
              'slot_id': 'm.call#room',
              'application': {'type': 'm.call', 'm.call.intent': 'audio'},
              'member': {'id': id, 'membership': membership},
              'msc4354_sticky_key': id,
              'transports': {
                'published': [
                  {'type': 'm.livekit', 'url': 'wss://sfu.example.org'}
                ],
                'can_subscribe': ['m.livekit', 'livekit'],
              },
            },
            if (ttl != null)
              'unsigned': {'msc4354_sticky_duration_ttl_ms': ttl},
          };
      final members = parseRtcMembers([
        sticky('@a:example.org', 'aaa', ttl: 600000),
        sticky('@b:example.org', 'bbb', ts: now - 5000),
        sticky('@b:example.org', 'bbb', membership: 'leave', ts: now - 1000),
        sticky('@c:example.org', 'ccc', ttl: 0),
      ], nowMs: now);
      expect(members.map((m) => m.userId), ['@a:example.org']);
      expect(members.single.sticky, isTrue);
      expect(members.single.transports.single.url, 'wss://sfu.example.org');
    });

    test('room callMembers from sync required_state + sticky extension', () {
      final c = MatrixClient();
      c.session = Session(
          baseUrl: 'https://example.org',
          accessToken: 'x',
          deviceId: 'D',
          userId: '@me:example.org');
      c.applySync({
        'rooms': {
          '!room:example.org': {
            'name': 'General',
            'required_state': [legacy('@mina:example.org', 'PHONE')],
            'timeline': [],
          }
        },
        'extensions': {
          'org.matrix.msc4354.sticky_events': {
            'rooms': {
              '!room:example.org': {
                'events': [
                  {
                    'type': 'm.rtc.member',
                    'sender': '@jon:example.org',
                    'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
                    'content': {
                      'slot_id': 'm.call#room',
                      'application': {'type': 'm.call'},
                      'member': {'id': 'jjj', 'membership': 'join'},
                      'msc4354_sticky_key': 'jjj',
                      'transports': {
                        'published': [
                          {'type': 'm.livekit', 'url': 'wss://sfu.example.org'}
                        ]
                      },
                    },
                    'unsigned': {'msc4354_sticky_duration_ttl_ms': 600000},
                  }
                ]
              }
            }
          }
        },
      });
      final members = c.rooms['!room:example.org']!.callMembers();
      expect(members.map((m) => m.userId),
          containsAll(['@mina:example.org', '@jon:example.org']));
      final req = c.syncRequest();
      expect(
          ((req['extensions'] as Map)
              .containsKey('org.matrix.msc4354.sticky_events')),
          isTrue);
      expect((req['lists'] as Map)['all']['required_state'],
          contains(equals(['org.matrix.msc3401.call.member', '*'])));
    });
  });

  group('client rtc requests (mock transport)', () {
    MatrixClient mockClient(
        Future<dynamic> Function(String, Uri,
                {Object? json, Map<String, String>? form, bool auth})
            handler) {
      final c = MatrixClient(request: handler);
      c.session = Session(
          baseUrl: 'https://matrix.example.org',
          accessToken: 'secret-access-token',
          deviceId: 'DEV1',
          userId: '@me:example.org');
      return c;
    }

    test('discovery falls through v1 -> unstable -> well-known', () async {
      final seen = <String>[];
      final c = mockClient((method, uri, {json, form, auth = true}) async {
        seen.add(uri.toString());
        if (uri.path.endsWith('/v1/rtc/transports')) {
          throw Exception('HTTP 404: unknown');
        }
        if (uri.path.contains('unstable')) return {'rtc_transports': []};
        if (uri.host == 'example.org') {
          return {
            'org.matrix.msc4143.rtc_foci': [
              {
                'type': 'livekit',
                'livekit_service_url': 'https://rtc.example.org/jwt'
              }
            ]
          };
        }
        throw Exception('unexpected $uri');
      });
      final found = await c.discoverRtcTransports();
      expect(found.single.livekitServiceUrl, 'https://rtc.example.org/jwt');
      expect(seen.first, contains('/_matrix/client/v1/rtc/transports'));
    });

    test('join writes only membership + delayed leave; token via openid',
        () async {
      final calls = <(String, String, Object?, bool)>[];
      final c = mockClient((method, uri, {json, form, auth = true}) async {
        calls.add((method, uri.toString(), json, auth));
        if (uri.path.endsWith('/v1/rtc/transports')) {
          return {
            'transports': [
              {
                'type': 'livekit',
                'livekit_service_url': 'https://rtc.example.org/jwt'
              }
            ]
          };
        }
        if (uri.path.contains('openid/request_token')) {
          return {
            'access_token': 'openid-tok',
            'token_type': 'Bearer',
            'matrix_server_name': 'example.org',
            'expires_in': 3600,
          };
        }
        if (uri.path.endsWith('/get_token')) {
          // JWT service must not get the homeserver access token.
          expect(auth, isFalse);
          final body = json as Map;
          expect(body['room_id'], '!room:example.org');
          expect(body['slot_id'], 'm.call#room');
          expect((body['member'] as Map)['claimed_device_id'], 'DEV1');
          return {'url': 'wss://sfu.example.org', 'jwt': 'lk-jwt'};
        }
        if (uri.queryParameters.containsKey('org.matrix.msc4140.delay')) {
          return {'delay_id': 'delay-1'};
        }
        return <String, dynamic>{};
      });
      c.rooms['!room:example.org'] = MxRoom('!room:example.org')
        ..name = 'General';
      String? connectedUrl;
      final ctl = CallController(c, connector: (url, jwt) async {
        connectedUrl = url;
        expect(jwt, 'lk-jwt');
        return lk.Room();
      });
      await ctl.joinListenOnly(c.rooms['!room:example.org']!);
      expect(ctl.error, isNull);
      expect(ctl.joined, isTrue);
      expect(connectedUrl, 'wss://sfu.example.org');
      final puts = calls.where((x) => x.$1 == 'PUT').toList();
      // Delayed leave + membership join, both call.member state.
      expect(puts, hasLength(2));
      expect(puts.every((x) => x.$2.contains('org.matrix.msc3401.call.member')),
          isTrue);
      final joinBody = puts.last.$3 as Map;
      expect(joinBody['application'], 'm.call');
      expect(joinBody['m.call.intent'], 'audio');
      expect((joinBody['focus_active'] as Map)['focus_selection'], 'multi_sfu');
      // No chat send anywhere.
      expect(calls.any((x) => x.$2.contains('/send/')), isFalse);

      await ctl.leave();
      expect(ctl.joined, isFalse);
      final leavePut = calls.lastWhere((x) => x.$1 == 'PUT');
      expect(leavePut.$3, isEmpty);
      expect(
          calls.any((x) =>
              x.$2.contains('delayed_events/delay-1') &&
              (x.$3 as Map)['action'] == 'cancel'),
          isTrue);
      ctl.dispose();
    });

    test('m.livekit transport uses homeserver get_token', () async {
      final c = mockClient((method, uri, {json, form, auth = true}) async {
        expect(uri.path, '/_matrix/client/v1/rtc/livekit/get_token');
        expect((json as Map)['url'], 'wss://sfu.example.org');
        expect((json)['member_id'], '@me:example.org:DEV1');
        return {'jwt': 'hs-jwt'};
      });
      final (url, jwt) = await c.liveKitCredentials(
          '!room:example.org',
          const RtcTransport(
              type: 'm.livekit',
              url: 'wss://sfu.example.org',
              serverName: 'example.org'));
      expect(url, 'wss://sfu.example.org');
      expect(jwt, 'hs-jwt');
    });
  });

  test('volume clamp 0..200%', () {
    expect(clampTrackVolume(-1), 0);
    expect(clampTrackVolume(0.5), 0.5);
    expect(clampTrackVolume(2.5), 2.0);
    expect(clampTrackVolume(double.nan), 1.0);
  });

  testWidgets('call page: members, join button, volume slider', (t) async {
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      if (uri.path.endsWith('/rtc/transports')) {
        return {
          'transports': [
            {
              'type': 'livekit',
              'livekit_service_url': 'https://rtc.example.org/jwt'
            }
          ]
        };
      }
      return <String, dynamic>{};
    });
    c.session = Session(
        baseUrl: 'https://matrix.example.org',
        accessToken: 'x',
        deviceId: 'DEV1',
        userId: '@me:example.org');
    final room = MxRoom('!room:example.org')..name = 'General';
    room.memberNames['@mina:example.org'] = 'Mina';
    room.noteRtcEvent(legacy('@mina:example.org', 'PHONE',
        ts: DateTime.now().millisecondsSinceEpoch - 1000,
        created: DateTime.now().millisecondsSinceEpoch - 1000));
    c.rooms[room.id] = room;
    final ctl = CallController(c);
    await t.pumpWidget(MaterialApp(
      home: CallPage(
        controller: ctl,
        room: room,
        nameFor: (u) => room.memberNames[u] ?? u,
      ),
    ));
    await t.pumpAndSettle();
    expect(find.textContaining('1 in call'), findsOneWidget);
    expect(find.text('Mina'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-listen')), findsOneWidget);
    expect(find.textContaining('rtc.example.org'), findsWidgets);

    double? changed;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TrackVolumeSlider(
            label: 'Voice', value: 1.5, onChanged: (v) => changed = v),
      ),
    ));
    expect(find.text('Voice 150%'), findsOneWidget);
    await t.drag(find.byType(Slider), const Offset(200, 0));
    expect(changed, isNotNull);
    expect(changed!, greaterThan(1.5));
    expect(changed!, lessThanOrEqualTo(2.0));
    ctl.dispose();
  });
}
