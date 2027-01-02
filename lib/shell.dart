import 'dart:async';
import 'dart:typed_data';

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import 'matrix.dart';
import 'smooth_scroll.dart';

// Element X-inspired shell over real sliding-sync data.
// Sending disabled for now (composer inert).

/// Inbox filter, Cinny-style: unified all notifications, highlights
/// only (only=highlight server-side), or just the current room
/// (filtered locally from the unified list).
enum InboxFilter { all, highlights, room }

/// One inbox mode's server pages (All or Highlights).
class _InboxCache {
  List<MxNotification> items = [];
  String? nextToken;
  bool loaded = false;
}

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

  /// Null = Home (all rooms); otherwise the selected space id.
  String? _spaceId;

  /// Spaces drilled through to reach [_spaceId] (null entry =
  /// Home), for back-to-parent. Rail/Home picks reset it; back
  /// falls back to the hierarchy parent when it is empty.
  List<String?> _spaceStack = [];

  /// Narrow layout: room list takes the main pane after picking a
  /// space/Home in the rail, until a room is picked.
  bool _showRoomList = false;
  String? _highlightEventId;
  final _timelines = <String, SmoothScrollController>{};
  final _eventKeys = <String, GlobalKey>{};
  StreamSubscription<void>? _sub;
  bool _showBottomButton = false;
  bool _pinnedBottom = true;
  final _searchController = TextEditingController();
  // Transient status line (jumped/space/load older/...), shown
  // under the room header like Elephano's Status text.
  String? _status;
  bool _loadingOlder = false;
  bool _searching = false;
  // Inbox: unified server notifications (GET /notifications, no
  // only= param for All) merged with loaded mentions/replies.
  // All and Highlights keep separate pages/tokens (Elephano
  // parity): switching back is instant, no refetch, no mixing.
  final _inboxCaches = <bool, _InboxCache>{};
  _InboxCache _cacheFor(bool onlyHighlight) =>
      _inboxCaches.putIfAbsent(onlyHighlight, _InboxCache.new);
  _InboxCache get _inboxCache => _cacheFor(_onlyHighlight);
  List<MxNotification> get _serverNotifs => _inboxCache.items;
  String? get _notifNextToken => _inboxCache.nextToken;
  InboxFilter _inboxFilter = InboxFilter.all;
  final _notifLoadingModes = <bool>{};
  bool get _notifLoading => _notifLoadingModes.contains(_onlyHighlight);
  String? _notifError;
  DateTime? _notifFetchedAt;
  Timer? _highlightTimer;
  // Where a pins-panel jump came from, for back-navigation to the
  // previous timeline position. Null = no pin jump to return from.
  ({String roomId, double offset, bool wasBottom})? _pinReturn;
  String? _jumpError;
  // Server search results for the room-list search box; null = use
  // loaded-timeline fallback.
  List<(String, MxEvent)>? _searchHits;
  int _searchSeq = 0;
  Timer? _searchDebounce;

  bool get _onlyHighlight => _inboxFilter == InboxFilter.highlights;

  MatrixClient get c => widget.client;
  MxRoom? get _room => _roomId == null ? null : c.rooms[_roomId];
  MxRoom? get _space => _spaceId == null ? null : c.rooms[_spaceId];
  List<MxRoom> get _visibleRooms => c.roomsForSpace(_spaceId);
  SmoothScrollController get _timeline =>
      _timelines.putIfAbsent(_roomId ?? '', SmoothScrollController.new);

  @override
  void initState() {
    super.initState();
    _sub = c.changes.stream.listen((_) {
      if (!mounted) return;
      if (_roomId == null && _visibleRooms.isNotEmpty) {
        _select(_visibleRooms.first.id, jumpBottom: true);
      }
      // Inbox open: silently refresh server notifications on sync,
      // at most every 7s (Cinny's inbox refresh cadence).
      if (_tab == 1 &&
          (_notifFetchedAt == null ||
              DateTime.now().difference(_notifFetchedAt!) >=
                  const Duration(seconds: 7))) {
        _refreshNotifications();
      }
      // A fresh sync replaces the status line, except outcomes
      // the user just caused (jumped/space/errors) — Elephano
      // keeps those until the next action.
      if (_status != null &&
          !_status!.startsWith('jumped') &&
          !_status!.startsWith('space:') &&
          !_status!.contains('failed')) {
        _status = null;
      }
      setState(() {});
      if (_pinnedBottom) {
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _jumpBottom(animate: false));
      }
    });
    if (_visibleRooms.isNotEmpty) {
      _roomId = _visibleRooms.first.id;
      c.selectedRoomId = _roomId;
    }
    if (c.autoSync) c.startSync();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _highlightTimer?.cancel();
    _searchDebounce?.cancel();
    _searchController.dispose();
    for (final t in _timelines.values) {
      t.dispose();
    }
    super.dispose();
  }

  void _select(String roomId, {String? eventId, bool jumpBottom = false}) {
    _pinnedBottom = jumpBottom;
    _pinReturn = null;
    _jumpError = null;
    setState(() {
      _roomId = roomId;
      _tab = 0;
      _showRoomList = false;
      _highlightEventId = eventId;
    });
    c.selectedRoomId = roomId;
    _highlightTimer?.cancel();
    if (eventId != null) {
      // Highlight is a landing marker, not a permanent tint.
      _highlightTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && _highlightEventId == eventId) {
          setState(() => _highlightEventId = null);
        }
      });
    }
    if (c.autoSync) c.syncOnce().catchError((_) {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (eventId != null) {
        _jumpToEvent(eventId);
      } else if (jumpBottom) {
        _jumpBottom(animate: false);
      }
    });
  }

  /// Pick a space (null = Home, all rooms). The room list filters
  /// to the space's rooms including nested subspaces. When the
  /// open room is not in the space its first room opens instead;
  /// an empty space leaves no room open (Elephano parity).
  /// [stack] is the back-to-parent trail; rail/Home picks pass
  /// none and reset it.
  void _selectSpace(String? spaceId, {List<String?> stack = const []}) {
    final narrow = MediaQuery.sizeOf(context).width <= 760;
    setState(() {
      _spaceId = spaceId;
      _spaceStack = stack;
      _tab = 0;
      _query = '';
      _searchHits = null;
      _searchDebounce?.cancel();
      _searchController.clear();
      _showRoomList = narrow;
      _status = spaceId == null ? null : 'space: ${_space?.displayName ?? ''}';
    });
    c.selectedSpaceId = spaceId;
    final visible = _visibleRooms;
    if (_roomId == null || !visible.any((r) => r.id == _roomId)) {
      if (visible.isNotEmpty) {
        _select(visible.first.id, jumpBottom: true);
        if (narrow) setState(() => _showRoomList = true);
      } else if (_roomId != null) {
        setState(() => _roomId = null);
        c.selectedRoomId = null;
      }
    }
    if (!c.autoSync) return;
    // Selected-space subscription (m.space.child state) right away,
    // plus /hierarchy for children outside the sync window.
    c.syncOnce().catchError((_) {});
    if (spaceId != null) {
      c.loadSpaceHierarchy(spaceId).then((_) {
        if (!mounted || _spaceId != spaceId) return;
        // Hierarchy may have delivered the space's first room.
        if (_roomId == null && _visibleRooms.isNotEmpty) {
          _select(_visibleRooms.first.id, jumpBottom: true);
          if (narrow) setState(() => _showRoomList = true);
        }
        setState(() => _status =
            'space: ${_space?.displayName ?? ''} · ${_visibleRooms.length} rooms');
      }).catchError((Object e) {
        if (mounted && _spaceId == spaceId) {
          setState(() => _status = 'space load failed: $e');
        }
      });
    }
  }

  /// Drill into a subspace row: filter/title/rail highlight move
  /// to the subspace, current space goes on the back trail.
  void _drillSpace(String spaceId) =>
      _selectSpace(spaceId, stack: [..._spaceStack, _spaceId]);

  /// Back to the space we drilled from, else the hierarchy parent
  /// (subspace picked from the rail), else Home.
  void _backToParent() {
    if (_spaceStack.isNotEmpty) {
      _selectSpace(_spaceStack.last,
          stack: _spaceStack.sublist(0, _spaceStack.length - 1));
    } else {
      _selectSpace(_spaceId == null ? null : c.parentSpaceOf(_spaceId!)?.id);
    }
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
    _pinnedBottom = true;
    if (!_timeline.hasClients) return;
    final max = _timeline.position.maxScrollExtent;
    if (animate) {
      _timeline.animateTo(max,
          duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    } else {
      _timeline.jumpTo(max);
    }
  }

  void _openInbox() {
    setState(() => _tab = 1);
    _refreshNotifications();
  }

  /// First page (limit 24), replacing what we have. Silent when the
  /// inbox already shows entries: no spinner over existing data.
  Future<void> _refreshNotifications({bool reset = false}) async {
    final mode = _onlyHighlight;
    if (_notifLoadingModes.contains(mode) || c.session == null) return;
    _notifLoadingModes.add(mode);
    _notifFetchedAt = DateTime.now();
    try {
      final page = await c.fetchNotifications(onlyHighlight: mode, limit: 24);
      if (!mounted) return;
      // Land in the mode the fetch was for, even if the user
      // switched filters meanwhile — never mix pages across modes.
      final cache = _cacheFor(mode);
      setState(() {
        if (reset || cache.items.length <= page.notifications.length) {
          cache.items = page.notifications;
          cache.nextToken = page.nextToken;
        } else {
          // Silent refresh after Load more: fold the fresh first page
          // into what is shown, keep older pages and their token.
          final fresh = page.notifications.map((n) => n.key).toSet();
          cache.items = [
            ...page.notifications,
            ...cache.items.where((n) => !fresh.contains(n.key)),
          ];
        }
        cache.loaded = true;
        if (mode == _onlyHighlight) _notifError = null;
      });
    } catch (e) {
      // Loaded mentions/replies still show under an error banner;
      // the pagination token only advances on success, so Load
      // more retries the same page.
      if (mounted && mode == _onlyHighlight) {
        setState(
            () => _notifError = "Couldn't load notifications from server: $e "
                '— showing mentions from loaded rooms.');
      }
    } finally {
      _notifLoadingModes.remove(mode);
      if (mounted) setState(() {});
    }
  }

  Future<void> _loadMoreNotifications() async {
    final mode = _onlyHighlight;
    final cache = _cacheFor(mode);
    final from = cache.nextToken;
    if (_notifLoadingModes.contains(mode) || from == null) return;
    _notifLoadingModes.add(mode);
    try {
      final page = await c.fetchNotifications(
          onlyHighlight: mode, limit: 24, from: from);
      if (!mounted) return;
      final seen = cache.items.map((n) => n.key).toSet();
      setState(() {
        cache.items = [
          ...cache.items,
          ...page.notifications.where((n) => seen.add(n.key)),
        ];
        cache.nextToken = page.nextToken;
        if (mode == _onlyHighlight) _notifError = null;
      });
    } catch (e) {
      if (mounted && mode == _onlyHighlight) {
        setState(
            () => _notifError = "Couldn't load notifications from server: $e "
                '— showing mentions from loaded rooms.');
      }
    } finally {
      _notifLoadingModes.remove(mode);
      if (mounted) setState(() {});
    }
  }

  void _setInboxFilter(InboxFilter f) {
    if (f == _inboxFilter) return;
    final wasHighlight = _onlyHighlight;
    setState(() {
      _inboxFilter = f;
      _notifError = null;
    });
    // All <-> This room share the unified fetch; crossing the
    // highlights boundary shows that mode's cached pages instantly
    // and only fetches on first visit (Elephano parity).
    if (_onlyHighlight != wasHighlight && !_inboxCache.loaded) {
      _refreshNotifications(reset: true);
    }
  }

  /// Jump to a notification/search hit: fetch context when the
  /// event is not loaded; on failure stay put with a banner
  /// instead of silently landing nowhere.
  Future<bool> _jumpTo(String roomId, String eventId) async {
    setState(() => _status = 'jumping…');
    final loaded = c.rooms[roomId]?.events.any((e) => e.id == eventId) ?? false;
    if (!loaded) {
      try {
        await c.fetchEventContext(roomId, eventId);
      } catch (e) {
        if (!mounted) return false;
        // Banner in the inbox/chat, status line everywhere else (a
        // search/pin jump failure must not land silently).
        setState(() {
          _notifError = 'jump failed: $e — pick another, or Refresh.';
          _jumpError = _notifError;
          _status = 'jump failed: $e';
        });
        return false;
      }
      final nowLoaded =
          c.rooms[roomId]?.events.any((e) => e.id == eventId) ?? false;
      if (!nowLoaded) {
        if (mounted) {
          setState(() {
            _notifError = 'jump failed: message not loadable from server '
                '— pick another, or Refresh.';
            _jumpError = _notifError;
            _status = 'jump failed: message not loadable from server';
          });
        }
        return false;
      }
    }
    if (!mounted) return false;
    _select(roomId, eventId: eventId);
    setState(() => _status =
        'jumped to message in ${c.rooms[roomId]?.displayName ?? roomId}');
    return true;
  }

  /// Pins panel (read-only): pinned messages for the open room,
  /// tap jumps to the message in context and offers back-navigation
  /// to the position the jump came from. No pin/unpin actions —
  /// sending/state writes stay disabled.
  void _openPins(MxRoom room) {
    final offset = _timeline.hasClients ? _timeline.position.pixels : 0.0;
    final wasBottom = _pinnedBottom;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => FractionallySizedBox(
        heightFactor: 0.75,
        child: _PinsPanel(
          client: c,
          room: room,
          stamp: _stamp,
          onJump: (eventId) async {
            Navigator.of(sheetContext).pop();
            if (await _jumpTo(room.id, eventId) && mounted) {
              setState(() => _pinReturn =
                  (roomId: room.id, offset: offset, wasBottom: wasBottom));
            }
          },
        ),
      ),
    );
  }

  void _returnFromPin() {
    final back = _pinReturn;
    if (back == null) return;
    setState(() {
      _pinReturn = null;
      _highlightEventId = null;
    });
    _highlightTimer?.cancel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (back.wasBottom) {
        _jumpBottom(animate: false);
      } else if (_timeline.hasClients) {
        _pinnedBottom = false;
        _timeline.jumpTo(
            back.offset.clamp(0, _timeline.position.maxScrollExtent));
      }
    });
  }

  Future<void> _openNotification(MxNotification n) =>
      _jumpTo(n.roomId, n.event.id);

  void _jumpUnread() {
    final room = _room;
    if (room == null) return;
    // Same target as the Unread divider: messages only, reactions
    // and system events don't count.
    final messages = [
      for (final e in room.events)
        if (e.type == 'm.room.message' || e.type == 'm.room.encrypted') e,
    ];
    if (messages.isEmpty) {
      setState(() => _status = 'unread marker not in loaded timeline');
      return;
    }
    final receiptAt = room.readReceiptEventId == null
        ? -1
        : messages.indexWhere((e) => e.id == room.readReceiptEventId);
    final unread = room.notificationCount;
    final i = receiptAt >= 0 && receiptAt + 1 < messages.length
        ? receiptAt + 1
        : unread > 0
            ? (messages.length - unread).clamp(0, messages.length - 1)
            : messages.length - 1;
    _highlightEventId = messages[i].id;
    _pinnedBottom = false;
    _jumpToEvent(messages[i].id);
    setState(() => _status = 'jumped to first unread');
  }

  /// Load older history keeping the previously-top message
  /// anchored; failure lands on the status line, not nowhere.
  Future<void> _loadOlder(MxRoom room) async {
    if (_loadingOlder || room.prevBatch == null) return;
    _loadingOlder = true;
    final pos = _timeline.hasClients ? _timeline.position : null;
    final oldMax = pos?.maxScrollExtent ?? 0;
    final oldPixels = pos?.pixels ?? 0;
    try {
      final added = await c.loadOlder(room);
      if (!mounted) return;
      if (added > 0 && pos != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_timeline.hasClients) {
            _timeline.jumpTo(
                oldPixels + (_timeline.position.maxScrollExtent - oldMax));
          }
        });
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'load older failed: $e');
    } finally {
      _loadingOlder = false;
      if (mounted) setState(() {});
    }
  }

  String get _syncStatus {
    if (c.lastError != null) return '⚠ sync error: ${c.lastError}';
    if (_status != null) return _status!;
    final userId = c.session?.userId ?? '';
    final at = c.lastSyncAt;
    if (at == null) return 'signed in $userId · syncing…';
    final hhmm =
        '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    return 'signed in $userId · synced $hhmm';
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width > 760;
    final main = switch (_tab) {
      1 => _inbox(),
      2 => _call(),
      3 => _settings(),
      _ => (!wide && _showRoomList) ? _roomList() : _chat(),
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
              onDestinationSelected: (i) {
                _showRoomList = false;
                i == 1 ? _openInbox() : setState(() => _tab = i);
              },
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
        color: const Color(0xFF1B1426),
        child: Column(children: [
          const SizedBox(height: 14),
          _railButton(
            key: const ValueKey('space-home'),
            tooltip: 'Home',
            selected: _spaceId == null,
            unread: 0,
            onTap: () => _selectSpace(null),
            child: const CircleAvatar(
                radius: 22,
                backgroundColor: Color(0xFF6D4C9F),
                child: Text('⌂',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold))),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8, horizontal: 14),
            child: Divider(height: 1),
          ),
          // Space tree: alphabetical roots, nested subspaces
          // indented and smaller (Elephano parity). A drilled-into
          // unjoined subspace rides along so the rail highlight
          // still shows where we are.
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                for (final (space, depth) in [
                  ...c.spaceTree(),
                  if (_space != null &&
                      !c.spaceTree().any((t) => t.$1.id == _space!.id))
                    (_space!, 0),
                ])
                  Padding(
                    padding: EdgeInsets.only(
                        left: depth * 6.0 > 18 ? 18 : depth * 6.0),
                    child: _railButton(
                      key: ValueKey('space-${space.id}'),
                      tooltip: space.displayName,
                      selected: space.id == _spaceId,
                      unread: c.spaceUnread(space.id),
                      onTap: () => _selectSpace(space.id),
                      child: _avatar(space, radius: depth == 0 ? 22 : 18),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
              icon: const Icon(Icons.inbox),
              tooltip: 'Inbox',
              onPressed: _openInbox),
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

  Widget _railButton({
    required Key key,
    required String tooltip,
    required bool selected,
    required int unread,
    required VoidCallback onTap,
    required Widget child,
  }) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Tooltip(
          message: tooltip,
          child: InkWell(
            key: key,
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected ? const Color(0xFF3D2C55) : Colors.transparent,
                border: Border.all(
                  color: selected ? Colors.white : Colors.transparent,
                  width: 2,
                ),
              ),
              child: Stack(clipBehavior: Clip.none, children: [
                child,
                if (unread > 0)
                  Positioned(
                    right: -4,
                    bottom: -2,
                    child: Badge(
                      backgroundColor: const Color(0xFF8E6CC8),
                      label: Text('$unread'),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );

  Widget _avatar(MxRoom r, {double radius = 22}) => _MxAvatar(
      client: c, name: r.displayName, mxc: r.avatarMxc, radius: radius);

  Widget _roomList() {
    final space = _space;
    final rooms = _visibleRooms;
    final subspaces =
        space == null ? const <MxRoom>[] : c.childSpacesOf(space.id);
    return Material(
      color: const Color(0xFF1E1729),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(children: [
            Row(children: [
              if (space != null) ...[
                IconButton(
                  key: const ValueKey('space-back'),
                  icon: const Icon(Icons.arrow_back),
                  tooltip: _spaceStack.isNotEmpty
                      ? 'Back to ${c.rooms[_spaceStack.last]?.displayName ?? 'Home'}'
                      : 'Back to ${c.parentSpaceOf(space.id)?.displayName ?? 'Home'}',
                  onPressed: _backToParent,
                ),
                _avatar(space, radius: 16),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Text(space?.displayName ?? 'Home',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w700)),
              ),
              if (space != null)
                IconButton(
                  key: const ValueKey('space-home-header'),
                  icon: const Icon(Icons.home),
                  tooltip: 'Home',
                  onPressed: () => _selectSpace(null),
                ),
              if (c.lastError != null)
                Tooltip(
                    message: c.lastError!,
                    child: const Icon(Icons.cloud_off, color: Colors.orange)),
            ]),
            if (space?.topic != null && space!.topic!.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 2, bottom: 4),
                  child: Text(space.topic!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.grey)),
                ),
              ),
            TextField(
              controller: _searchController,
              onChanged: _onSearchChanged,
              decoration: InputDecoration(
                hintText: 'Search rooms and messages',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : Row(mainAxisSize: MainAxisSize.min, children: [
                        if (_searching)
                          const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2)),
                        IconButton(
                            icon: const Icon(Icons.clear),
                            tooltip: 'Clear search',
                            onPressed: () {
                              _searchController.clear();
                              _onSearchChanged('');
                            }),
                      ]),
                filled: true,
                border: const OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.all(Radius.circular(10))),
              ),
            ),
          ]),
        ),
        if (_query.trim().isNotEmpty) Expanded(child: _searchResults()),
        if (_query.trim().isEmpty)
          Expanded(
            child: (rooms.isEmpty && subspaces.isEmpty)
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        c.lastError != null
                            ? '⚠ sync error: ${c.lastError}'
                            : c.rooms.isEmpty
                                ? 'No rooms yet — syncing…'
                                : space == null
                                    ? 'No rooms'
                                    : 'No rooms in ${space.displayName}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.grey),
                      ),
                    ),
                  )
                : ListView(
                    children: [
                      // Subspaces section first (tap navigates into
                      // them), then Rooms (Elephano parity).
                      if (subspaces.isNotEmpty) _sectionHeader('Subspaces'),
                      for (final sub in subspaces)
                        ListTile(
                          key: ValueKey('subspace-${sub.id}'),
                          leading: _avatar(sub),
                          title: Text(sub.displayName,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                              (sub.topic == null || sub.topic!.isEmpty)
                                  ? 'Space'
                                  : 'Space · ${sub.topic}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          trailing: const Icon(Icons.chevron_right,
                              color: Colors.grey),
                          onTap: () => _drillSpace(sub.id),
                        ),
                      if (subspaces.isNotEmpty && rooms.isNotEmpty)
                        _sectionHeader('Rooms'),
                      for (final r in rooms)
                        ListTile(
                          selected: r.id == _roomId,
                          leading: _avatar(r),
                          title: Text(r.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontWeight: r.notificationCount > 0
                                      ? FontWeight.bold
                                      : FontWeight.w600)),
                          subtitle: Text(r.preview,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              if (r.lastTs > 0)
                                Text(_roomStamp(r.lastTs),
                                    style: const TextStyle(
                                        fontSize: 11, color: Colors.grey)),
                              if (r.notificationCount > 0)
                                Badge(
                                    backgroundColor: r.highlightCount > 0
                                        ? const Color(0xFFE5484D)
                                        : const Color(0xFF8E6CC8),
                                    label: Text('${r.notificationCount}')),
                            ],
                          ),
                          onTap: () => _select(r.id, jumpBottom: true),
                        ),
                    ],
                  ),
          ),
      ]),
    );
  }

  Widget _sectionHeader(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        child: Text(text,
            style: const TextStyle(
                fontWeight: FontWeight.w700, color: Colors.grey, fontSize: 13)),
      );

  /// Room-list time: HH:mm today, Yesterday, else MMM d.
  String _roomStamp(int ts) {
    final t = DateTime.fromMillisecondsSinceEpoch(ts);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    final diff = today.difference(day).inDays;
    if (diff <= 0) {
      return '${t.hour.toString().padLeft(2, '0')}:'
          '${t.minute.toString().padLeft(2, '0')}';
    }
    if (diff == 1) return 'Yesterday';
    if (t.year == now.year) return '${_months[t.month - 1]} ${t.day}';
    return '${_months[t.month - 1]} ${t.day}, ${t.year}';
  }

  void _onSearchChanged(String v) {
    setState(() {
      _query = v;
      _searchHits = null;
      _searching = false;
    });
    _searchDebounce?.cancel();
    final term = v.trim();
    if (term.isEmpty || c.session == null) return;
    final seq = ++_searchSeq;
    setState(() => _searching = true);
    _searchDebounce = Timer(const Duration(milliseconds: 350), () async {
      try {
        final hits = await c.searchMessages(term);
        // Empty server result (search disabled etc.) keeps the
        // loaded-timeline fallback below.
        if (mounted && seq == _searchSeq && hits.isNotEmpty) {
          setState(() => _searchHits = hits);
        }
      } catch (_) {/* loaded fallback */}
      if (mounted && seq == _searchSeq) setState(() => _searching = false);
    });
  }

  Widget _searchResults() {
    final q = _query.trim().toLowerCase();
    // Scoped to the selected space (Home = everywhere): room-name
    // hits first, then server message hits / loaded fallback.
    final visibleIds = _visibleRooms.map((r) => r.id).toSet();
    final roomHits = _visibleRooms
        .where((r) => r.displayName.toLowerCase().contains(q))
        .toList();
    final server = _searchHits;
    final hits = <(String, MxEvent)>[
      if (server != null)
        ...server.where((h) => visibleIds.contains(h.$1))
      else
        for (final r in _visibleRooms)
          for (final e in r.events)
            if (e.type == 'm.room.message' &&
                e.displayBody.toLowerCase().contains(q))
              (r.id, e),
    ].take(100).toList();
    if (roomHits.isEmpty && hits.isEmpty) {
      return Center(
          child: Text(_searching ? 'Searching…' : 'No results.',
              style: const TextStyle(color: Colors.grey)));
    }
    return ListView(children: [
      for (final r in roomHits)
        ListTile(
          leading: _avatar(r),
          title:
              Text(r.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle:
              Text(r.preview, maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () => _select(r.id, jumpBottom: true),
        ),
      for (final (roomId, e) in hits)
        ListTile(
          leading: c.rooms[roomId] == null ? null : _avatar(c.rooms[roomId]!),
          title: Text(c.rooms[roomId]?.displayName ?? roomId,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
              '${c.rooms[roomId]?.memberNames[e.sender] ?? (e.sender.startsWith('@') ? e.sender.substring(1).split(':').first : e.sender)}: ${e.previewText}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis),
          trailing: Text(_stamp(e.ts),
              style: const TextStyle(color: Colors.grey, fontSize: 12)),
          onTap: () => _jumpTo(roomId, e.id),
        ),
    ]);
  }

  Widget _chat() {
    final room = _room;
    if (room == null) {
      final space = _space;
      return Center(
          child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
            c.lastError != null
                ? '⚠ sync error: ${c.lastError}'
                : c.rooms.isEmpty
                    ? 'No rooms yet — syncing…'
                    : space == null
                        ? 'No room selected'
                        : 'No rooms in ${space.displayName}',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.grey)),
      ));
    }
    // Unread divider target: first unread message (reactions and
    // system events don't count), via read receipt when known.
    final messages = [
      for (final e in room.events)
        if (e.type == 'm.room.message' || e.type == 'm.room.encrypted') e,
    ];
    String? unreadId;
    if (room.notificationCount > 0 && messages.isNotEmpty) {
      final receiptAt = room.readReceiptEventId == null
          ? -1
          : messages.indexWhere((e) => e.id == room.readReceiptEventId);
      unreadId = receiptAt >= 0 && receiptAt + 1 < messages.length
          ? messages[receiptAt + 1].id
          : messages[(messages.length - room.notificationCount)
                  .clamp(0, messages.length - 1)]
              .id;
    }
    final reactions = room.reactions;
    final byId = {for (final e in room.events) e.id: e};
    // Group consecutive messages from the same sender within
    // 5 minutes (no reply, same day): header/avatar once.
    final grouped = <String, bool>{};
    MxEvent? prevMessage;
    for (final e in room.events) {
      if (e.type != 'm.room.message' && e.type != 'm.room.encrypted') {
        prevMessage = null;
        continue;
      }
      final prev = prevMessage;
      grouped[e.id] = prev != null &&
          prev.sender == e.sender &&
          e.ts - prev.ts < 5 * 60 * 1000 &&
          e.ts >= prev.ts &&
          e.replyToId == null &&
          _dateLabel(prev.ts) == _dateLabel(e.ts);
      prevMessage = e;
    }
    final narrow = MediaQuery.sizeOf(context).width <= 760;
    final subtitle = room.encrypted
        ? '🔒 Encrypted'
        : ((room.topic?.isNotEmpty ?? false)
            ? room.topic!
            : (room.alias ?? ''));
    return Column(children: [
      AppBar(
        toolbarHeight: 64,
        leading: narrow
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back to rooms',
                onPressed: () => setState(() => _showRoomList = true))
            : null,
        title: Row(children: [
          _avatar(room),
          const SizedBox(width: 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(room.displayName, overflow: TextOverflow.ellipsis),
              if (subtitle.isNotEmpty)
                Text(subtitle,
                    style: const TextStyle(fontSize: 12),
                    overflow: TextOverflow.ellipsis),
              Text(_syncStatus,
                  style: const TextStyle(fontSize: 11, color: Colors.grey),
                  overflow: TextOverflow.ellipsis),
            ]),
          ),
        ]),
        actions: [
          IconButton(
            key: const ValueKey('pins-button'),
            icon: room.pinnedEventIds.isEmpty
                ? const Icon(Icons.push_pin_outlined)
                : Badge(
                    label: Text('${room.pinnedEventIds.length}'),
                    child: const Icon(Icons.push_pin)),
            tooltip: 'Pinned messages',
            onPressed: () => _openPins(room),
          ),
          IconButton(
              icon: const Icon(Icons.call),
              tooltip: 'Call',
              onPressed: () => setState(() => _tab = 2)),
          IconButton(
              icon: const Icon(Icons.more_vert),
              tooltip: 'Settings',
              onPressed: () => setState(() => _tab = 3)),
        ],
      ),
      if (_jumpError != null)
        Container(
          margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF5C2E2E),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(children: [
            const Icon(Icons.cloud_off, color: Colors.orange, size: 18),
            const SizedBox(width: 8),
            Expanded(child: Text(_jumpError!)),
            IconButton(
              icon: const Icon(Icons.close, size: 18),
              tooltip: 'Dismiss',
              onPressed: () => setState(() => _jumpError = null),
            ),
          ]),
        ),
      Expanded(
        child: Stack(children: [
          NotificationListener<ScrollNotification>(
            onNotification: (n) {
              final distance = n.metrics.maxScrollExtent - n.metrics.pixels;
              _pinnedBottom = distance < 80;
              final show = distance > 600;
              if (show != _showBottomButton) {
                setState(() => _showBottomButton = show);
              }
              // Scrolling near the top loads older history
              // automatically (Elephano parity), anchored.
              if (n.metrics.pixels < 250 &&
                  n.metrics.maxScrollExtent > 600 &&
                  !_pinnedBottom) {
                _loadOlder(room);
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
                    if (room.events.isEmpty) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(
                            child: Text('No messages yet',
                                style: TextStyle(color: Colors.grey))),
                      );
                    }
                    if (_loadingOlder) {
                      return const Center(
                          child: Padding(
                        padding: EdgeInsets.all(8),
                        child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2)),
                      ));
                    }
                    if (room.prevBatch == null) {
                      return const Center(
                          child: Padding(
                        padding: EdgeInsets.all(8),
                        child: Text('Start of loaded history',
                            style: TextStyle(color: Colors.grey, fontSize: 12)),
                      ));
                    }
                    return Center(
                      child: TextButton(
                        onPressed: () => _loadOlder(room),
                        child: const Text('Load older messages'),
                      ),
                    );
                  }
                  final e = room.events[i - 1];
                  final prev = i >= 2 ? room.events[i - 2] : null;
                  final newDay =
                      prev == null || _dateLabel(prev.ts) != _dateLabel(e.ts);
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (newDay)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Center(
                              child: Chip(
                                label: Text(_dateLabel(e.ts),
                                    style: const TextStyle(fontSize: 12)),
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ),
                        if (e.id == unreadId)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 8),
                            child: Row(children: [
                              Expanded(
                                  child: Divider(color: Color(0xFFE5484D))),
                              Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 8),
                                  child: Text('Unread',
                                      style:
                                          TextStyle(color: Color(0xFFE5484D)))),
                              Expanded(
                                  child: Divider(color: Color(0xFFE5484D))),
                            ]),
                          ),
                        Container(
                          key: _eventKeys.putIfAbsent(e.id, GlobalKey.new),
                          color: e.id == _highlightEventId
                              ? const Color(0xFF3D2C55)
                              : null,
                          child: _event(room, e,
                              grouped: grouped[e.id] ?? false,
                              reactions: reactions[e.id] ?? const [],
                              replyTarget: e.replyToId == null
                                  ? null
                                  : byId[e.replyToId]),
                        ),
                      ]);
                },
              ),
            ),
          ),
          if (_pinReturn != null && _pinReturn!.roomId == room.id)
            Positioned(
              left: 16,
              top: 12,
              child: ActionChip(
                key: const ValueKey('pins-back'),
                avatar: const Icon(Icons.arrow_back, size: 18),
                label: const Text('Back to previous position'),
                onPressed: _returnFromPin,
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
            hintText: 'Sending disabled',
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

  Widget _event(MxRoom room, MxEvent e,
      {bool grouped = false,
      List<(String, int)> reactions = const [],
      MxEvent? replyTarget}) {
    // Reactions aggregate under their target, never as own rows.
    if (e.isReaction) return const SizedBox.shrink();
    if (e.isSystemEvent) {
      final label = e.systemLabel;
      if (label == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          const SizedBox(width: 50),
          Icon(e.isCallMember ? Icons.call : Icons.info_outline,
              size: 15, color: Colors.grey),
          const SizedBox(width: 6),
          Expanded(
              child: Text(label,
                  style: const TextStyle(color: Colors.grey, fontSize: 13))),
        ]),
      );
    }
    final who = e.sender.startsWith('@')
        ? e.sender.substring(1).split(':').first
        : e.sender;
    final displayName = room.memberNames[e.sender] ?? who;
    final time = DateTime.fromMillisecondsSinceEpoch(e.ts);
    final hhmm =
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    final caption = e.caption;
    final body = e.redacted
        ? 'Message deleted'
        : e.type == 'm.room.encrypted'
            ? '🔒 Encrypted message (decryption not yet supported)'
            : e.msgtype == 'm.emote'
                ? '* $displayName ${e.displayBody}'
                : e.displayBody;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: grouped ? 1 : 7),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (grouped)
          const SizedBox(width: 36)
        else
          _MxAvatar(
              client: c,
              name: displayName,
              mxc: room.memberAvatars[e.sender],
              radius: 18),
        const SizedBox(width: 10),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (!grouped)
              Text('$displayName  $hhmm',
                  style: const TextStyle(fontWeight: FontWeight.w700)),
            if (e.replyToId != null) _replyQuote(room, e, replyTarget),
            if (!e.redacted &&
                (e.msgtype == 'm.image' || e.msgtype == 'm.sticker') &&
                e.mxc != null)
              _MxImage(client: c, mxc: e.mxc!, event: e),
            if (!e.redacted && e.msgtype == 'm.video' && e.mxc != null)
              _MxVideo(client: c, event: e),
            if (!e.redacted && e.msgtype == 'm.file')
              _fileTile(Icons.attach_file, e),
            if (!e.redacted && e.msgtype == 'm.audio')
              _fileTile(Icons.audiotrack, e),
            if (!e.redacted &&
                e.isMedia &&
                e.msgtype != 'm.sticker' &&
                caption != null)
              Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: _LinkifiedText(caption)),
            if ((e.redacted || !e.isMedia) && body.isNotEmpty)
              _LinkifiedText(body,
                  style: e.redacted
                      ? const TextStyle(
                          color: Colors.grey, fontStyle: FontStyle.italic)
                      : e.msgtype == 'm.notice'
                          ? const TextStyle(color: Colors.grey)
                          : null),
            if (e.edited && !e.redacted)
              const Text('(edited)',
                  style: TextStyle(color: Colors.grey, fontSize: 11)),
            if (reactions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final (key, count) in reactions)
                    Chip(
                      label: Text('$key $count',
                          style: const TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                ]),
              ),
          ]),
        ),
      ]),
    );
  }

  /// Reply quote (Elephano parity): ↩ sender: snippet, tap jumps
  /// to the original when it is loaded.
  Widget _replyQuote(MxRoom room, MxEvent e, MxEvent? target) {
    final label = target == null
        ? '↩ Reply to a message not loaded'
        : '↩ ${room.memberNames[target.sender] ?? (target.sender.startsWith('@') ? target.sender.substring(1).split(':').first : target.sender)}: ${target.previewText}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: target == null
            ? null
            : () {
                _pinnedBottom = false;
                setState(() => _highlightEventId = target.id);
                _jumpToEvent(target.id);
              },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
              color: const Color(0xFF2A2135),
              borderRadius: BorderRadius.circular(8)),
          child: Text(label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.grey)),
        ),
      ),
    );
  }

  Widget _fileTile(IconData icon, MxEvent e) {
    final size = (e.info['size'] as num?)?.toInt();
    final dur = (e.info['duration'] as num?)?.toInt();
    final detail = [
      if (size != null)
        size < 1024
            ? '$size B'
            : size < 1024 * 1024
                ? '${(size / 1024).toStringAsFixed(1)} KiB'
                : '${(size / (1024 * 1024)).toStringAsFixed(1)} MiB',
      if (dur != null) '${(dur / 1000).round()}s',
    ].join(' · ');
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(12),
      constraints: const BoxConstraints(maxWidth: 420),
      decoration: BoxDecoration(
          color: const Color(0xFF241B30),
          borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        Icon(icon, size: 34),
        const SizedBox(width: 10),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(e.filename ?? e.body,
              maxLines: 2, overflow: TextOverflow.ellipsis),
          if (detail.isNotEmpty)
            Text(detail,
                style: const TextStyle(color: Colors.grey, fontSize: 12)),
        ])),
      ]),
    );
  }

  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  String _stamp(int ts) {
    final t = DateTime.fromMillisecondsSinceEpoch(ts);
    return '${_months[t.month - 1]} ${t.day} '
        '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}';
  }

  String _dateLabel(int ts) {
    final g = _dayGroup(ts);
    if (g == 'Today' || g == 'Yesterday') return g;
    final t = DateTime.fromMillisecondsSinceEpoch(ts);
    return '${_months[t.month - 1]} ${t.day}, ${t.year}';
  }

  String _dayGroup(int ts) {
    final t = DateTime.fromMillisecondsSinceEpoch(ts);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    final diff = today.difference(day).inDays;
    if (diff <= 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    if (diff < 7) return 'This week';
    return 'Earlier';
  }

  Widget _inbox() {
    final userId = c.session?.userId ?? '';
    var hits = mergeNotifications(_serverNotifs, c.roomList, userId);
    if (_inboxFilter == InboxFilter.room) {
      hits = hits.where((n) => n.roomId == _roomId).toList();
    }
    final unread = hits.where((n) => !n.read).length;
    // Flatten into group headers + entries for one ListView.
    final rows = <Object>[];
    String? group;
    for (final n in hits) {
      final g = _dayGroup(n.ts);
      if (g != group) {
        group = g;
        rows.add(g);
      }
      rows.add(n);
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('Inbox'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh notifications',
            onPressed:
                _notifLoading ? null : () => _refreshNotifications(reset: true),
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<InboxFilter>(
                  segments: [
                    const ButtonSegment(
                        value: InboxFilter.all, label: Text('All')),
                    const ButtonSegment(
                        value: InboxFilter.highlights,
                        label: Text('Highlights')),
                    ButtonSegment(
                        value: InboxFilter.room,
                        label: Text(_room == null
                            ? 'This room'
                            : 'This room: ${_room!.displayName}'),
                        enabled: _roomId != null),
                  ],
                  selected: {_inboxFilter},
                  onSelectionChanged: (sel) => _setInboxFilter(sel.single),
                  showSelectedIcon: false,
                ),
                if (_notifLoading && hits.isNotEmpty)
                  const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                else if (hits.isNotEmpty)
                  Text('$unread unread · ${hits.length} shown',
                      style: const TextStyle(color: Colors.grey)),
              ]),
        ),
        if (_notifError != null)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF5C2E2E),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(children: [
              const Icon(Icons.cloud_off, color: Colors.orange, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(_notifError!)),
            ]),
          ),
        Expanded(
          child: hits.isEmpty
              ? Center(
                  child: _notifLoading
                      ? const CircularProgressIndicator()
                      : Column(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.inbox, size: 40, color: Colors.grey),
                          const SizedBox(height: 10),
                          Text(switch (_inboxFilter) {
                            InboxFilter.all => 'No notifications',
                            InboxFilter.highlights =>
                              'No mentions or replies found.',
                            InboxFilter.room => 'No notifications in this room',
                          }),
                        ]))
              : ListView.builder(
                  itemCount: rows.length + 1,
                  itemBuilder: (_, i) {
                    if (i == rows.length) {
                      if (_notifNextToken != null) {
                        return Center(
                          child: TextButton(
                            onPressed:
                                _notifLoading ? null : _loadMoreNotifications,
                            child: Text(_notifLoading
                                ? 'Loading…'
                                : _inboxFilter == InboxFilter.room
                                    ? 'Load more (searches older notifications)'
                                    : 'Load more'),
                          ),
                        );
                      }
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 14),
                        child: Center(
                            child: Text('End of notifications.',
                                style: TextStyle(color: Colors.grey))),
                      );
                    }
                    final row = rows[i];
                    if (row is String) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                        child: Text(row,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                color: Colors.grey)),
                      );
                    }
                    final n = row as MxNotification;
                    final room = c.rooms[n.roomId];
                    final roomName = room?.displayName ?? n.roomId;
                    final who = room?.memberNames[n.event.sender] ??
                        (n.event.sender.startsWith('@')
                            ? n.event.sender.substring(1).split(':').first
                            : n.event.sender);
                    final body = n.event.previewText;
                    final replyToMine = n.event.replyToId != null &&
                        (room?.events.any((e) =>
                                e.id == n.event.replyToId &&
                                e.sender == userId) ??
                            false);
                    final kind = replyToMine
                        ? ' — replied to you'
                        : n.highlight
                            ? ' — mentioned you'
                            : '';
                    return Opacity(
                      opacity: n.read ? 0.65 : 1.0,
                      child: ListTile(
                        leading: room != null
                            ? _avatar(room)
                            : CircleAvatar(
                                child: Text(roomName.characters.first)),
                        tileColor: n.read ? null : const Color(0xFF3D2C55),
                        title: Text(
                          '$roomName$kind',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight:
                                n.read ? FontWeight.normal : FontWeight.w700,
                          ),
                        ),
                        subtitle: Text('$who: $body',
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        trailing:
                            Row(mainAxisSize: MainAxisSize.min, children: [
                          Text(_stamp(n.ts),
                              style: const TextStyle(
                                  color: Colors.grey, fontSize: 12)),
                          if (!n.read) ...[
                            const SizedBox(width: 8),
                            const CircleAvatar(
                                radius: 5, backgroundColor: Color(0xFFE5484D)),
                          ],
                        ]),
                        onTap: () => _openNotification(n),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }

  Widget _call() => Scaffold(
        appBar: AppBar(title: const Text('Call')),
        body: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.call_outlined, size: 44, color: Colors.grey),
          const SizedBox(height: 12),
          Text(_room == null
              ? 'No active call'
              : 'No active call — ${_room!.displayName}'),
        ])),
      );

  Widget _settings() => Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: ListView(children: [
          ListTile(
              leading: CircleAvatar(
                  backgroundColor: const Color(0xFF6D4C9F),
                  child: Text(
                      (c.session?.userId ?? '?')
                          .replaceFirst('@', '')
                          .characters
                          .first
                          .toUpperCase(),
                      style: const TextStyle(
                          color: Colors.white, fontWeight: FontWeight.bold))),
              title: Text(c.session?.userId ?? ''),
              subtitle: Text(c.session?.baseUrl ?? '')),
          ListTile(
              leading: const Icon(Icons.cloud_outlined),
              title: const Text('Sliding sync'),
              subtitle: Text('MSC4186 (simplified) · $_syncStatus')),
          if ((c.session?.deviceId ?? '').isNotEmpty)
            ListTile(
                leading: const Icon(Icons.devices),
                title: const Text('Device'),
                subtitle: Text(c.session!.deviceId)),
          const ListTile(
              leading: Icon(Icons.lock),
              title: Text('Sending'),
              subtitle: Text('Sending disabled')),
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


/// Read-only pinned-messages panel for one room. Previews load via
/// [MatrixClient.fetchPinnedEvents] (loaded timeline first, single
/// event fetch otherwise); tapping a pin jumps to it in context.
/// No pin/unpin affordance: state writes stay disabled.
class _PinsPanel extends StatefulWidget {
  const _PinsPanel(
      {required this.client,
      required this.room,
      required this.stamp,
      required this.onJump});
  final MatrixClient client;
  final MxRoom room;
  final String Function(int ts) stamp;
  final void Function(String eventId) onJump;
  @override
  State<_PinsPanel> createState() => _PinsPanelState();
}

class _PinsPanelState extends State<_PinsPanel> {
  late Future<List<MxEvent?>> _pins;

  @override
  void initState() {
    super.initState();
    _pins = widget.client.fetchPinnedEvents(widget.room);
  }

  String _preview(MxEvent e) {
    if (e.type == 'm.room.encrypted') return 'Encrypted message';
    final text = e.caption ?? e.filename ?? e.body;
    return text.isEmpty ? 'Message' : text;
  }

  @override
  Widget build(BuildContext context) {
    final room = widget.room;
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
        child: Row(children: [
          const Icon(Icons.push_pin, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text('Pinned messages — ${room.displayName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 17, fontWeight: FontWeight.w700)),
          ),
          IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Close pinned messages',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ]),
      ),
      Expanded(
        child: room.pinnedEventIds.isEmpty
            ? const Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.push_pin_outlined, size: 40, color: Colors.grey),
                  SizedBox(height: 10),
                  Text('No pinned messages in this room'),
                ]),
              )
            : FutureBuilder<List<MxEvent?>>(
                future: _pins,
                builder: (_, snap) {
                  if (!snap.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final pins = snap.data!;
                  return ListView.builder(
                    itemCount: pins.length,
                    itemBuilder: (_, i) {
                      final e = pins[i];
                      if (e == null) {
                        return const ListTile(
                          leading: Icon(Icons.push_pin_outlined),
                          title: Text('Message unavailable'),
                          subtitle: Text(
                              'It may have been removed or is not loadable.'),
                          enabled: false,
                        );
                      }
                      final who = room.memberNames[e.sender] ??
                          (e.sender.startsWith('@')
                              ? e.sender.substring(1).split(':').first
                              : e.sender);
                      return ListTile(
                        key: ValueKey('pin-${e.id}'),
                        leading: _MxAvatar(
                            client: widget.client,
                            name: who,
                            mxc: room.memberAvatars[e.sender],
                            radius: 18),
                        title: Text(who,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(_preview(e),
                            maxLines: 3, overflow: TextOverflow.ellipsis),
                        trailing: Text(widget.stamp(e.ts),
                            style: const TextStyle(
                                color: Colors.grey, fontSize: 12)),
                        onTap: () => widget.onJump(e.id),
                      );
                    },
                  );
                },
              ),
      ),
    ]);
  }
}

