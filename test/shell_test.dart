import 'dart:async';
import 'dart:convert';

import 'package:eleflant/main.dart';
import 'package:eleflant/matrix.dart';
import 'package:eleflant/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

MatrixClient fakeClient() {
  final c = MatrixClient()..autoSync = false;
  c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      clientId: 'c',
      deviceId: 'D',
      tokenEndpoint: 'https://account.matrix.org/oauth2/token',
      userId: '@me:matrix.org');
  c.applySync({
    'pos': 'p1',
    'rooms': {
      '!a:matrix.org': {
        'name': 'General',
        'notification_count': 5,
        'highlight_count': 1,
        'timeline': [
          for (var i = 0; i < 60; i++)
            {
              'event_id': '\$e$i',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000 + i,
              'content': {
                'msgtype': 'm.text',
                'body': i == 3 ? 'ping @me:matrix.org here' : 'message $i',
                if (i == 3)
                  'm.mentions': {
                    'user_ids': ['@me:matrix.org']
                  },
              }
            },
        ],
      },
    },
  });
  return c;
}

void main() {
  testWidgets('inbox jump, unread button, sending disabled', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
        MaterialApp(home: ShellPage(client: fakeClient(), onLogout: () {})));
    await t.pump();
    expect(find.text('General'), findsWidgets);
    expect(find.byTooltip('Jump to unread'), findsOneWidget);
    final composer = t.widget<TextField>(find.byType(TextField).last);
    expect(composer.enabled, isFalse);
    await t.tap(find.byTooltip('Inbox'));
    await t.pumpAndSettle();
    expect(find.textContaining('mentioned you'), findsOneWidget);
    await t.tap(find.textContaining('mentioned you'));
    await t.pumpAndSettle();
    expect(find.text('ping @me:matrix.org here'), findsOneWidget);
    await t.tap(find.byTooltip('Jump to unread'));
    await t.pumpAndSettle();
    expect(find.text('Unread'), findsOneWidget);
  });

  testWidgets('image + video poster render, caption not filename', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    final c = MatrixClient(mediaRequest: (uri, {required auth}) async => png)
      ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            {
              'event_id': r'$i',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {
                'msgtype': 'm.image',
                'body': 'look at this',
                'filename': 'shot.png',
                'url': 'mxc://kitty.haus/img',
                'info': {'w': 800, 'h': 600}
              }
            },
            {
              'event_id': r'$v',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 2000,
              'content': {
                'msgtype': 'm.video',
                'body': 'clip.mp4',
                'url': 'mxc://kitty.haus/vid',
                'info': {
                  'thumbnail_url': 'mxc://kitty.haus/poster',
                  'w': 640,
                  'h': 360
                }
              }
            },
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.pump();
    expect(find.byType(Image), findsNWidgets(2));
    expect(find.text('look at this'), findsOneWidget);
    expect(find.text('shot.png'), findsNothing);
    expect(find.text('clip.mp4'), findsNothing);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byIcon(Icons.broken_image), findsNothing);
  });

  testWidgets('pinned bottom follows new messages, scrolled-up does not yank',
      (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final c = fakeClient();
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    ScrollPosition pos() => t
        .state<ScrollableState>(find
            .descendant(
                of: find.byKey(const ValueKey('timeline-!a:matrix.org')),
                matching: find.byType(Scrollable))
            .first)
        .position;
    pos().jumpTo(pos().maxScrollExtent);
    await t.pump();
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'timeline': [
            {
              'event_id': r'$new1',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 5000,
              'content': {'msgtype': 'm.text', 'body': 'fresh pinned'}
            }
          ]
        }
      }
    });
    await t.pump();
    await t.pump();
    expect(find.text('fresh pinned'), findsOneWidget);
    expect(pos().maxScrollExtent - pos().pixels, lessThan(80));
    pos().jumpTo(0);
    await t.pump();
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'timeline': [
            {
              'event_id': r'$new2',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 6000,
              'content': {'msgtype': 'm.text', 'body': 'fresh unpinned'}
            }
          ]
        }
      }
    });
    await t.pump();
    await t.pump();
    expect(pos().pixels, 0);
    expect(find.byTooltip('Scroll to bottom'), findsOneWidget);
  });

  testWidgets('no test pages in chat header', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
        MaterialApp(home: ShellPage(client: fakeClient(), onLogout: () {})));
    await t.pump();
    expect(find.byTooltip('Media soak'), findsNothing);
    expect(find.byTooltip('Volume loopback'), findsNothing);
  });

  testWidgets('state events human/hidden, direct-url caption hidden',
      (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    final c = MatrixClient(mediaRequest: (uri, {required auth}) async => png)
      ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            {
              'event_id': r'$j',
              'type': 'm.room.member',
              'sender': '@mina:matrix.org',
              'state_key': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {'membership': 'join', 'displayname': 'Mina'}
            },
            {
              'event_id': r'$c',
              'type': 'org.matrix.msc3401.call.member',
              'sender': '@mina:matrix.org',
              'state_key': '@mina:matrix.org',
              'origin_server_ts': 2000,
              'content': {
                'memberships': [
                  {'application': 'm.call'}
                ]
              }
            },
            {
              'event_id': r'$t',
              'type': 'm.room.topic',
              'sender': '@mina:matrix.org',
              'state_key': '',
              'origin_server_ts': 3000,
              'content': {'topic': 'hidden state'}
            },
            {
              'event_id': r'$v',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 4000,
              'content': {
                'msgtype': 'm.video',
                'body': '* Direct URL: https://mxc.example/clip.mp4 (0:44)',
                'filename': 'clip.mp4',
                'url': 'mxc://kitty.haus/vid',
                'info': {
                  'thumbnail_url': 'mxc://kitty.haus/poster',
                  'w': 376,
                  'h': 78
                }
              }
            },
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.pump();
    expect(find.text('Mina joined the room'), findsOneWidget);
    expect(find.text('mina joined the call'), findsOneWidget);
    expect(find.textContaining('m.room.member'), findsNothing);
    expect(find.textContaining('call.member'), findsNothing);
    expect(find.textContaining('Direct URL'), findsNothing);
    // poster keeps intrinsic 376x78 box, not a cropped 420 banner
    expect(t.getSize(find.byType(Image)), const Size(376, 78));
  });

  testWidgets(
      'inbox All/Highlights/room filters, load more, tap jumps via context',
      (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final seen = <String>[];
    Map<String, dynamic> notif(String id, int ts, String body,
            {bool read = false, bool highlight = true}) =>
        {
          'room_id': '!b:matrix.org',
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
    final c =
        MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      seen.add('$method $uri');
      if (uri.path.endsWith('/notifications')) {
        final q = uri.queryParameters;
        if (q['from'] == 'n2') {
          return {
            'notifications': [
              notif(r'$old', 8000, 'older server ping', read: true)
            ],
          };
        }
        if (q['only'] == 'highlight') {
          return {
            'notifications': [notif(r'$hl', 9600, 'highlight ping')],
          };
        }
        return {
          'notifications': [
            notif(r'$srv', 9000, 'server ping'),
            notif(r'$all', 9500, 'plain notification',
                read: true, highlight: false),
          ],
          'next_token': 'n2',
        };
      }
      if (uri.path.contains('/context/')) {
        Map<String, dynamic> ev(String id, int ts, String body) => {
              'event_id': id,
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': {'msgtype': 'm.text', 'body': body},
            };
        return {
          'start': 's1',
          'events_before': [ev(r'$before', 8500, 'context before')],
          'event': ev(r'$srv', 9000, 'server ping'),
          'events_after': [ev(r'$after', 9100, 'context after')],
        };
      }
      throw Exception('unexpected $method $uri');
    })
          ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            {
              'event_id': r'$a1',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 1000,
              'content': {'msgtype': 'm.text', 'body': 'hello room'},
            },
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.tap(find.byTooltip('Inbox'));
    await t.pumpAndSettle();
    // Default All: unified fetch with no only= param, grouping,
    // unread/read counts.
    expect(seen.first, contains('/notifications?limit=24'));
    expect(seen.first, isNot(contains('only=')));
    expect(find.textContaining('mentioned you'), findsOneWidget);
    expect(find.textContaining('server ping'), findsOneWidget);
    expect(find.textContaining('plain notification'), findsOneWidget);
    expect(find.text('1 unread · 2 shown'), findsOneWidget);
    expect(find.text('Earlier'), findsOneWidget);
    final unreadTile = t.widget<ListTile>(find.ancestor(
        of: find.textContaining('mentioned you'),
        matching: find.byType(ListTile)));
    expect(unreadTile.tileColor, isNotNull);
    // Load more paginates with from=next_token, then end marker.
    await t.tap(find.text('Load more'));
    await t.pumpAndSettle();
    expect(seen.last, contains('from=n2'));
    expect(find.textContaining('older server ping'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);
    expect(find.text('End of notifications.'), findsOneWidget);
    // Highlights tab: only=highlight server query.
    await t.tap(find.text('Highlights'));
    await t.pumpAndSettle();
    expect(seen.last, contains('/notifications?only=highlight&limit=24'));
    expect(find.textContaining('highlight ping'), findsOneWidget);
    expect(find.textContaining('plain notification'), findsNothing);
    // Back to All: cached pages return instantly (no refetch),
    // older Load-more page and end marker kept.
    final beforeAll = seen.length;
    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    expect(seen.length, beforeAll);
    expect(find.textContaining('older server ping'), findsOneWidget);
    expect(find.text('End of notifications.'), findsOneWidget);
    // This room filters locally (no new fetch): server entries
    // are in !b, current room is General (!a).
    final beforeRoomFilter = seen.length;
    await t.tap(find.textContaining('This room'));
    await t.pumpAndSettle();
    expect(seen.length, beforeRoomFilter);
    expect(find.text('No notifications in this room'), findsOneWidget);
    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    // Tap unloaded event: fetch context, jump into its room highlighted.
    await t.tap(find.textContaining('mentioned you').first);
    await t.pumpAndSettle();
    expect(seen.last, contains('/context/'));
    expect(find.textContaining('jumped to message in'), findsOneWidget);
    expect(find.text('context before'), findsOneWidget);
    expect(find.text('server ping'), findsOneWidget);
    expect(find.text('context after'), findsOneWidget);
    expect(c.rooms['!b:matrix.org']!.events.length, 3);
  });

  testWidgets('spaces: avatar, highlight, header, filter, nested, Home',
      (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    final mediaSeen = <String>[];
    final c = MatrixClient(mediaRequest: (uri, {required auth}) async {
      mediaSeen.add('$uri auth=$auth');
      return png;
    })
      ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    Map<String, dynamic> spaceRoom(String name,
            {String? avatar, List<String> children = const []}) =>
        {
          'name': name,
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              'content': {'type': 'm.space'}
            },
            if (avatar != null)
              {
                'type': 'm.room.avatar',
                'state_key': '',
                'content': {'url': avatar}
              },
            for (final id in children)
              {
                'type': 'm.space.child',
                'state_key': id,
                'content': {
                  'via': ['matrix.org']
                }
              },
          ],
          'timeline': [],
        };
    Map<String, dynamic> chatRoom(String name, int ts) => {
          'name': name,
          'required_state': [
            {'type': 'm.room.create', 'state_key': '', 'content': {}},
            {
              'type': 'm.room.member',
              'state_key': '@mina:matrix.org',
              'content': {
                'membership': 'join',
                'displayname': 'Mina',
                'avatar_url': 'mxc://matrix.org/minaavatar'
              }
            },
          ],
          'timeline': [
            {
              'event_id': '\$m$ts',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': ts,
              'content': {'msgtype': 'm.text', 'body': 'hello $name'}
            }
          ],
        };
    c.applySync({
      'rooms': {
        '!root:matrix.org': spaceRoom('Root Space',
            avatar: 'mxc://matrix.org/rootavatar',
            children: ['!alpha:matrix.org', '!nested:matrix.org']),
        '!nested:matrix.org':
            spaceRoom('Nested Space', children: ['!beta:matrix.org']),
        '!alpha:matrix.org': chatRoom('Alpha Room', 2000),
        '!beta:matrix.org': chatRoom('Beta Room', 3000),
        '!outside:matrix.org': chatRoom('Outside Room', 4000),
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.pump();

    bool railSelected(String key) {
      final container = t.widget<Container>(find
          .descendant(
              of: find.byKey(ValueKey(key)), matching: find.byType(Container))
          .first);
      final border = (container.decoration as BoxDecoration).border as Border;
      return border.top.color == Colors.white;
    }

    // Home first: all rooms, Home highlighted, space avatar fetched
    // as an authenticated thumbnail, nested space shows its initial.
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Outside Room'), findsWidgets);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(railSelected('space-home'), isTrue);
    expect(railSelected('space-!root:matrix.org'), isFalse);
    expect(
        mediaSeen.any((u) =>
            u.contains('/_matrix/client/v1/media/thumbnail/matrix.org/'
                'rootavatar') &&
            u.contains('width=96') &&
            u.endsWith('auth=true')),
        isTrue);
    expect(
        find.descendant(
            of: find.byKey(const ValueKey('space-!nested:matrix.org')),
            matching: find.text('N')),
        findsOneWidget);
    // Sender (user) avatar fetched the same authenticated way.
    expect(mediaSeen.any((u) => u.contains('minaavatar')), isTrue);

    // Rail tree: nested space indented and smaller than root.
    final rootPos =
        t.getTopLeft(find.byKey(const ValueKey('space-!root:matrix.org')));
    final nestedPos =
        t.getTopLeft(find.byKey(const ValueKey('space-!nested:matrix.org')));
    expect(nestedPos.dx, greaterThan(rootPos.dx));
    // Avatar itself is smaller nested (rail hit area is full
    // width for both).
    expect(
        t
            .getSize(find.descendant(
                of: find.byKey(const ValueKey('space-!nested:matrix.org')),
                matching: find.byType(CircleAvatar)))
            .width,
        lessThan(t
            .getSize(find.descendant(
                of: find.byKey(const ValueKey('space-!root:matrix.org')),
                matching: find.byType(Image)))
            .width));
    // Pick Root: header names it, Subspaces/Rooms sections, list =
    // its rooms incl. nested subspace's, outside room gone, and
    // its first room (Beta, most recent) opens in place of Outside.
    await t.tap(find.byKey(const ValueKey('space-!root:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('Root Space'), findsOneWidget);
    expect(find.text('Subspaces'), findsOneWidget);
    expect(find.text('Rooms'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(find.text('Outside Room'), findsNothing);
    expect(find.byIcon(Icons.chevron_right), findsOneWidget);
    // Space avatar image is circular cover-crop, not stretched.
    final avatarImg = t.widget<Image>(find
        .descendant(
            of: find.byKey(const ValueKey('space-!root:matrix.org')),
            matching: find.byType(Image))
        .first);
    expect(avatarImg.fit, BoxFit.cover);
    expect(avatarImg.width, avatarImg.height);
    expect(railSelected('space-!root:matrix.org'), isTrue);
    expect(railSelected('space-home'), isFalse);
    expect(c.selectedSpaceId, '!root:matrix.org');
    // Subspace is navigable from the room list too.
    expect(find.byKey(const ValueKey('subspace-!nested:matrix.org')),
        findsOneWidget);

    await t.tap(find.byKey(const ValueKey('subspace-!nested:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('Nested Space'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(find.text('Alpha Room'), findsNothing);
    expect(railSelected('space-!nested:matrix.org'), isTrue);

    // Home resets to all rooms; sending still disabled.
    await t.tap(find.byKey(const ValueKey('space-home')));
    await t.pump();
    await t.pump();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Outside Room'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(railSelected('space-home'), isTrue);
    expect(c.selectedSpaceId, isNull);
    final composer = t.widget<TextField>(find.byType(TextField).last);
    expect(composer.enabled, isFalse);
  });

  testWidgets(
      'JuiceMC subspace: drill filter/title/highlight, '
      'back-to-parent, Home', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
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
                for (final id in ['!juice:matrix.org', '!alpha:matrix.org'])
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
              // Untyped subspace: no room_type, child with no via.
              'room_id': '!juice:matrix.org',
              'name': 'JuiceMC',
              'children_state': [
                {
                  'type': 'm.space.child',
                  'state_key': '!beta:matrix.org',
                  'content': {'suggested': true},
                },
              ],
            },
            {'room_id': '!alpha:matrix.org', 'name': 'Alpha Room'},
            {'room_id': '!beta:matrix.org', 'name': 'Beta Room'},
          ],
        };
      },
    )..autoSync = false;
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    Map<String, dynamic> room(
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
              'content': {'msgtype': 'm.text', 'body': 'hello $name'},
            },
          ],
        };
    c.applySync({
      'rooms': {
        '!parent:matrix.org': room(
          'Parent Space',
          1500,
          space: true,
          children: ['!juice:matrix.org', '!alpha:matrix.org'],
        ),
        '!juice:matrix.org': room('JuiceMC', 2500),
        '!alpha:matrix.org': room('Alpha Room', 2000),
        '!beta:matrix.org': room('Beta Room', 3000),
        '!outside:matrix.org': room('Outside Room', 4000),
      },
    });
    await c.loadSpaceHierarchy('!parent:matrix.org');
    await t.pumpWidget(
      MaterialApp(
        home: ShellPage(client: c, onLogout: () {}),
      ),
    );
    await t.pump();
    await t.pump();

    bool railSelected(String key) {
      final container = t.widget<Container>(
        find
            .descendant(
              of: find.byKey(ValueKey(key)),
              matching: find.byType(Container),
            )
            .first,
      );
      final border = (container.decoration as BoxDecoration).border as Border;
      return border.top.color == Colors.white;
    }

    // Home: JuiceMC is a space (rail), not an ordinary room row.
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('JuiceMC'), findsNothing);
    expect(
      find.byKey(const ValueKey('space-!juice:matrix.org')),
      findsOneWidget,
    );

    // Parent: JuiceMC is a subspace row, rooms filter recursively.
    await t.tap(find.byKey(const ValueKey('space-!parent:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('Parent Space'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('subspace-!juice:matrix.org')),
      findsOneWidget,
    );
    expect(find.text('Space'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(railSelected('space-!parent:matrix.org'), isTrue);

    // Drill: title/filter/highlight move to JuiceMC.
    await t.tap(find.byKey(const ValueKey('subspace-!juice:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('JuiceMC'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(find.text('Alpha Room'), findsNothing);
    expect(railSelected('space-!juice:matrix.org'), isTrue);
    expect(railSelected('space-!parent:matrix.org'), isFalse);
    expect(c.selectedSpaceId, '!juice:matrix.org');
    expect(find.byTooltip('Back to Parent Space'), findsOneWidget);

    // Back to parent restores its title/filter/highlight.
    await t.tap(find.byKey(const ValueKey('space-back')));
    await t.pump();
    await t.pump();
    expect(find.text('Parent Space'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('subspace-!juice:matrix.org')),
      findsOneWidget,
    );
    expect(railSelected('space-!parent:matrix.org'), isTrue);
    expect(c.selectedSpaceId, '!parent:matrix.org');

    // Drill again, then header Home resets to all rooms.
    await t.tap(find.byKey(const ValueKey('subspace-!juice:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('JuiceMC'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('space-home-header')));
    await t.pump();
    await t.pump();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(find.text('Outside Room'), findsOneWidget);
    expect(railSelected('space-home'), isTrue);
    expect(c.selectedSpaceId, isNull);

    // Rail-picked subspace: back uses the hierarchy parent.
    await t.tap(find.byKey(const ValueKey('space-!juice:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('JuiceMC'), findsOneWidget);
    expect(find.byTooltip('Back to Parent Space'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('space-back')));
    await t.pump();
    await t.pump();
    expect(find.text('Parent Space'), findsOneWidget);
    expect(c.selectedSpaceId, '!parent:matrix.org');
  });

  testWidgets(
      'child probe: untyped subspace omitted by parent hierarchy '
      'shows as subspace row and drills in', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    Map<String, dynamic> childState(String id) => {
          'type': 'm.space.child',
          'state_key': id,
          'content': {
            'via': ['matrix.org'],
          },
        };
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        expect(uri.path, contains('/hierarchy'));
        if (uri.path.contains('juice')) {
          // Probe root: children_state classifies the untyped
          // subspace the parent hierarchy could not.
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
        // Parent hierarchy: JuiceMC entry has no room_type and
        // no children_state (server recurses only typed spaces).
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
    )..autoSync = false;
    c.session = Session(
      baseUrl: 'https://matrix-client.matrix.org',
      accessToken: 'x',
      deviceId: 'D',
      userId: '@me:matrix.org',
    );
    Map<String, dynamic> room(String name, int ts,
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
              'content': {'msgtype': 'm.text', 'body': 'hello $name'},
            },
          ],
        };
    c.applySync({
      'rooms': {
        '!parent:matrix.org': room('Parent Space', 1500,
            space: true, children: ['!juice:matrix.org', '!alpha:matrix.org']),
        '!juice:matrix.org': room('JuiceMC', 2500),
        '!alpha:matrix.org': room('Alpha Room', 2000),
        '!beta:matrix.org': room('Beta Room', 3000),
      },
    });
    // Before the probe JuiceMC is an ordinary room row.
    expect(c.rooms['!juice:matrix.org']!.isSpaceRoom, isFalse);
    await c.loadSpaceHierarchy('!parent:matrix.org');
    await t.pumpWidget(
      MaterialApp(
        home: ShellPage(client: c, onLogout: () {}),
      ),
    );
    await t.pump();
    await t.pump();

    // Home: JuiceMC is in the rail, not a room row.
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('JuiceMC'), findsNothing);
    expect(
      find.byKey(const ValueKey('space-!juice:matrix.org')),
      findsOneWidget,
    );
    // Parent: subspace row, rooms filter through it.
    await t.tap(find.byKey(const ValueKey('space-!parent:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('Parent Space'), findsOneWidget);
    expect(find.text('Subspaces'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('subspace-!juice:matrix.org')),
      findsOneWidget,
    );
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    // Drill: only JuiceMC's rooms.
    await t.tap(find.byKey(const ValueKey('subspace-!juice:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('JuiceMC'), findsOneWidget);
    expect(find.text('Beta Room'), findsWidgets);
    expect(find.text('Alpha Room'), findsNothing);
    expect(c.selectedSpaceId, '!juice:matrix.org');
  });

  testWidgets('reactions, reply quote, grouping, status, settings, call',
      (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final c = MatrixClient()..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'DEV1',
        userId: '@me:matrix.org');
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
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'required_state': [
            {
              'type': 'm.room.encryption',
              'state_key': '',
              'content': {'algorithm': 'm.megolm.v1.aes-sha2'}
            },
            {
              'type': 'm.room.member',
              'state_key': '@mina:matrix.org',
              'content': {'membership': 'join', 'displayname': 'Mina'}
            },
          ],
          'timeline': [
            ev(r'$orig', '@mina:matrix.org', 100000,
                {'msgtype': 'm.text', 'body': 'original text'}),
            ev(r'$grouped', '@mina:matrix.org', 160000,
                {'msgtype': 'm.text', 'body': 'second in a row'}),
            ev(r'$reply', '@jon:matrix.org', 200000, {
              'msgtype': 'm.text',
              'body': '> <@mina:matrix.org> original text\n\nmy reply',
              'm.relates_to': {
                'm.in_reply_to': {'event_id': r'$orig'}
              },
            }),
            ev(
                r'$r1',
                '@jon:matrix.org',
                210000,
                {
                  'm.relates_to': {
                    'rel_type': 'm.annotation',
                    'event_id': r'$orig',
                    'key': '👍',
                  }
                },
                type: 'm.reaction'),
            ev(
                r'$r2',
                '@me:matrix.org',
                220000,
                {
                  'm.relates_to': {
                    'rel_type': 'm.annotation',
                    'event_id': r'$orig',
                    'key': '👍',
                  }
                },
                type: 'm.reaction'),
            ev(r'$edit', '@mina:matrix.org', 300000, {
              'msgtype': 'm.text',
              'body': '* fixed text',
              'm.new_content': {'msgtype': 'm.text', 'body': 'fixed text'},
              'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'},
            }),
            ev(r'$gone', '@jon:matrix.org', 310000, {}, unsigned: {
              'redacted_because': {'type': 'm.room.redaction'}
            }),
            ev(r'$audio', '@mina:matrix.org', 320000, {
              'msgtype': 'm.audio',
              'body': 'voice.ogg',
              'filename': 'voice.ogg',
              'url': 'mxc://matrix.org/voice',
              'info': {'size': 2048, 'duration': 5000},
            }),
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    expect(find.text('🔒 Encrypted'), findsOneWidget);
    expect(find.textContaining('signed in @me:matrix.org · syncing'),
        findsOneWidget);
    expect(find.text('Start of loaded history'), findsOneWidget);
    expect(find.text('👍 2'), findsOneWidget);
    // Reply quote shows the edited body, like the message row.
    expect(find.textContaining('↩ Mina: fixed text'), findsOneWidget);
    expect(find.text('my reply'), findsOneWidget);
    expect(find.textContaining('<@mina'), findsNothing);
    expect(find.text('second in a row'), findsOneWidget);
    // Grouped: Mina header for orig/audio only, not the
    // consecutive second message. The edit folds into the
    // original row: no second message, no old body.
    expect(find.textContaining('Mina  '), findsNWidgets(2));
    expect(find.text('fixed text'), findsOneWidget);
    expect(find.text('original text'), findsNothing);
    expect(find.text('(edited)'), findsOneWidget);
    expect(find.text('Message deleted'), findsOneWidget);
    expect(find.text('voice.ogg'), findsOneWidget);
    expect(find.textContaining('2.0 KiB'), findsOneWidget);
    // Search clear button.
    await t.enterText(find.byType(TextField).first, 'fixed');
    await t.pump();
    expect(find.byTooltip('Clear search'), findsOneWidget);
    // Edited body found once, not original+edit duplicates
    // (exact text: the reply quote carries a ↩ prefix).
    expect(find.text('Mina: fixed text'), findsOneWidget);
    await t.tap(find.byTooltip('Clear search'));
    await t.pump();
    expect(find.byTooltip('Clear search'), findsNothing);
    // Settings via header menu: sliding-sync + device rows.
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pumpAndSettle();
    expect(find.text('Sliding sync'), findsOneWidget);
    expect(find.textContaining('MSC4186'), findsOneWidget);
    expect(find.text('DEV1'), findsOneWidget);
    // Call placeholder names the room.
    await t.tap(find.byTooltip('Call').first);
    await t.pumpAndSettle();
    expect(find.text('No active call — General'), findsOneWidget);
  });

  testWidgets('login: stretch buttons, empty username error, show password',
      (t) async {
    t.view.physicalSize = const Size(800, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const channel =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => null);
    addTearDown(() => t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await t.pumpWidget(const EleflantApp());
    await t.pump();
    await t.pump();
    expect(find.text('Eleflant'), findsOneWidget);
    expect(find.text('Sending is disabled.'), findsOneWidget);
    expect(t.getSize(find.byType(FilledButton)).width, greaterThan(300));
    await t.tap(find.byTooltip('Show password'));
    await t.pump();
    expect(find.byTooltip('Hide password'), findsOneWidget);
    await t.tap(find.text('Sign in'));
    await t.pump();
    expect(find.textContaining('Login failed: Enter your username'),
        findsOneWidget);
  });
  testWidgets(
      'pins panel: preview, context jump+highlight, back-nav, '
      'empty state, sending disabled', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final seen = <String>[];
    Map<String, dynamic> ev(String id, int ts, String body) => {
          'event_id': id,
          'type': 'm.room.message',
          'sender': '@mina:matrix.org',
          'origin_server_ts': ts,
          'content': {'msgtype': 'm.text', 'body': body},
        };
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        seen.add('$method $uri');
        if (uri.path.contains('/context/')) {
          return {
            'start': 's1',
            'events_before': [ev(r'$ctx-before', 400, 'before the pin')],
            'event': ev(r'$pin-old', 500, 'ancient pinned wisdom'),
            'events_after': [ev(r'$ctx-after', 600, 'after the pin')],
          };
        }
        if (uri.pathSegments.last == r'$pin-old') {
          return ev(r'$pin-old', 500, 'ancient pinned wisdom');
        }
        throw Exception('unexpected $method $uri');
      },
    )..autoSync = false;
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
            {
              'type': 'm.room.pinned_events',
              'state_key': '',
              'sender': '@mod:matrix.org',
              'content': {
                'pinned': [r'$pin-old', r'$e59'],
              },
            },
            {
              'type': 'm.room.member',
              'state_key': '@mina:matrix.org',
              'sender': '@mina:matrix.org',
              'content': {'membership': 'join', 'displayname': 'Mina M'},
            },
          ],
          'timeline': [
            for (var i = 0; i < 60; i++) ev('\$e$i', 1000 + i, 'message $i'),
          ],
        },
        '!b:matrix.org': {
          'name': 'Random',
          'timeline': [ev(r'$b1', 900, 'random hello')],
        },
      },
    });
    await t.pumpWidget(
      MaterialApp(
        home: ShellPage(client: c, onLogout: () {}),
      ),
    );
    await t.pump();
    // Sit at the bottom, then open the panel: badge count, previews
    // for the unloaded pin (single-event fetch) and the loaded pin.
    ScrollPosition pos() => t
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(const ValueKey('timeline-!a:matrix.org')),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    pos().jumpTo(pos().maxScrollExtent);
    await t.pump();
    expect(find.text('2'), findsOneWidget); // pin badge
    await t.tap(find.byKey(const ValueKey('pins-button')));
    await t.pumpAndSettle();
    expect(find.text('Pinned messages — General'), findsOneWidget);
    expect(find.text('ancient pinned wisdom'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey(r'pin-$e59')),
        matching: find.text('message 59'),
      ),
      findsOneWidget,
    );
    expect(find.text('Mina M'), findsWidgets);
    expect(seen.where((u) => u.contains('/event/')).length, 1);
    // No pin/unpin affordance, composer still disabled.
    expect(find.byTooltip('Pin message'), findsNothing);
    expect(find.byTooltip('Unpin message'), findsNothing);
    // Tap the unloaded pin: context loads, landing highlighted
    // with surrounding context and a back chip.
    await t.tap(find.byKey(const ValueKey(r'pin-$pin-old')));
    await t.pumpAndSettle();
    expect(seen.last, contains('/context/'));
    expect(find.text('before the pin'), findsOneWidget);
    expect(find.text('ancient pinned wisdom'), findsOneWidget);
    expect(find.text('after the pin'), findsOneWidget);
    expect(find.byKey(const ValueKey('pins-back')), findsOneWidget);
    final composer = t.widget<TextField>(find.byType(TextField).last);
    expect(composer.enabled, isFalse);
    // Back returns to the bottom we jumped from, chip gone.
    await t.tap(find.byKey(const ValueKey('pins-back')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('pins-back')), findsNothing);
    expect(pos().maxScrollExtent - pos().pixels, lessThan(80));
    // Room with no pins: panel says so.
    await t.tap(find.text('Random'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('pins-button')));
    await t.pumpAndSettle();
    expect(find.text('No pinned messages in this room'), findsOneWidget);
    await t.tap(find.byTooltip('Close pinned messages'));
    await t.pumpAndSettle();
    expect(find.text('No pinned messages in this room'), findsNothing);
  });

  testWidgets(
      'threads list/open, poll card, sticker+emoji, receipts, '
      'presence, spoiler, link preview', (t) async {
    t.view.physicalSize = const Size(1400, 1700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    final seen = <String>[];
    final c = MatrixClient(
      mediaRequest: (uri, {required auth}) async => png,
      request: (method, uri, {json, form, auth = true}) async {
        seen.add(uri.toString());
        if (uri.path.endsWith('/threads')) {
          return {'chunk': <dynamic>[]};
        }
        if (uri.path.contains('/relations/')) {
          return {
            'chunk': [
              {
                'event_id': r'$tr2',
                'type': 'm.room.message',
                'sender': '@jon:matrix.org',
                'origin_server_ts': 2500,
                'content': {
                  'msgtype': 'm.text',
                  'body': 'fetched thread reply',
                  'm.relates_to': {
                    'rel_type': 'm.thread',
                    'event_id': r'$root'
                  },
                },
              },
            ]
          };
        }
        if (uri.path.contains('preview_url')) {
          return {
            'og:title': 'Example Title',
            'og:description': 'An example page',
            'og:site_name': 'Example',
            'og:image': 'mxc://matrix.org/og',
          };
        }
        throw Exception('unexpected $uri');
      },
    )..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    Map<String, dynamic> ev(
            String id, String sender, int ts, Map<String, dynamic> content,
            {String type = 'm.room.message'}) =>
        {
          'event_id': id,
          'type': type,
          'sender': sender,
          'origin_server_ts': ts,
          'content': content,
        };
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
      'extensions': {
        'receipts': {
          'rooms': {
            '!a:matrix.org': {
              '@jon:matrix.org': {
                'm.read': {'event_id': r'$root'}
              },
            },
          },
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
                'images': {
                  'cat': {'url': 'mxc://matrix.org/cat'}
                },
              },
            },
            {
              'type': 'm.room.member',
              'state_key': '@mina:matrix.org',
              'sender': '@mina:matrix.org',
              'content': {'membership': 'join', 'displayname': 'Mina'},
            },
            {
              'type': 'm.room.member',
              'state_key': '@jon:matrix.org',
              'sender': '@jon:matrix.org',
              'content': {'membership': 'join', 'displayname': 'Jon'},
            },
          ],
          'timeline': [
            ev(r'$root', '@mina:matrix.org', 1000,
                {'msgtype': 'm.text', 'body': 'thread root here'}),
            ev(r'$tr1', '@jon:matrix.org', 2000, {
              'msgtype': 'm.text',
              'body': 'loaded thread reply',
              'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'},
            }),
            ev(
                r'$poll',
                '@mina:matrix.org',
                3000,
                {
                  'm.poll': {
                    'question': {
                      'm.text': [
                        {'body': 'Best pet?'}
                      ]
                    },
                    'kind': 'm.disclosed',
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
                },
                type: 'm.poll.start'),
            ev(
                r'$vote',
                '@jon:matrix.org',
                3500,
                {
                  'm.selections': ['cats'],
                  'm.relates_to': {
                    'rel_type': 'm.reference',
                    'event_id': r'$poll'
                  },
                },
                type: 'm.poll.response'),
            ev(r'$emoji', '@mina:matrix.org', 4000, {
              'msgtype': 'm.text',
              'body': 'hi :cat:',
              'format': 'org.matrix.custom.html',
              'formatted_body':
                  'hi <img data-mx-emoticon src="mxc://matrix.org/cat" '
                      'alt=":cat:" title=":cat:" height="32">',
            }),
            ev(
                r'$react',
                '@jon:matrix.org',
                4500,
                {
                  'm.relates_to': {
                    'rel_type': 'm.annotation',
                    'event_id': r'$emoji',
                    'key': 'mxc://matrix.org/cat',
                  },
                },
                type: 'm.reaction'),
            ev(
                r'$sticker',
                '@jon:matrix.org',
                5000,
                {
                  'body': 'a big cat',
                  'url': 'mxc://matrix.org/bigcat',
                  'info': {'w': 256, 'h': 256},
                },
                type: 'm.sticker'),
            ev(r'$spoiler', '@mina:matrix.org', 6000, {
              'msgtype': 'm.image',
              'body': 'ending.png',
              'filename': 'ending.png',
              'url': 'mxc://matrix.org/ending',
              'info': {'w': 800, 'h': 600},
              'm.spoiler': true,
              'm.spoiler.reason': 'finale',
            }),
            ev(r'$link', '@jon:matrix.org', 7000, {
              'msgtype': 'm.text',
              'body': 'read https://example.com/a please',
            }),
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));

    // Thread reply hidden from main timeline; chip on the root.
    expect(find.text('thread root here'), findsOneWidget);
    expect(find.text('loaded thread reply'), findsNothing);
    expect(find.byKey(const ValueKey(r'thread-chip-$root')), findsOneWidget);
    expect(find.textContaining('1 reply'), findsOneWidget);
    // Read receipt stack on the root (Jon), presence dot (Mina).
    expect(find.byTooltip('Read by Jon'), findsOneWidget);
    expect(find.byKey(const ValueKey('presence-online')), findsWidgets);
    // Poll renders results read-only; vote event is not a row.
    expect(find.text('Best pet?'), findsOneWidget);
    expect(find.text('Cats'), findsOneWidget);
    expect(find.textContaining('1 · 100%'), findsOneWidget);
    expect(find.text('Voting disabled — sending is off'), findsOneWidget);
    // Custom emoji inline + mxc reaction + sticker image.
    expect(find.byTooltip(':cat:'), findsWidgets);
    expect(find.byTooltip('Custom emoji reaction'), findsOneWidget);
    // Spoiler covered, reason shown, filename/caption hidden.
    expect(find.text('Spoiler — tap to reveal'), findsOneWidget);
    expect(find.text('finale'), findsOneWidget);
    expect(find.text('ending.png'), findsNothing);
    // Link preview card from preview_url.
    expect(find.text('Example Title'), findsOneWidget);
    expect(find.text('An example page'), findsOneWidget);
    expect(seen.any((u) => u.contains('/client/v1/media/preview_url')), isTrue);

    // Reveal spoiler, then hide it again.
    await t
        .ensureVisible(find.byKey(const ValueKey(r'spoiler-reveal-$spoiler')));
    await t.tap(find.byKey(const ValueKey(r'spoiler-reveal-$spoiler')));
    await t.pump();
    expect(
        find.byKey(const ValueKey(r'spoiler-hide-$spoiler')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey(r'spoiler-hide-$spoiler')));
    await t.pump();
    expect(find.text('Spoiler — tap to reveal'), findsOneWidget);

    // Threads panel: list, open thread, fetched reply merges.
    await t.tap(find.byKey(const ValueKey('threads-button')));
    await t.pumpAndSettle();
    expect(find.text('Threads — General'), findsOneWidget);
    expect(find.textContaining('Mina: thread root here'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey(r'thread-$root')));
    await t.pumpAndSettle();
    expect(find.text('loaded thread reply'), findsOneWidget);
    expect(find.text('fetched thread reply'), findsOneWidget);
    expect(seen.any((u) => u.contains('/relations/')), isTrue);
    // Thread composer disabled too.
    final composer = t.widget<TextField>(find.byType(TextField).last);
    expect(composer.enabled, isFalse);
    await t.tap(find.byTooltip('Close threads'));
    await t.pumpAndSettle();
  });

  testWidgets('media gallery grid, spoiler cell, tap jumps to message',
      (t) async {
    t.view.physicalSize = const Size(1400, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    final c = MatrixClient(mediaRequest: (uri, {required auth}) async => png)
      ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    Map<String, dynamic> ev(String id, int ts, Map<String, dynamic> content,
            {String type = 'm.room.message'}) =>
        {
          'event_id': id,
          'type': type,
          'sender': '@mina:matrix.org',
          'origin_server_ts': ts,
          'content': content,
        };
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            ev(r'$img', 1000, {
              'msgtype': 'm.image',
              'body': 'first photo',
              'filename': 'a.png',
              'url': 'mxc://matrix.org/a',
              'info': {'w': 800, 'h': 600},
            }),
            ev(r'$vid', 2000, {
              'msgtype': 'm.video',
              'body': 'clip.mp4',
              'url': 'mxc://matrix.org/v',
              'info': {
                'w': 640,
                'h': 360,
                'duration': 9000,
                'thumbnail_url': 'mxc://matrix.org/poster',
              },
            }),
            ev(r'$sp', 3000, {
              'msgtype': 'm.image',
              'body': 'secret.png',
              'filename': 'secret.png',
              'url': 'mxc://matrix.org/secret',
              'info': {'w': 800, 'h': 600},
              'm.spoiler': true,
            }),
            ev(
                r'$st',
                4000,
                {
                  'body': 'cat sticker',
                  'url': 'mxc://matrix.org/st',
                  'info': {'w': 256, 'h': 256},
                },
                type: 'm.sticker'),
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('gallery-button')));
    await t.pumpAndSettle();
    expect(find.text('Media — General'), findsOneWidget);
    expect(find.byKey(const ValueKey(r'gallery-$img')), findsOneWidget);
    expect(find.byKey(const ValueKey(r'gallery-$vid')), findsOneWidget);
    expect(find.byKey(const ValueKey(r'gallery-$st')), findsOneWidget);
    expect(find.text('Sticker'), findsOneWidget);
    // Spoiler cell covered; first tap reveals, second jumps.
    expect(find.text('Spoiler'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey(r'gallery-$sp')));
    await t.pump();
    expect(find.text('Spoiler'), findsNothing);
    expect(find.text('Media — General'), findsOneWidget);
    // Jump to the photo: gallery closes, back chip offered.
    await t.tap(find.byKey(const ValueKey(r'gallery-$img')));
    await t.pumpAndSettle();
    expect(find.text('Media — General'), findsNothing);
    expect(find.text('first photo'), findsOneWidget);
    expect(find.byKey(const ValueKey('pins-back')), findsOneWidget);
  });


  testWidgets('gallery audio/file cells, unloaded audio jump via context',
      (t) async {
    t.view.physicalSize = const Size(1400, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final seen = <String>[];
    Map<String, dynamic> ev(String id, int ts, Map<String, dynamic> content) =>
        {
          'event_id': id,
          'type': 'm.room.message',
          'sender': '@mina:matrix.org',
          'origin_server_ts': ts,
          'content': content,
        };
    final audio = ev(r'$aud', 2000, {
      'msgtype': 'm.audio',
      'body': 'voice.ogg',
      'filename': 'voice.ogg',
      'url': 'mxc://matrix.org/aud',
      'info': {'duration': 5000, 'mimetype': 'audio/ogg'},
    });
    final c = MatrixClient(request: (method, uri, {json, form, auth = true}) async {
      seen.add('$method $uri');
      if (uri.path.contains('/context/')) {
        return {
          'start': 's1',
          'events_before': [
            ev(r'$before', 1500, {'msgtype': 'm.text', 'body': 'before audio'})
          ],
          'event': audio,
          'events_after': [
            ev(r'$after', 2500, {'msgtype': 'm.text', 'body': 'after audio'})
          ],
        };
      }
      throw Exception('unexpected $method $uri');
    })
      ..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'rooms': {
        '!a:matrix.org': {
          'name': 'General',
          'timeline': [
            ev(r'$t1', 1000, {'msgtype': 'm.text', 'body': 'hello'}),
            audio,
            ev(r'$file', 3000, {
              'msgtype': 'm.file',
              'body': 'notes.pdf',
              'filename': 'notes.pdf',
              'url': 'mxc://matrix.org/file',
              'info': {'size': 1234},
            }),
          ],
        },
      },
    });
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('gallery-button')));
    await t.pumpAndSettle();
    // Audio/file cells exist with label tiles (no image fetch).
    expect(find.byKey(const ValueKey(r'gallery-$aud')), findsOneWidget);
    expect(find.byKey(const ValueKey(r'gallery-$file')), findsOneWidget);
    expect(find.text('voice.ogg'), findsWidgets);
    // Message leaves loaded history (sync replace) while the
    // gallery cell is on screen: tap must /context-fetch it back.
    c.rooms['!a:matrix.org']!.events.removeWhere((e) => e.id == r'$aud');
    await t.tap(find.byKey(const ValueKey(r'gallery-$aud')));
    await t.pumpAndSettle();
    expect(seen.any((u) => u.contains('/context/%24aud')), isTrue);
    expect(find.text('Media — General'), findsNothing);
    expect(find.text('before audio'), findsOneWidget);
    expect(find.text('after audio'), findsOneWidget);
    expect(find.textContaining('jumped to message in'), findsOneWidget);
    expect(find.byKey(const ValueKey('pins-back')), findsOneWidget);
  });

  // PC polish retest (ba2f7aa): search hang, header topic clip,
  // preview crop, double (edited), space title truncation, own
  // Offline presence, '1 rooms', Home rail from Call tab.
  testWidgets('polish retest bugs', (t) async {
    t.view.physicalSize = const Size(1280, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=');
    const topic = 'Rules in short:\n1. Respect others.\n'
        '2. Profanity, obscenity, vulgarity, etc. is prohibited.\n'
        '3. Spamming and unsolicited advertising are prohibited.';
    final c = MatrixClient(
      mediaRequest: (uri, {required auth}) async => png,
      request: (method, uri, {json, form, auth = true}) {
        if (uri.path.contains('preview_url')) {
          return Future.value({
            'og:title': 'Migration · Discussion #2399',
            'og:description': 'Is it possible to migrate?',
            'og:site_name': 'GitHub',
            'og:image': 'mxc://matrix.org/og',
          });
        }
        if (uri.path.endsWith('/search')) {
          return Completer<dynamic>().future; // server search hangs
        }
        throw Exception('unexpected $uri');
      },
    )..autoSync = false;
    c.session = Session(
        baseUrl: 'https://matrix-client.matrix.org',
        accessToken: 'x',
        deviceId: 'D',
        userId: '@me:matrix.org');
    c.applySync({
      'presence': {
        'events': [
          {
            'type': 'm.presence',
            'sender': '@me:matrix.org',
            'content': {'user_id': '@me:matrix.org', 'presence': 'offline'},
          },
        ],
      },
      'rooms': {
        '!gp:matrix.org': {
          'name': 'GriefPrevention',
          'required_state': [
            {
              'type': 'm.room.create',
              'state_key': '',
              'content': {'type': 'm.space'}
            },
            {
              'type': 'm.room.topic',
              'state_key': '',
              'content': {'topic': 'Official GriefPrevention Matrix.org space'}
            },
            {
              'type': 'm.space.child',
              'state_key': '!room:matrix.org',
              'content': {
                'via': ['matrix.org']
              }
            },
          ],
          'timeline': [],
        },
        '!room:matrix.org': {
          'name': 'GriefPrevention',
          'required_state': [
            {
              'type': 'm.room.topic',
              'state_key': '',
              'content': {'topic': topic}
            },
            {
              'type': 'm.room.member',
              'state_key': '@me:matrix.org',
              'content': {'membership': 'join', 'displayname': 'Me'}
            },
          ],
          'timeline': [
            {
              'event_id': r'$edit',
              'type': 'm.room.message',
              'sender': '@me:matrix.org',
              'origin_server_ts': 1000,
              'content': {
                'msgtype': 'm.text',
                'body': '* Wow a test server admin wow (edited)',
                'm.new_content': {
                  'msgtype': 'm.text',
                  'body': 'Wow a test server admin wow (edited)'
                },
                'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$orig'},
              }
            },
            {
              'event_id': r'$link',
              'type': 'm.room.message',
              'sender': '@mina:matrix.org',
              'origin_server_ts': 2000,
              'content': {
                'msgtype': 'm.text',
                'body': 'posted https://github.com/example/discussions/2399'
              }
            },
          ],
        },
      },
    });
    c.lastSyncAt = DateTime.now();
    await t
        .pumpWidget(MaterialApp(home: ShellPage(client: c, onLogout: () {})));
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));

    // Header: room name visible, multiline topic one clipped line
    // between name and sync status, no overlap.
    final topicText = t.widget<Text>(find.text(topic));
    expect(topicText.maxLines, 1);
    final topicRect = t.getRect(find.text(topic));
    expect(topicRect.height, lessThan(20));
    expect(find.byTooltip(topic), findsOneWidget);
    // (edited) once: bridge body marker stripped, shell label kept.
    expect(find.text('Wow a test server admin wow'), findsOneWidget);
    expect(find.text('(edited)'), findsOneWidget);
    expect(find.textContaining('admin wow (edited)'), findsNothing);
    // Link preview image wide + contain, inside the card.
    final card = find.byKey(const ValueKey(
        'link-preview-https://github.com/example/discussions/2399'));
    expect(card, findsOneWidget);
    final img = t
        .widget<Image>(find.descendant(of: card, matching: find.byType(Image)));
    expect(img.fit, BoxFit.contain);
    expect(img.width, greaterThan(img.height!));
    expect(
        t
            .getRect(find.descendant(of: card, matching: find.byType(Image)))
            .right,
        lessThanOrEqualTo(t.getRect(card).right));
    // Own presence dot online while synced, not server Offline.
    expect(find.byKey(const ValueKey('presence-online')), findsWidgets);
    expect(find.byKey(const ValueKey('presence-offline')), findsNothing);

    // Pick the space: status grammar + title fits untruncated.
    await t.tap(find.byKey(const ValueKey('space-!gp:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('space: GriefPrevention · 1 room'), findsOneWidget);
    expect(find.textContaining('1 rooms'), findsNothing);
    final title = find.byWidgetPredicate((w) =>
        w is Text && w.data == 'GriefPrevention' && w.style?.fontSize == 19);
    expect(title, findsOneWidget);
    // Test font is 1em/glyph, so assert the width the title gets
    // (was ~136px, truncating GriefPrevention; now >160px) plus
    // the full-name tooltip for genuinely long names.
    expect(t.getSize(title).width, greaterThan(160));
    expect(find.byTooltip('GriefPrevention'), findsWidgets);

    // Search 'lamp' with a hanging server search: room list stays
    // while searching, then honest scoped no-results.
    await t.enterText(find.byType(TextField).first, 'lamp');
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Searching…'), findsOneWidget);
    expect(find.text('GriefPrevention'), findsWidgets);
    await t.pump(MatrixClient.searchTimeout + const Duration(seconds: 1));
    await t.pump();
    expect(find.text('Searching…'), findsNothing);
    expect(find.text('No results in GriefPrevention.'), findsOneWidget);
    await t.tap(find.byTooltip('Clear search'));
    await t.pump();
    expect(find.text('No results in GriefPrevention.'), findsNothing);

    // Home rail from Call tab, tapping the rail edge beside the
    // circle (dead area before), returns to chats/Home.
    await t.tap(find.byTooltip('Call').first);
    await t.pump();
    expect(find.text('No active call — GriefPrevention'), findsOneWidget);
    final homeRect = t.getRect(find.byKey(const ValueKey('space-home')));
    await t.tapAt(Offset(4, homeRect.center.dy));
    await t.pump();
    expect(find.textContaining('No active call'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    expect(c.selectedSpaceId, isNull);

    // Settings: own presence Online while synced.
    await t.tap(find.byTooltip('Settings').first);
    await t.pump();
    expect(find.textContaining('Online'), findsOneWidget);
    expect(find.textContaining('Offline'), findsNothing);
  });
}
