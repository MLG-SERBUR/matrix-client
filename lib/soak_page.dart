import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

// Media soak mode: large-account synthetic fixture (spikes/media-fixture).
// 500 rooms / 100k messages / ~34k media rows decoding real PNG
// thumbnails via Image.file at display width. Auto-scroll cycles rooms
// so memory growth/plateau can be sampled externally (process tree).
//
// Fixture folder resolution, first hit wins:
//   --soak=<dir> arg, $MATRIX_FIXTURE, <exe dir>/media-fixture,
//   <exe dir>, <cwd>/media-fixture, <cwd>
// A hit = folder containing manifest.json + thumbs/.

class SoakRoom {
  SoakRoom(this.id, this.name, this.members, this.messageCount, this.unread);
  final String id, name;
  final int members, messageCount, unread;
}

class SoakMessage {
  SoakMessage(this.type, this.sender, this.body, this.thumbnail, this.caption);
  final String type, sender;
  final String? body, thumbnail, caption;
}

class SoakData {
  SoakData(this.rooms, this.byRoom, this.fixtureDir);
  final List<SoakRoom> rooms; // sorted largest first
  final Map<String, List<SoakMessage>> byRoom;
  final String fixtureDir;
  int get messageTotal => byRoom.values.fold(0, (a, l) => a + l.length);
}

SoakData parseManifest((String, String) input) {
  final (jsonText, dir) = input;
  final m = jsonDecode(jsonText) as Map<String, dynamic>;
  final rooms = [
    for (final r in m['rooms'] as List)
      SoakRoom(r['room_id'] as String, r['name'] as String,
          r['members'] as int, r['message_count'] as int, r['unread'] as int),
  ]..sort((a, b) => b.messageCount.compareTo(a.messageCount));
  final byRoom = <String, List<SoakMessage>>{};
  for (final msg in m['messages'] as List) {
    final e = msg as Map<String, dynamic>;
    byRoom.putIfAbsent(e['room_id'] as String, () => []).add(SoakMessage(
          e['type'] as String,
          e['sender'] as String,
          e['body'] as String?,
          e['thumbnail'] as String?,
          e['caption'] as String?,
        ));
  }
  return SoakData(rooms, byRoom, dir);
}

String? findFixtureDir(String? argDir) {
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = [
    if (argDir != null) argDir,
    if (Platform.environment['MATRIX_FIXTURE'] != null)
      Platform.environment['MATRIX_FIXTURE']!,
    '$exeDir${Platform.pathSeparator}media-fixture',
    exeDir,
    '${Directory.current.path}${Platform.pathSeparator}media-fixture',
    Directory.current.path,
  ];
  for (final c in candidates) {
    if (File('$c${Platform.pathSeparator}manifest.json').existsSync()) return c;
  }
  return null;
}

Future<SoakData> loadFixture(String dir) async {
  final text = await File('$dir${Platform.pathSeparator}manifest.json')
      .readAsString();
  return compute(parseManifest, (text, dir));
}

class SoakPage extends StatefulWidget {
  const SoakPage({super.key, this.argDir, this.preloaded, this.autoStart = true});
  final String? argDir;
  final SoakData? preloaded; // tests
  final bool autoStart;
  @override
  State<SoakPage> createState() => _SoakPageState();
}

class _SoakPageState extends State<SoakPage> {
  SoakData? _data;
  String? _error;
  int _roomIndex = 0;
  bool _running = false;
  Timer? _timer;
  final _scroll = ScrollController();
  final _started = DateTime.now();
  int _roomsVisited = 0;

  @override
  void initState() {
    super.initState();
    if (widget.preloaded != null) {
      _data = widget.preloaded;
      if (widget.autoStart) _toggle(true);
    } else {
      _load();
    }
  }

  Future<void> _load() async {
    final dir = findFixtureDir(widget.argDir);
    if (dir == null) {
      setState(() => _error =
          'No fixture found. Put media-fixture folder (manifest.json + '
          'thumbs/) beside the exe, or pass --soak=<dir>.');
      return;
    }
    try {
      final data = await loadFixture(dir);
      if (!mounted) return;
      setState(() => _data = data);
      if (widget.autoStart) _toggle(true);
    } catch (e) {
      if (mounted) setState(() => _error = 'Fixture load failed: $e');
    }
  }

