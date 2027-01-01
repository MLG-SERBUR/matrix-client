import 'package:eleflant/matrix.dart';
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
