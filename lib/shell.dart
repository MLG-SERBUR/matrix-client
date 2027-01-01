import 'dart:async';

import 'package:flutter/material.dart';

import 'loopback_page.dart';
import 'matrix.dart';
import 'smooth_scroll.dart';
import 'soak_page.dart';

// Element X-inspired shell over real sliding-sync data. Read-only:
// sending disabled as a testing precaution (composer inert).
class ShellPage extends StatefulWidget {
  const ShellPage({super.key, required this.client, required this.onLogout});
  final MatrixClient client;
  final VoidCallback onLogout;
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _tab = 0;
  String _query = '';
  String? _roomId;
  String? _highlightEventId;
  final _volumes = <double>[1, .7, 1.4, .3];
  final _timelines = <String, SmoothScrollController>{};
  final _eventKeys = <String, GlobalKey>{};
  StreamSubscription<void>? _sub;
  bool _showBottomButton = false;

  MatrixClient get c => widget.client;
  MxRoom? get _room => _roomId == null ? null : c.rooms[_roomId];
  SmoothScrollController get _timeline =>
      _timelines.putIfAbsent(_roomId ?? '', SmoothScrollController.new);

  @override
  void initState() {
    super.initState();
    _sub = c.changes.stream.listen((_) {
      if (!mounted) return;
      if (_roomId == null && c.roomList.isNotEmpty) {
        _select(c.roomList.first.id, jumpBottom: true);
      }
      setState(() {});
    });
    if (c.roomList.isNotEmpty) { _roomId = c.roomList.first.id; c.selectedRoomId = _roomId; }
    if (c.autoSync) c.startSync();
  }

  @override
  void dispose() {
    _sub?.cancel();
    for (final t in _timelines.values) {
      t.dispose();
    }
    super.dispose();
  }

  void _select(String roomId, {String? eventId, bool jumpBottom = false}) {
    setState(() {
      _roomId = roomId;
      _tab = 0;
      _highlightEventId = eventId;
    });
    c.selectedRoomId = roomId;
    if (c.autoSync) c.syncOnce().catchError((_) {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (eventId != null) {
        _jumpToEvent(eventId);
      } else if (jumpBottom) {
        _jumpBottom(animate: false);
      }
    });
  }

