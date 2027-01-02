import 'dart:convert';

import 'package:eleflant/matrix.dart';
import 'package:eleflant/shell.dart';
import 'package:flutter/material.dart';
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
    // Back to All, then This room filters locally (no new fetch):
    // server entries are in !b, current room is General (!a).
    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    expect(find.textContaining('server ping'), findsOneWidget);
    final beforeRoomFilter = seen.length;
    await t.tap(find.textContaining('This room'));
    await t.pumpAndSettle();
    expect(seen.length, beforeRoomFilter);
    expect(find.text('No notifications in this room'), findsOneWidget);
    await t.tap(find.text('All'));
    await t.pumpAndSettle();
    // Tap unloaded event: fetch context, jump into its room highlighted.
    await t.tap(find.textContaining('mentioned you'));
    await t.pumpAndSettle();
    expect(seen.last, contains('/context/'));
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

    // Pick Root: header names it, list = its rooms incl. nested
    // subspace's, outside room gone, rail highlight moves.
    await t.tap(find.byKey(const ValueKey('space-!root:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('Root Space'), findsOneWidget);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsOneWidget);
    // Open room stays open (chat header) though filtered out of list.
    expect(find.text('Outside Room'), findsOneWidget);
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
    expect(find.text('Beta Room'), findsOneWidget);
    expect(find.text('Alpha Room'), findsNothing);
    expect(railSelected('space-!nested:matrix.org'), isTrue);

    // Home resets to all rooms; sending still disabled.
    await t.tap(find.byKey(const ValueKey('space-home')));
    await t.pump();
    await t.pump();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Outside Room'), findsWidgets);
    expect(find.text('Alpha Room'), findsOneWidget);
    expect(find.text('Beta Room'), findsOneWidget);
    expect(railSelected('space-home'), isTrue);
    expect(c.selectedSpaceId, isNull);
    final composer = t.widget<TextField>(find.byType(TextField).last);
    expect(composer.enabled, isFalse);
  });

  testWidgets('JuiceMC subspace: drill filter/title/highlight, '
      'back-to-parent, Home', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final c = MatrixClient(
      request: (method, uri, {json, form, auth = true}) async {
        expect(uri.path, contains('/hierarchy'));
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
    }) => {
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
    expect(find.text('Beta Room'), findsOneWidget);
    expect(railSelected('space-!parent:matrix.org'), isTrue);

    // Drill: title/filter/highlight move to JuiceMC.
    await t.tap(find.byKey(const ValueKey('subspace-!juice:matrix.org')));
    await t.pump();
    await t.pump();
    expect(find.text('JuiceMC'), findsOneWidget);
    expect(find.text('Beta Room'), findsOneWidget);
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
    expect(find.text('Beta Room'), findsOneWidget);
    expect(find.text('Outside Room'), findsWidgets);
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
}