/// Room/space/user avatar: authenticated 96x96 mxc thumbnail
/// (with download/legacy fallbacks), circular center-crop with
/// no distortion, purple initial-letter fallback when there is
/// no avatar or it fails to load (Elephano parity; its room-list
/// square corners are not copied).
class _MxAvatar extends StatefulWidget {
  const _MxAvatar(
      {required this.client, required this.name, this.mxc, this.radius = 22});
  final MatrixClient client;
  final String name;
  final String? mxc;
  final double radius;
  @override
  State<_MxAvatar> createState() => _MxAvatarState();
}

class _MxAvatarState extends State<_MxAvatar> {
  Future<Uint8List>? _bytes;

  void _load() {
    final mxc = widget.mxc;
    _bytes = (mxc == null || widget.client.session == null)
        ? null
        : widget.client.fetchMedia(mxc, width: 96, height: 96);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_MxAvatar old) {
    super.didUpdateWidget(old);
    if (old.mxc != widget.mxc) _load();
  }

  @override
  Widget build(BuildContext context) {
    final diameter = widget.radius * 2;
    final initial =
        widget.name.isEmpty ? '?' : widget.name.characters.first.toUpperCase();
    final fallback = CircleAvatar(
      radius: widget.radius,
      backgroundColor: const Color(0xFF6D4C9F),
      child: Text(initial,
          style: const TextStyle(
              color: Colors.white, fontWeight: FontWeight.bold)),
    );
    if (_bytes == null) return fallback;
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (_, snap) {
        if (!snap.hasData) return fallback;
        return ClipOval(
          child: Image.memory(
            snap.data!,
            width: diameter,
            height: diameter,
            fit: BoxFit.cover, // center-crop, never stretch
            cacheWidth: 96,
            cacheHeight: 96,
            errorBuilder: (_, __, ___) => fallback,
          ),
        );
      },
    );
  }
}

