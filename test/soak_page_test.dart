import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:eleflant/soak_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parseManifest groups by room, sorts largest first', () {
    final json = jsonEncode({
      'rooms': [
        {'room_id': '!a:x', 'name': 'A', 'members': 2, 'message_count': 1, 'unread': 0},
        {'room_id': '!b:x', 'name': 'B', 'members': 9, 'message_count': 2, 'unread': 3},
      ],
      'messages': [
        {'type': 'text', 'body': 'hi', 'room_id': '!a:x', 'sender': '@u:x'},
        {'type': 'image', 'thumbnail': 'thumbs/t.png', 'caption': 'cap',
         'room_id': '!b:x', 'sender': '@u:x'},
        {'type': 'text', 'body': 'yo', 'room_id': '!b:x', 'sender': '@u:x'},
      ],
    });
    final data = parseManifest((json, '/fixture'));
    expect(data.rooms.first.name, 'B');
    expect(data.messageTotal, 3);
    expect(data.byRoom['!b:x']!.first.thumbnail, 'thumbs/t.png');
  });

  testWidgets('soak page renders room list + status', (tester) async {
    final data = SoakData(
      [SoakRoom('!a:x', 'Room A', 5, 1, 2)],
      {
        '!a:x': [SoakMessage('text', '@u:x', 'hello soak', null, null)],
      },
      '/fixture',
    );
    await tester.pumpWidget(MaterialApp(
      home: SoakPage(preloaded: data, autoStart: false),
    ));
    expect(find.text('Room A'), findsWidgets);
    expect(find.text('hello soak'), findsOneWidget);
    expect(find.textContaining('1 rooms, 1 msgs'), findsOneWidget);
  });
}