  void _jumpToEvent(String eventId) {
    final ctx = _eventKeys[eventId]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx,
          alignment: 0.3, duration: const Duration(milliseconds: 350));
      return;
    }
    // Not built yet (virtualized): estimate by index fraction, then retry.
    final room = _room;
    if (room == null || !_timeline.hasClients) return;
    final i = room.events.indexWhere((e) => e.id == eventId);
    if (i < 0) return;
    final max = _timeline.position.maxScrollExtent;
    _timeline.jumpTo(max * i / room.events.length);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx2 = _eventKeys[eventId]?.currentContext;
      if (ctx2 != null) {
        Scrollable.ensureVisible(ctx2, alignment: 0.3);
      }
    });
  }

  void _jumpBottom({bool animate = true}) {
    if (!_timeline.hasClients) return;
    final max = _timeline.position.maxScrollExtent;
    if (animate) {
      _timeline.animateTo(max,
          duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    } else {
      _timeline.jumpTo(max);
    }
  }

  void _jumpUnread() {
    final room = _room;
    if (room == null || room.events.isEmpty) return;
    final unread = room.notificationCount;
    final i = unread > 0
        ? (room.events.length - unread).clamp(0, room.events.length - 1)
        : room.events.length - 1;
    _highlightEventId = room.events[i].id;
    _jumpToEvent(room.events[i].id);
    setState(() {});
  }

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
          Tooltip(
            message: 'Home',
            child: CircleAvatar(
                radius: 22,
                backgroundColor: Colors.teal,
                child: const Icon(Icons.home)),
          ),
          for (final s in c.spaces.take(8))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Tooltip(
                message: s.displayName,
                child: CircleAvatar(
                    radius: 22,
                    backgroundColor: const Color(0xFF2A2F36),
                    child: Text(s.displayName.characters.first)),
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

  Widget _avatar(MxRoom r) {
    final url = c.thumbnailUrl(r.avatarMxc, width: 96, height: 96);
    return CircleAvatar(
      backgroundImage:
          url == null ? null : NetworkImage(url, headers: c.authHeaders),
      child: url == null ? Text(r.displayName.characters.first) : null,
    );
  }

  Widget _roomList() {
    final rooms = c.roomList
        .where((r) =>
            r.displayName.toLowerCase().contains(_query.toLowerCase()))
        .toList();
    return Material(
      color: const Color(0xFF1B1F26),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(children: [
            Row(children: [
              const Text('Home',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              const Spacer(),
              if (c.lastError != null)
                Tooltip(
                    message: c.lastError!,
                    child: const Icon(Icons.cloud_off, color: Colors.orange)),
            ]),
            TextField(
              onChanged: (v) => setState(() => _query = v),
              decoration: const InputDecoration(
                hintText: 'Search rooms and messages',
                prefixIcon: Icon(Icons.search),
                filled: true,
                border: OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.all(Radius.circular(10))),
              ),
            ),
          ]),
        ),
        if (_query.isNotEmpty) Expanded(child: _searchResults()),
        if (_query.isEmpty)
          Expanded(
            child: rooms.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : ListView.builder(
                    itemCount: rooms.length,
                    itemBuilder: (_, i) {
                      final r = rooms[i];
                      return ListTile(
                        selected: r.id == _roomId,
                        leading: _avatar(r),
                        title: Text(r.displayName,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(r.preview,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: r.notificationCount == 0
                            ? null
                            : Badge(
                                backgroundColor: r.highlightCount > 0
                                    ? Colors.red
                                    : null,
                                label: Text('${r.notificationCount}')),
                        onTap: () => _select(r.id, jumpBottom: true),
                      );
                    },
                  ),
          ),
      ]),
    );
  }

  Widget _searchResults() {
    final q = _query.toLowerCase();
    final hits = <(MxRoom, MxEvent)>[];
    for (final r in c.roomList) {
      for (final e in r.events) {
        if (e.body.toLowerCase().contains(q)) hits.add((r, e));
        if (hits.length >= 100) break;
      }
    }
    if (hits.isEmpty) {
      return const Center(child: Text('No loaded messages match'));
    }
    return ListView.builder(
      itemCount: hits.length,
      itemBuilder: (_, i) {
        final (r, e) = hits[i];
        return ListTile(
          title: Text(r.displayName,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle:
              Text(e.body, maxLines: 2, overflow: TextOverflow.ellipsis),
          onTap: () => _select(r.id, eventId: e.id),
        );
      },
    );
  }

  Widget _chat() {
    final room = _room;
    if (room == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final unreadStart = room.notificationCount > 0
        ? room.events.length - room.notificationCount
        : -1;
    return Column(children: [
      AppBar(
        title: Row(children: [
          _avatar(room),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(room.displayName, overflow: TextOverflow.ellipsis),
                  Text(room.encrypted ? 'Encrypted' : (room.topic ?? ''),
                      style: const TextStyle(fontSize: 12),
                      overflow: TextOverflow.ellipsis),
                ]),
          ),
        ]),
        actions: [
          IconButton(
              icon: const Icon(Icons.call),
              onPressed: () => setState(() => _tab = 2)),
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
        child: Stack(children: [
          NotificationListener<ScrollNotification>(
            onNotification: (n) {
              final show =
                  n.metrics.maxScrollExtent - n.metrics.pixels > 600;
              if (show != _showBottomButton) {
                setState(() => _showBottomButton = show);
              }
              return false;
            },
            child: SmoothTimeline(
              controller: _timeline,
              child: ListView.builder(
                controller: _timeline,
                key: ValueKey('timeline-${room.id}'),
                padding: const EdgeInsets.all(16),
                itemCount: room.events.length + 1,
                itemBuilder: (_, i) {
                  if (i == 0) {
                    return Center(
                      child: TextButton(
                        onPressed: () => c.loadOlder(room),
                        child: const Text('Load older messages'),
                      ),
                    );
                  }
                  final e = room.events[i - 1];
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (i - 1 == unreadStart)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 8),
                            child: Row(children: [
                              Expanded(child: Divider(color: Colors.red)),
                              Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 8),
                                  child: Text('Unread',
                                      style: TextStyle(color: Colors.red))),
                              Expanded(child: Divider(color: Colors.red)),
                            ]),
                          ),
                        Container(
                          key: _eventKeys.putIfAbsent(e.id, GlobalKey.new),
                          color: e.id == _highlightEventId
                              ? Colors.teal.withValues(alpha: .25)
                              : null,
                          child: _event(room, e),
                        ),
                      ]);
                },
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: 16,
            child: Column(children: [
              if (room.notificationCount > 0)
                FloatingActionButton.small(
                  heroTag: 'unread',
                  tooltip: 'Jump to unread',
                  onPressed: _jumpUnread,
                  child: Badge(
                      label: Text('${room.notificationCount}'),
                      child: const Icon(Icons.mark_chat_unread)),
                ),
              if (_showBottomButton) ...[
                const SizedBox(height: 8),
                FloatingActionButton.small(
                  heroTag: 'bottom',
                  tooltip: 'Scroll to bottom',
                  onPressed: () => _jumpBottom(),
                  child: const Icon(Icons.arrow_downward),
                ),
              ],
            ]),
          ),
        ]),
      ),
      const Padding(
        padding: EdgeInsets.all(10),
        child: TextField(
          enabled: false,
          decoration: InputDecoration(
            hintText: 'Sending disabled (read-only test)',
            prefixIcon: Icon(Icons.lock),
            filled: true,
            border: OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.all(Radius.circular(22))),
          ),
        ),
      ),
    ]);
  }

  Widget _event(MxRoom room, MxEvent e) {
    final who = e.sender.startsWith('@')
        ? e.sender.substring(1).split(':').first
        : e.sender;
    final time = DateTime.fromMillisecondsSinceEpoch(e.ts);
    final hhmm =
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    String body;
    if (e.type == 'm.room.encrypted') {
      body = '🔒 Encrypted message (decryption not yet supported)';
    } else if (e.type == 'm.room.message') {
      body = e.body;
    } else if (e.type == 'm.reaction') {
      return const SizedBox.shrink();
    } else {
      body = e.type;
    }
    final thumb = e.isMedia ? c.thumbnailUrl(e.mxc) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        CircleAvatar(child: Text(who.characters.first)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('$who  $hhmm',
                style: const TextStyle(fontWeight: FontWeight.w700)),
            if (thumb != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.network(thumb,
                      headers: c.authHeaders,
                      width: 420,
                      fit: BoxFit.cover,
                      cacheWidth: 840,
                      errorBuilder: (_, __, ___) =>
                          const Icon(Icons.broken_image, size: 48)),
                ),
              ),
            if (body.isNotEmpty) SelectableText(body),
          ]),
        ),
      ]),
    );
  }

  Widget _inbox() {
    final userId = c.session?.userId ?? '';
    final hits = <(MxRoom, MxEvent)>[];
    for (final r in c.roomList) {
      for (final e in r.events) {
        if (e.sender != userId && e.mentions(userId)) hits.add((r, e));
      }
    }
    hits.sort((a, b) => b.$2.ts.compareTo(a.$2.ts));
    return Scaffold(
      appBar: AppBar(title: const Text('Inbox')),
      body: hits.isEmpty
          ? const Center(child: Text('No mentions in loaded messages'))
          : ListView.builder(
              itemCount: hits.length,
              itemBuilder: (_, i) {
                final (r, e) = hits[i];
                return ListTile(
                  leading: _avatar(r),
                  title: Text('${r.displayName} — mentioned you'),
                  subtitle: Text(e.body,
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                  onTap: () => _select(r.id, eventId: e.id),
                );
              },
            ),
    );
  }

  Widget _call() {
    const names = ['Mina (camera)', 'Jon (screen)', 'Ana (camera)', 'Kai'];
    return Scaffold(
      appBar: AppBar(title: Text('Call — ${_room?.displayName ?? ''} (mock)')),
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
      ]),
    );
  }

  Widget _settings() => Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: ListView(children: [
          ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(c.session?.userId ?? ''),
              subtitle: Text(c.session?.baseUrl ?? '')),
          ListTile(
              leading: const Icon(Icons.lock),
              title: const Text('Read-only test mode'),
              subtitle: const Text('Sending disabled')),
          ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('Log out'),
              onTap: () async {
                await c.logout();
                widget.onLogout();
              }),
        ]),
      );
}