  void _toggle(bool run) {
    _timer?.cancel();
    setState(() => _running = run);
    if (run) {
      _timer = Timer.periodic(const Duration(seconds: 2), (_) => _step());
    }
  }

  void _step() {
    final data = _data;
    if (data == null || !_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 10) {
      setState(() {
        _roomIndex = (_roomIndex + 1) % data.rooms.length;
        _roomsVisited++;
      });
      _scroll.jumpTo(0);
    } else {
      _scroll.animateTo(
        (pos.pixels + pos.viewportDimension * 0.9)
            .clamp(0, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 1200),
        curve: Curves.linear,
      );
    }
    setState(() {}); // refresh status (elapsed/RSS)
  }

  @override
  void dispose() {
    _timer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Media soak'),
        actions: [
          IconButton(
            icon: Icon(_running ? Icons.pause : Icons.play_arrow),
            tooltip: _running ? 'Pause auto-scroll' : 'Start auto-scroll',
            onPressed: data == null ? null : () => _toggle(!_running),
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Padding(
              padding: const EdgeInsets.all(24), child: Text(_error!)))
          : data == null
              ? const Center(child: CircularProgressIndicator())
              : Column(children: [
                  _status(data),
                  Expanded(child: Row(children: [
                    SizedBox(width: 220, child: _roomList(data)),
                    const VerticalDivider(width: 1),
                    Expanded(child: _timeline(data)),
                  ])),
                ]),
    );
  }

  Widget _status(SoakData data) {
    final elapsed = DateTime.now().difference(_started);
    final rssMb = (ProcessInfo.currentRss / (1024 * 1024)).toStringAsFixed(0);
    final room = data.rooms[_roomIndex];
    return Container(
      width: double.infinity,
      color: Colors.blueGrey.shade900,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Text(
        '${data.rooms.length} rooms, ${data.messageTotal} msgs | '
        '${room.name} (${_roomIndex + 1}/${data.rooms.length}, '
        '${room.messageCount} msgs) | visited $_roomsVisited | '
        'elapsed ${elapsed.inMinutes}m${elapsed.inSeconds % 60}s | '
        'RSS ${rssMb}MB | ${_running ? 'auto-scroll ON' : 'paused'}',
      ),
    );
  }

  Widget _roomList(SoakData data) => ListView.builder(
        itemCount: data.rooms.length,
        itemBuilder: (context, i) {
          final r = data.rooms[i];
          return ListTile(
            dense: true,
            selected: i == _roomIndex,
            title: Text(r.name, overflow: TextOverflow.ellipsis),
            subtitle: Text('${r.messageCount} msgs, ${r.members} members'),
            trailing: r.unread > 0 ? Text('${r.unread}') : null,
            onTap: () => setState(() => _roomIndex = i),
          );
        },
      );

  Widget _timeline(SoakData data) {
    final msgs = data.byRoom[data.rooms[_roomIndex].id] ?? const [];
    return ListView.builder(
      controller: _scroll,
      itemCount: msgs.length,
      itemBuilder: (context, i) => _row(data, msgs[i]),
    );
  }

  Widget _row(SoakData data, SoakMessage m) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(m.sender, style: const TextStyle(fontWeight: FontWeight.bold)),
        if (m.thumbnail != null)
          Image.file(
            File('${data.fixtureDir}${Platform.pathSeparator}'
                '${m.thumbnail!.replaceAll('/', Platform.pathSeparator)}'),
            width: 400,
            cacheWidth: 400, // decode at display size, not original
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Text('[thumbnail missing]'),
          ),
        if ((m.caption ?? m.body) != null) Text(m.caption ?? m.body!),
        if (m.type == 'video' || m.type == 'file')
          Text('[${m.type}]', style: const TextStyle(color: Colors.grey)),
      ]),
    );
  }
}
