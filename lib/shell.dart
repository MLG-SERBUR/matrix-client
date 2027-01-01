import 'package:flutter/material.dart';

import 'loopback_page.dart';
import 'smooth_scroll.dart';
import 'soak_page.dart';

// Element X-inspired shell (layout patterns only, no copied assets/code).
// Mock data; login/sync/calls wiring are later slices.
class _Room {
  const _Room(this.name, this.preview, this.unread, this.space, this.color);
  final String name, preview, space;
  final int unread;
  final Color color;
}

const _spaces = ['Home', 'Dev', 'Friends', 'Matrix'];
const _rooms = [
  _Room('General', 'Mina: shipped the fix', 12, 'Dev', Colors.teal),
  _Room('Design', 'Jon: new mock attached', 3, 'Dev', Colors.indigo),
  _Room('Weekend plans', 'Ana: trail at 9?', 0, 'Friends', Colors.orange),
  _Room('Announcements', 'Release notes posted', 1, 'Matrix', Colors.green),
  _Room('Random', '2500 messages, photo dump', 47, 'Friends', Colors.purple),
  _Room('Support', 'Kai: thanks, resolved', 0, 'Matrix', Colors.blueGrey),
];

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _space = 0;
  int _room = 0;
  int _tab = 0; // 0 chat, 1 inbox, 2 call, 3 settings
  String _query = '';
  final _composer = TextEditingController();
  final _sent = <int, List<String>>{};
  final _volumes = <double>[1, .7, 1.4, .3];
  bool _reply = false;
  final _timelines = <int, SmoothScrollController>{};
  SmoothScrollController get _timeline =>
      _timelines.putIfAbsent(_room, SmoothScrollController.new);

  @override
  void dispose() {
    for (final c in _timelines.values) {
      c.dispose();
    }
    _composer.dispose();
    super.dispose();
  }

  List<_Room> get _visible => _rooms
      .where((r) =>
          (_space == 0 || r.space == _spaces[_space]) &&
          r.name.toLowerCase().contains(_query.toLowerCase()))
      .toList();

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width > 760;
    final main = switch (_tab) {
      1 => _inbox(),
      2 => _call(),
      3 => _settings(),
      _ => _chat(),
    };
    return Scaffold(
      body: Row(children: [
        _rail(),
        if (wide) SizedBox(width: 300, child: _roomList()),
        Expanded(child: main),
      ]),
      bottomNavigationBar: wide
          ? null
          : NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: (i) => setState(() => _tab = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.chat), label: 'Chats'),
                NavigationDestination(icon: Icon(Icons.inbox), label: 'Inbox'),
                NavigationDestination(icon: Icon(Icons.call), label: 'Call'),
                NavigationDestination(
                    icon: Icon(Icons.settings), label: 'Settings'),
              ],
            ),
    );
  }

  Widget _rail() => Container(
        width: 68,
        color: const Color(0xFF15181D),
        child: Column(children: [
          const SizedBox(height: 14),
          for (var i = 0; i < _spaces.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Tooltip(
                message: _spaces[i],
                child: InkWell(
                  onTap: () => setState(() {
                    _space = i;
                    _tab = 0;
                  }),
                  child: CircleAvatar(
                    radius: 22,
                    backgroundColor:
                        i == _space ? Colors.teal : const Color(0xFF2A2F36),
                    child: Text(_spaces[i][0]),
                  ),
                ),
              ),
            ),
          const Spacer(),
          IconButton(
              icon: const Icon(Icons.inbox),
              tooltip: 'Inbox',
              onPressed: () => setState(() => _tab = 1)),
          IconButton(
              icon: const Icon(Icons.call),
              tooltip: 'Call',
              onPressed: () => setState(() => _tab = 2)),
          IconButton(
              icon: const Icon(Icons.settings),
              tooltip: 'Settings',
              onPressed: () => setState(() => _tab = 3)),
          const SizedBox(height: 12),
        ]),
      );

  Widget _roomList() => Material(
        color: const Color(0xFF1B1F26),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(children: [
              Row(children: [
                Text(_spaces[_space],
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w700)),
                const Spacer(),
                IconButton(
                    icon: const Icon(Icons.edit_square),
                    onPressed: () {}),
              ]),
              TextField(
                onChanged: (v) => setState(() => _query = v),
                decoration: const InputDecoration(
                  hintText: 'Search rooms',
                  prefixIcon: Icon(Icons.search),
                  filled: true,
                  border: OutlineInputBorder(
                      borderSide: BorderSide.none,
                      borderRadius: BorderRadius.all(Radius.circular(10))),
                ),
              ),
            ]),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _visible.length,
              itemBuilder: (_, i) {
                final r = _visible[i];
                return ListTile(
                  selected: _rooms.indexOf(r) == _room,
                  leading: CircleAvatar(
                      backgroundColor: r.color, child: Text(r.name[0])),
                  title: Text(r.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(r.preview,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: r.unread == 0
                      ? const Text('12:04')
                      : Badge(label: Text('${r.unread}')),
                  onTap: () => setState(() {
                    _room = _rooms.indexOf(r);
                    _tab = 0;
                  }),
                );
              },
            ),
          ),
        ]),
      );

  Widget _chat() {
    final room = _rooms[_room];
    return Column(children: [
      AppBar(
        title: Row(children: [
          CircleAvatar(backgroundColor: room.color, child: Text(room.name[0])),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(room.name),
            const Text('128 members', style: TextStyle(fontSize: 12)),
          ]),
        ]),
        actions: [
          IconButton(
              icon: const Icon(Icons.call),
              onPressed: () => setState(() => _tab = 2)),
          IconButton(icon: const Icon(Icons.search), onPressed: _search),
          IconButton(
              icon: const Icon(Icons.photo_library),
              tooltip: 'Media soak',
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const SoakPage()))),
          IconButton(
              icon: const Icon(Icons.volume_up),
              tooltip: 'Volume loopback',
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const LoopbackPage()))),
        ],
      ),
      Expanded(
        child: SmoothTimeline(
          controller: _timeline,
          child: ListView.builder(
          controller: _timeline,
          key: ValueKey('timeline-${room.name}'),
          padding: const EdgeInsets.all(16),
          itemCount: _messageCount(room) + (_sent[_room]?.length ?? 0),
          itemBuilder: (_, i) {
            final sent = _sent[_room] ?? const <String>[];
            if (i >= _messageCount(room)) {
              return _msg('You', sent[i - _messageCount(room)], 'now');
            }
            return _roomMessage(room, i);
          },
          ),
        ),
      ),
      if (_reply)
        ListTile(
          dense: true,
          leading: const Icon(Icons.reply),
          title: const Text('Replying to Mina'),
          trailing: IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => setState(() => _reply = false)),
        ),
      Padding(
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          IconButton(icon: const Icon(Icons.add_circle), onPressed: () {}),
          Expanded(
            child: TextField(
              controller: _composer,
              decoration: InputDecoration(
                hintText: 'Message ${room.name}',
                filled: true,
                border: OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.circular(22)),
              ),
              onSubmitted: (_) => _send(),
            ),
          ),
          IconButton(icon: const Icon(Icons.emoji_emotions), onPressed: () {}),
          IconButton(
              icon: const Icon(Icons.send),
              onPressed: _send),
        ]),
      ),
    ]);
  }


  int _messageCount(_Room room) => room.name == 'Random' ? 2500 : 120;

  Widget _roomMessage(_Room room, int i) {
    if (i == 0) {
      return _msg('Mina', '${room.name} timeline starts here.', '09:41');
    }
    if (i == 1) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _replyQuote('Jon', '${room.name}: latest update',
            'Reply with image + caption in one message:', '09:43'),
        _media(caption: '${room.name} caption travels with the image.'),
      ]);
    }
    if (i % 5 == 4) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _msg('Ana', '${room.name} media post ${i + 1}', '10:${(i % 60).toString().padLeft(2, '0')}',
            reactions: i % 20 == 4 ? '👍 4   ❤️ 2   🎉 1' : null),
        _media(caption: '${room.name} photo ${i + 1} caption'),
      ]);
    }
    const people = ['Mina', 'Jon', 'Ana', 'Kai', 'Rin', 'Theo'];
    return _msg(people[i % people.length],
        '${room.name} message ${i + 1}: scroll, sync, replies and media stay in this room.',
        '${9 + i ~/ 60}:${(i % 60).toString().padLeft(2, '0')}');
  }

  void _send() {
    final t = _composer.text.trim();
    if (t.isEmpty) return;
    setState(() {
      (_sent[_room] ??= []).add(t);
      _composer.clear();
      _reply = false;
    });
  }

  Widget _msg(String who, String body, String time, {String? reactions}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          CircleAvatar(child: Text(who[0])),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$who  $time',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  Text(body),
                  if (reactions != null)
                    Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Chip(label: Text(reactions))),
                ]),
          ),
          IconButton(
              icon: const Icon(Icons.reply, size: 18),
              onPressed: () => setState(() => _reply = true)),
        ]),
      );

  Widget _replyQuote(String who, String quote, String body, String time) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          CircleAvatar(child: Text(who[0])),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$who  $time',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                        border: const Border(
                            left: BorderSide(color: Colors.teal, width: 3)),
                        color: const Color(0xFF22272F)),
                    child: Text(quote),
                  ),
                  Text(body),
                ]),
          ),
        ]),
      );

  Widget _media({String caption = 'Caption travels with the image, mentions included.'}) => Padding(
        padding: const EdgeInsets.only(left: 50, bottom: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 420,
              height: 230,
              decoration: const BoxDecoration(
                  gradient: LinearGradient(
                      colors: [Colors.teal, Colors.indigo, Colors.orange])),
              child: const Center(
                  child: Icon(Icons.image, size: 64, color: Colors.white70)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(caption),
          ),
        ]),
      );

  Widget _inbox() => Scaffold(
        appBar: AppBar(title: const Text('Inbox')),
        body: ListView(children: [
          for (final (who, what, room) in [
            ('Mina', 'mentioned you', 'General'),
            ('Ana', 'replied to you', 'Weekend plans'),
            ('Kai', 'invited you to a call', 'Support'),
          ])
            ListTile(
              leading: CircleAvatar(child: Text(who[0])),
              title: Text('$who $what'),
              subtitle: Text(room),
              trailing: const Badge(label: Text('1')),
              onTap: () => setState(() => _tab = 0),
            ),
        ]),
      );

  Widget _call() {
    const names = ['Mina (camera)', 'Jon (screen)', 'Ana (camera)', 'Kai'];
    return Scaffold(
      appBar: AppBar(title: const Text('Call — General')),
      body: Column(children: [
        Expanded(
          child: GridView.count(
            crossAxisCount: 2,
            padding: const EdgeInsets.all(12),
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            children: [
              for (var i = 0; i < names.length; i++)
                Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    gradient: LinearGradient(colors: [
                      Colors.primaries[i * 3 % Colors.primaries.length],
                      Colors.black87
                    ]),
                  ),
                  child: Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Text(names[i]),
                        Row(children: [
                          const Icon(Icons.volume_up, size: 18),
                          Expanded(
                            child: Slider(
                              value: _volumes[i],
                              max: 2,
                              divisions: 40,
                              label: '${(_volumes[i] * 100).round()}%',
                              onChanged: (v) =>
                                  setState(() => _volumes[i] = v),
                            ),
                          ),
                          Text('${(_volumes[i] * 100).round()}%'),
                        ]),
                      ]),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(14),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            IconButton.filled(icon: const Icon(Icons.mic), onPressed: () {}),
            const SizedBox(width: 12),
            IconButton.filled(
                icon: const Icon(Icons.videocam), onPressed: () {}),
            const SizedBox(width: 12),
            IconButton.filled(
                icon: const Icon(Icons.screen_share), onPressed: () {}),
            const SizedBox(width: 12),
            IconButton.filled(
                style: IconButton.styleFrom(backgroundColor: Colors.red),
                icon: const Icon(Icons.call_end),
                onPressed: () => setState(() => _tab = 0)),
          ]),
        ),
      ]),
    );
  }

  Widget _settings() => Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: ListView(children: [
          const ListTile(
              leading: CircleAvatar(child: Text('Y')),
              title: Text('You'),
              subtitle: Text('@you:example.org')),
          for (final (icon, title, sub) in [
            (Icons.notifications, 'Notifications', 'Mentions and replies'),
            (Icons.lock, 'Encryption', 'Key backup and verification'),
            (Icons.palette, 'Appearance', 'Dark, compact timeline'),
            (Icons.call, 'Calls', 'Devices, echo cancellation'),
            (Icons.storage, 'Storage', 'Media cache limits'),
          ])
            ListTile(
                leading: Icon(icon),
                title: Text(title),
                subtitle: Text(sub),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {}),
        ]),
      );

  void _search() => showSearch(
        context: context,
        delegate: _RoomSearch(_rooms, (r) {
          setState(() {
            _room = _rooms.indexOf(r);
            _tab = 0;
          });
        }),
      );
}

class _RoomSearch extends SearchDelegate<void> {
  _RoomSearch(this.rooms, this.pick);
  final List<_Room> rooms;
  final void Function(_Room) pick;
  @override
  List<Widget> buildActions(BuildContext context) => [
        IconButton(icon: const Icon(Icons.clear), onPressed: () => query = '')
      ];
  @override
  Widget buildLeading(BuildContext context) => IconButton(
      icon: const Icon(Icons.arrow_back),
      onPressed: () => close(context, null));
  @override
  Widget buildResults(BuildContext context) => buildSuggestions(context);
  @override
  Widget buildSuggestions(BuildContext context) {
    final hits = rooms
        .where((r) => r.name.toLowerCase().contains(query.toLowerCase()))
        .toList();
    return ListView.builder(
      itemCount: hits.length,
      itemBuilder: (_, i) => ListTile(
        title: Text(hits[i].name),
        subtitle: Text(hits[i].preview),
        onTap: () {
          pick(hits[i]);
          close(context, null);
        },
      ),
    );
  }
}
