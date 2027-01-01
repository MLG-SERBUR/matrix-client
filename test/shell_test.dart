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

  testWidgets('call panel volume sliders', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
        MaterialApp(home: ShellPage(client: fakeClient(), onLogout: () {})));
    await t.pump();
    await t.tap(find.byTooltip('Call'));
    await t.pumpAndSettle();
    expect(find.byType(Slider), findsNWidgets(4));
  });
}