class _MxImage extends StatefulWidget {
  const _MxImage(
      {required this.client,
      required this.mxc,
      required this.event,
      this.displaySize});
  final MatrixClient client;
  final String mxc;
  final MxEvent event;
  final (double, double)? displaySize;
  @override
  State<_MxImage> createState() => _MxImageState();
}

class _MxImageState extends State<_MxImage> {
  late Future<Uint8List> _bytes;
  @override
  void initState() {
    super.initState();
    _bytes = widget.client.fetchMedia(widget.mxc);
  }

  @override
  Widget build(BuildContext context) {
    final (dw, dh) = widget.displaySize ?? widget.event.posterDisplaySize;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: dw,
          height: dh,
          child: ColoredBox(
            color: const Color(0xFF241B30),
            child: FutureBuilder<Uint8List>(
              future: _bytes,
              builder: (_, snap) {
                if (snap.hasData) {
                  return GestureDetector(
                    onTap: () => showDialog<void>(
                        context: context,
                        builder: (_) => Dialog(
                              child: InteractiveViewer(
                                child: Image.memory(snap.data!,
                                    fit: BoxFit.contain),
                              ),
                            )),
                    child: Image.memory(snap.data!,
                        fit: BoxFit.contain, cacheWidth: 840),
                  );
                }
                if (snap.hasError) {
                  return ColoredBox(
                    color: const Color(0xFF241B30),
                    child: Center(
                      child: TextButton.icon(
                        onPressed: () => setState(() =>
                            _bytes = widget.client.fetchMedia(widget.mxc)),
                        icon: const Icon(Icons.refresh),
                        label: const Text('Image failed to load — retry'),
                      ),
                    ),
                  );
                }
                return const ColoredBox(
                    color: Color(0xFF241B30),
                    child: Center(child: CircularProgressIndicator()));
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _MxVideo extends StatelessWidget {
  const _MxVideo({required this.client, required this.event});
  final MatrixClient client;
  final MxEvent event;

  Future<void> _play(BuildContext context) async {
    showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
                content: Row(children: [
              CircularProgressIndicator(),
              SizedBox(width: 16),
              Text('Downloading video…')
            ])));
    try {
      final bytes = await client.fetchMedia(event.mxc!, thumbnail: false);
      final dir = await getTemporaryDirectory();
      final name = (event.filename ?? event.body)
          .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final file = File('${dir.path}/eleflant-${event.id.hashCode}-$name');
      await file.writeAsBytes(bytes, flush: true);
      if (!context.mounted) return;
      Navigator.of(context).pop();
      final w = event.mediaWidth, h = event.mediaHeight;
      await showDialog<void>(
          context: context,
          builder: (_) => _VideoDialog(
              file: file,
              title: event.filename ?? event.body,
              aspectRatio: (w != null && h != null && h > 0) ? w / h : 16 / 9));
    } catch (e) {
      if (!context.mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Video failed to load: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final dur = (event.info['duration'] as num?)?.toInt();
    final label = [
      event.filename ?? event.body,
      if (dur != null) '${(dur / 1000).round()}s',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(
        onTap: () => _play(context),
        borderRadius: BorderRadius.circular(12),
        child: Stack(alignment: Alignment.center, children: [
          if (event.posterMxc != null)
            _MxImage(
                client: client,
                mxc: event.posterMxc!,
                event: event,
                displaySize: event.posterDisplaySize)
          else
            Container(
              width: event.posterDisplaySize.$1,
              height: event.posterDisplaySize.$2,
              decoration: BoxDecoration(
                  color: const Color(0xFF241B30),
                  borderRadius: BorderRadius.circular(12)),
              alignment: Alignment.bottomLeft,
              padding: const EdgeInsets.all(12),
              child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
          const CircleAvatar(
              radius: 28,
              backgroundColor: Colors.black54,
              child: Icon(Icons.play_arrow, size: 36)),
          if (dur != null)
            Positioned(
              right: 8,
              bottom: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(6)),
                child: Text('${(dur / 1000).round()}s',
                    style: const TextStyle(fontSize: 12)),
              ),
            ),
        ]),
      ),
    );
  }
}

class _VideoDialog extends StatefulWidget {
  const _VideoDialog(
      {required this.file, required this.title, this.aspectRatio = 16 / 9});
  final File file;
  final String title;
  final double aspectRatio;
  @override
  State<_VideoDialog> createState() => _VideoDialogState();
}

class _VideoDialogState extends State<_VideoDialog> {
  late final _player = Player();
  late final _controller = VideoController(_player);
  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.file.path));
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              title: Text(widget.title, overflow: TextOverflow.ellipsis),
              trailing: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop()),
            ),
            AspectRatio(
                aspectRatio: widget.aspectRatio,
                child: Video(controller: _controller)),
          ]),
        ),
      );
}

/// Selectable text with tappable http(s) links.
class _LinkifiedText extends StatefulWidget {
  const _LinkifiedText(this.text, {this.style});
  final String text;
  final TextStyle? style;
  @override
  State<_LinkifiedText> createState() => _LinkifiedTextState();
}

class _LinkifiedTextState extends State<_LinkifiedText> {
  final _recognizers = <TapGestureRecognizer>[];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
    final spans = <TextSpan>[];
    final pattern = RegExp(r'https?://[^\s<>"]+');
    var at = 0;
    for (final match in pattern.allMatches(widget.text)) {
      var url = match.group(0)!;
      // Trailing sentence punctuation is not part of the link.
      while (url.isNotEmpty && '.,;:!?)'.contains(url[url.length - 1])) {
        url = url.substring(0, url.length - 1);
      }
      if (match.start > at) {
        spans.add(TextSpan(text: widget.text.substring(at, match.start)));
      }
      final recognizer = TapGestureRecognizer()
        ..onTap = () =>
            launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      _recognizers.add(recognizer);
      spans.add(TextSpan(
        text: url,
        style: const TextStyle(
            color: Color(0xFF8AB4F8), decoration: TextDecoration.underline),
        recognizer: recognizer,
      ));
      at = match.start + url.length;
    }
    if (at < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(at)));
    }
    return SelectableText.rich(TextSpan(children: spans), style: widget.style);
  }
}
