using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Media.Core;

namespace Elephano;

public sealed partial class MainPage : Page
{
    public abstract class Vm : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler? PropertyChanged;
        protected void Raise([CallerMemberName] string? n = null) =>
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));
        protected void RaiseAll() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(null));
    }

    public sealed class RoomVm : Vm
    {
        public required MatrixRoom Room { get; init; }
        public string Name => Room.Name;
        public string Initial => string.IsNullOrEmpty(Room.Name) ? "?" : Room.Name[..1].ToUpperInvariant();
        public string Preview => Room.Timeline.LastOrDefault(e => e.Type != "m.reaction") is { } e
            ? $"{Short(e.Sender)}: {(e.Mxc != null && IsFilename(e.Body) ? "image" : e.Body)}" : Room.Topic;
        public string Time => Room.LastTs == 0 ? ""
            : DateTimeOffset.FromUnixTimeMilliseconds(Room.LastTs).LocalDateTime.ToString("HH:mm");
        public string Unread => Room.NotificationCount > 0 ? Room.NotificationCount.ToString() : "";
        public Visibility UnreadVisibility => Room.NotificationCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        private BitmapImage? _avatar;
        public BitmapImage? Avatar { get => _avatar; set { _avatar = value; Raise(); } }
        public bool AvatarRequested;
        public void Refresh() => RaiseAll();
        public static bool IsFilename(string b) =>
            b.Contains('.') && !b.Contains(' ') && b.Length < 120;
        public static string Short(string mxid) =>
            mxid.StartsWith('@') && mxid.Contains(':') ? mxid[1..mxid.IndexOf(':')] : mxid;
    }

    public sealed class Row : Vm
    {
        public required string EventId { get; init; }
        public required string Sender { get; init; }
        public string Header { get; set; } = "";
        public string Body { get; set; } = "";
        public string Reply { get; set; } = "";
        public string Reactions { get; set; } = "";
        public bool Grouped { get; set; }
        private BitmapImage? _thumb;
        public BitmapImage? Thumb { get => _thumb; set { _thumb = value; Raise(); Raise(nameof(ThumbVisibility)); } }
        public bool ThumbRequested;
        public string? MediaMxc; public string MediaName = "";
        private string? _videoPath;
        public string? VideoPath { get => _videoPath; set { _videoPath = value; Raise(); Raise(nameof(VideoVisibility)); Raise(nameof(PlayVisibility)); Raise(nameof(VideoSource)); } }
        public bool IsVideo => MediaMxc != null;
        public MediaSource? VideoSource => VideoPath == null ? null
            : MediaSource.CreateFromUri(new Uri(VideoPath));
        public Visibility VideoVisibility => VideoPath != null ? Visibility.Visible : Visibility.Collapsed;
        public Visibility PlayVisibility => IsVideo && VideoPath == null ? Visibility.Visible : Visibility.Collapsed;
        public string Initial => Sender.Length > 0 ? Sender[..1].ToUpperInvariant() : "?";
        public Visibility ReplyVisibility => Reply.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ReactionsVisibility => Reactions.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        public Visibility BodyVisibility => Body.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ThumbVisibility => Thumb != null ? Visibility.Visible : Visibility.Collapsed;
        public Visibility HeaderVisibility => Grouped ? Visibility.Collapsed : Visibility.Visible;
        public Visibility AvatarVisibility => Grouped ? Visibility.Collapsed : Visibility.Visible;
        private bool _highlight;
        public bool Highlight { get => _highlight; set { _highlight = value; Raise(); Raise(nameof(HighlightVisibility)); } }
        public Visibility HighlightVisibility => Highlight ? Visibility.Visible : Visibility.Collapsed;
        public void Refresh() => RaiseAll();
    }

    private readonly MatrixClient _client = new();
    private readonly ObservableCollection<Row> _messages = new();
    private readonly Dictionary<string, Row> _rowByEvent = new();
    private readonly ObservableCollection<RoomVm> _rooms = new();
    private readonly Dictionary<string, RoomVm> _roomVmById = new();
    private string _spacesSignature = "";
    private MatrixRoom? _current;
    private CancellationTokenSource? _syncCts;
    private bool _suppressSelection;
    private bool _pinnedBottom = true;
    private ScrollViewer? _scroller;
    private DateTime _forceBottomUntil = DateTime.MinValue;
    private bool _loadingOlder;
    private int _searchSeq;

    public MainPage()
    {
        InitializeComponent();
        Timeline.ItemsSource = _messages;
        Rooms.ItemsSource = _rooms;
        if (_client.Restore()) { LoginOverlay.Visibility = Visibility.Collapsed; StartSync(); }
    }

    private async void Login_Click(object sender, RoutedEventArgs e) =>
        await LoginAsync(() => _client.LoginSsoAsync(HomeserverBox.Text,
            s => LoginStatus.Text = s, CancellationToken.None));

    private async void PasswordLogin_Click(object sender, RoutedEventArgs e) =>
        await LoginAsync(() => _client.LoginPasswordAsync(HomeserverBox.Text,
            UsernameBox.Text, PasswordBox.Password,
            s => LoginStatus.Text = s, CancellationToken.None));

    private async Task LoginAsync(Func<Task> login)
    {
        LoginButton.IsEnabled = false;
        PasswordLoginButton.IsEnabled = false;
        try
        {
            await login();
            PasswordBox.Password = "";
            LoginOverlay.Visibility = Visibility.Collapsed;
            StartSync();
        }
        catch (Exception ex) { LoginStatus.Text = "Login failed: " + ex.Message; }
        finally { LoginButton.IsEnabled = true; PasswordLoginButton.IsEnabled = true; }
    }

    private void StartSync()
    {
        Status.Text = $"signed in {_client.Session.UserId} · syncing…";
        _syncCts?.Cancel(); _syncCts = new CancellationTokenSource();
        _ = SyncLoop(_syncCts.Token);
    }

    private async Task SyncLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var changed = await _client.SyncOnceAsync(ct);
                DispatcherQueue.TryEnqueue(() =>
                {
                    Refresh(changed);
                    var synced = $"signed in {_client.Session.UserId} · synced {DateTime.Now:HH:mm}";
                    if (Status.Text != synced && !Status.Text.StartsWith("jumped")
                        && !Status.Text.StartsWith("downloading"))
                        Status.Text = synced;
                });
            }
            catch (OperationCanceledException) { return; }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() => Status.Text = "sync error: " + ex.Message);
                await Task.Delay(5000, ct);
            }
        }
    }

    // Incremental: persistent collections, in-place VM updates, moves
    // only when order actually changes. No ItemsSource replacement,
    // no selection reset, no timeline clear on sync.
    private void Refresh(List<string> changed)
    {
        // Heartbeat sync with no room changes: touch nothing. Any
        // property set / collection move here flickers the whole view.
        if (changed.Count == 0 && _rooms.Count > 0 && _current != null) return;
        RebuildSpacesIfChanged();
        var ordered = _client.Rooms.Values.Where(r => !r.IsSpace)
            .Where(r => string.IsNullOrWhiteSpace(RoomSearch.Text)
                || r.Name.Contains(RoomSearch.Text, StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(r => r.LastTs).ToList();
        var wanted = new HashSet<string>(ordered.Select(r => r.Id));
        for (int i = _rooms.Count - 1; i >= 0; i--)
            if (!wanted.Contains(_rooms[i].Room.Id)) _rooms.RemoveAt(i);
        for (int i = 0; i < ordered.Count; i++)
        {
            var room = ordered[i];
            if (!_roomVmById.TryGetValue(room.Id, out var vm))
                _roomVmById[room.Id] = vm = new RoomVm { Room = room };
            int at = _rooms.IndexOf(vm);
            if (at < 0) _rooms.Insert(Math.Min(i, _rooms.Count), vm);
            else if (at != i) _rooms.Move(at, i);
            if (changed.Contains(room.Id)) vm.Refresh();
            if (!vm.AvatarRequested && room.AvatarMxc.Length > 0)
            { vm.AvatarRequested = true; _ = LoadAvatarAsync(vm); }
        }
        if (_current == null && _rooms.Count > 0)
        {
            _suppressSelection = true;
            Rooms.SelectedIndex = 0;
            _suppressSelection = false;
            SelectRoom(_rooms[0].Room, scrollBottom: true);
        }
        else if (_current != null)
        {
            var vm = _rooms.FirstOrDefault(v => v.Room.Id == _current.Id);
            if (vm != null && !ReferenceEquals(Rooms.SelectedItem, vm))
            {
                _suppressSelection = true;
                Rooms.SelectedItem = vm;
                _suppressSelection = false;
            }
            if (changed.Contains(_current.Id)) UpdateTimeline();
            UpdateHeader();
        }
        UpdateJumpButtons();
    }

    private void UpdateHeader()
    {
        if (_current == null) return;
        if (RoomTitle.Text != _current.Name) RoomTitle.Text = _current.Name;
        // Topic like Eleflant; alias only as fallback.
        var topic = _current.Topic.Length > 0 ? _current.Topic : _current.Alias;
        if (RoomTopic.Text != topic) RoomTopic.Text = topic;
        var vis = topic.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (RoomTopic.Visibility != vis) RoomTopic.Visibility = vis;
    }

    private async Task<BitmapImage?> LoadBitmapAsync(string mxc, int width)
    {
        var file = await _client.ThumbnailAsync(mxc, width);
        if (file == null) return null;
        var bmp = new BitmapImage { DecodePixelWidth = width };
        // Stream source, not Uri(path): extensionless/odd paths failed
        // to decode, leaving images blank.
        using var fs = File.OpenRead(file);
        await bmp.SetSourceAsync(fs.AsRandomAccessStream());
        return bmp;
    }

    private async Task LoadAvatarAsync(RoomVm vm)
    {
        try
        {
            var bmp = await LoadBitmapAsync(vm.Room.AvatarMxc, 96);
            if (bmp != null) DispatcherQueue.TryEnqueue(() => vm.Avatar = bmp);
        }
        catch { vm.AvatarRequested = false; }
    }

    private void RebuildSpacesIfChanged()
    {
        var spaces = _client.Rooms.Values.Where(r => r.IsSpace)
            .OrderBy(r => r.Name).ToList();
        var sig = string.Join("|", spaces.Select(s => s.Id + s.Name));
        if (sig == _spacesSignature) return;
        _spacesSignature = sig;
        SpacesRail.Children.Clear();
        var home = new Button { Content = "⌂", Tag = "Home", Width = 44, Height = 44, CornerRadius = new CornerRadius(22) };
        home.Click += Space_Click; SpacesRail.Children.Add(home);
        foreach (var sp in spaces)
        {
            var b = new Button
            {
                Content = sp.Name.Length > 0 ? sp.Name[..1].ToUpperInvariant() : "?",
                Tag = sp.Name, Width = 44, Height = 44, CornerRadius = new CornerRadius(22)
            };
            b.Click += Space_Click; SpacesRail.Children.Add(b);
        }
    }

    private void Rooms_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelection) return;
        if (Rooms.SelectedItem is RoomVm vm && vm.Room.Id != _current?.Id)
            SelectRoom(vm.Room, scrollBottom: true);
    }

    private void SelectRoom(MatrixRoom room, bool scrollBottom)
    {
        _current = room;
        if (scrollBottom)
        { _pinnedBottom = true; _forceBottomUntil = DateTime.UtcNow.AddSeconds(3); }
        _client.Subscribe(room.Id);
        UpdateHeader();
        _messages.Clear(); _rowByEvent.Clear();
        UpdateTimeline(forceBottom: scrollBottom);
    }

    private ScrollViewer? TimelineScroller()
    {
        static ScrollViewer? Find(DependencyObject root)
        {
            for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            {
                var child = VisualTreeHelper.GetChild(root, i);
                if (child is ScrollViewer sv) return sv;
                if (Find(child) is { } found) return found;
            }
            return null;
        }
        return Find(Timeline);
    }

    // Diff by event id: append new, update changed, drop stale.
    // Scroll offset preserved unless already at bottom.
    private void UpdateTimeline(bool forceBottom = false)
    {
        if (_current == null) return;
        var sv = TimelineScroller();
        double offset = sv?.VerticalOffset ?? 0;
        bool atBottom = sv == null || sv.ScrollableHeight - offset < 80;

        var reactions = _current.Timeline.Where(e => e.Type == "m.reaction"
                && e.RelatesTo != null && e.ReactionKey != null)
            .GroupBy(e => e.RelatesTo!)
            .ToDictionary(g => g.Key, g => string.Join("  ",
                g.GroupBy(e => e.ReactionKey!).Select(k => $"{k.Key} {k.Count()}")));
        var byId = _current.Timeline.ToDictionary(e => e.Id);
        var events = _current.Timeline.Where(e => e.Type != "m.reaction").ToList();
        var wanted = new HashSet<string>(events.Select(e => e.Id));
        for (int i = _messages.Count - 1; i >= 0; i--)
            if (!wanted.Contains(_messages[i].EventId))
            { _rowByEvent.Remove(_messages[i].EventId); _messages.RemoveAt(i); }

        string? prevSender = null; long prevTs = 0;
        for (int i = 0; i < events.Count; i++)
        {
            var e = events[i];
            var sender = RoomVm.Short(e.Sender);
            bool grouped = sender == prevSender && e.Ts - prevTs < 5 * 60_000
                && e.ReplyTo == null;
            prevSender = sender; prevTs = e.Ts;
            // Caption text kept; bare filename under an image is noise.
            var body = e.Mxc != null && RoomVm.IsFilename(e.Body) ? "" : e.Body;
            var reply = e.ReplyTo != null && byId.TryGetValue(e.ReplyTo, out var target)
                ? $"↩ {RoomVm.Short(target.Sender)}: {target.Body}" : "";
            var reacts = reactions.GetValueOrDefault(e.Id, "");
            if (!_rowByEvent.TryGetValue(e.Id, out var row))
            {
                row = new Row { EventId = e.Id, Sender = sender };
                _rowByEvent[e.Id] = row;
                _messages.Insert(Math.Min(i, _messages.Count), row);
            }
            else
            {
                int at = _messages.IndexOf(row);
                if (at >= 0 && at != i) _messages.Move(at, i);
            }
            var header = $"{sender}  {DateTimeOffset.FromUnixTimeMilliseconds(e.Ts).LocalDateTime:HH:mm}";
            if (row.Header != header || row.Body != body || row.Reply != reply
                || row.Reactions != reacts || row.Grouped != grouped)
            {
                row.Header = header; row.Body = body; row.Reply = reply;
                row.Reactions = reacts; row.Grouped = grouped;
                row.Refresh();
            }
            if (e.MsgType == "m.video" && e.MediaMxc != null
                && row.MediaMxc != e.MediaMxc)
            { row.MediaMxc = e.MediaMxc; row.MediaName = e.Body; row.Refresh(); }
            if (e.Mxc != null && !row.ThumbRequested)
            { row.ThumbRequested = true; _ = LoadThumbAsync(e.Mxc, row); }
        }
        if (forceBottom) _pinnedBottom = true;
        if (_messages.Count > 0 && (forceBottom || atBottom || _pinnedBottom))
            QueueScrollToBottom();
        else if (!_loadingOlder && sv != null && offset > 0)
            DispatcherQueue.TryEnqueue(() => sv.ChangeView(null, offset, null, true));
        UpdateJumpButtons();
    }

    // ScrollIntoView lands short: row heights (reply quote, media)
    // settle after layout. Scroll the viewer to max after layout,
    // twice, only while pinned to bottom.
    private void QueueScrollToBottom()
    {
        // Room switch: rows/virtualization settle over several layout
        // passes; keep forcing until the force window expires.
        void Pass(int left) => DispatcherQueue.TryEnqueue(
            Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (!_pinnedBottom && DateTime.UtcNow > _forceBottomUntil) return;
            var sv = TimelineScroller();
            if (sv == null) return;
            HookScroller(sv);
            if (_messages.Count > 0) Timeline.ScrollIntoView(_messages[^1]);
            sv.UpdateLayout();
            sv.ChangeView(null, sv.ScrollableHeight, null, true);
            if (left > 0) Pass(left - 1);
        });
        Pass(3);
    }

    private void HookScroller(ScrollViewer sv)
    {
        if (ReferenceEquals(_scroller, sv)) return;
        _scroller = sv;
        sv.ViewChanged += (_, _) =>
        {
            // Programmatic room-switch scroll must not unpin itself.
            if (DateTime.UtcNow <= _forceBottomUntil) _pinnedBottom = true;
            else _pinnedBottom = sv.ScrollableHeight - sv.VerticalOffset < 80;
            if (sv.VerticalOffset < 250) _ = LoadOlderAsync();
        };
        sv.SizeChanged += (_, _) => { if (_pinnedBottom) QueueScrollToBottom(); };
    }

    private async Task LoadOlderAsync()
    {
        if (_loadingOlder || _current == null
            || string.IsNullOrEmpty(_current.PrevBatch)) return;
        var room = _current;
        var sv = TimelineScroller();
        double oldHeight = sv?.ScrollableHeight ?? 0;
        double oldOffset = sv?.VerticalOffset ?? 0;
        _loadingOlder = true;
        try
        {
            int added = await _client.LoadOlderAsync(room);
            if (added == 0 || _current != room) return;
            _pinnedBottom = false;
            UpdateTimeline();
            DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
            {
                var sv2 = TimelineScroller();
                if (sv2 == null) return;
                sv2.UpdateLayout();
                // Anchor: keep the previously-top message in place.
                sv2.ChangeView(null, oldOffset + (sv2.ScrollableHeight - oldHeight), null, true);
            });
        }
        catch (Exception ex) { Status.Text = "load older failed: " + ex.Message; }
        finally { _loadingOlder = false; }
    }

    private async Task LoadThumbAsync(string mxc, Row row)
    {
        try
        {
            var bmp = await LoadBitmapAsync(mxc, 440);
            if (bmp != null) DispatcherQueue.TryEnqueue(() => { row.Thumb = bmp; if (_pinnedBottom) QueueScrollToBottom(); });
            else row.ThumbRequested = false;
        }
        catch { row.ThumbRequested = false; }
    }

    private async void PlayVideo_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row || row.MediaMxc == null) return;
        Status.Text = "downloading video…";
        var file = await _client.DownloadAsync(row.MediaMxc, row.MediaName);
        if (file == null) { Status.Text = "video download failed"; return; }
        Status.Text = "";
        row.VideoPath = file;
    }

    private void UpdateJumpButtons()
    {
        var vis = _current is { NotificationCount: > 0 }
            ? Visibility.Visible : Visibility.Collapsed;
        if (JumpUnread.Visibility != vis) JumpUnread.Visibility = vis;
    }

    private void JumpBottom_Click(object sender, RoutedEventArgs e)
    { _pinnedBottom = true; QueueScrollToBottom(); }

    private void JumpUnread_Click(object sender, RoutedEventArgs e)
    {
        if (_current == null) return;
        var target = UnreadTarget(_current);
        if (target != null && _rowByEvent.TryGetValue(target.Id, out var row))
        { _pinnedBottom = false; Timeline.ScrollIntoView(row); Status.Text = "jumped to first unread"; }
        else Status.Text = "unread marker not in loaded timeline";
    }

    public static MatrixEvent? UnreadTarget(MatrixRoom room)
    {
        var msgs = room.Timeline.Where(e => e.Type != "m.reaction").ToList();
        if (room.ReadReceiptEventId != null)
        {
            var i = msgs.FindIndex(e => e.Id == room.ReadReceiptEventId);
            if (i >= 0 && i + 1 < msgs.Count) return msgs[i + 1];
        }
        return room.NotificationCount > 0 && msgs.Count > 0
            ? msgs[Math.Max(0, msgs.Count - room.NotificationCount)] : null;
    }

    private async void JumpToEvent(MatrixRoom room, MatrixEvent ev)
    {
        Panel.Visibility = Visibility.Collapsed;
        Status.Text = "jumping…";
        try { await _client.EnsureEventAsync(room, ev.Id); } catch { }
        if (_current?.Id != room.Id)
        {
            var vm = _rooms.FirstOrDefault(v => v.Room.Id == room.Id);
            if (vm != null)
            {
                _suppressSelection = true;
                Rooms.SelectedItem = vm;
                _suppressSelection = false;
            }
            _forceBottomUntil = DateTime.MinValue;
            SelectRoom(room, scrollBottom: false);
        }
        else UpdateTimeline();
        _pinnedBottom = false;
        if (_rowByEvent.TryGetValue(ev.Id, out var row))
        {
            Timeline.ScrollIntoView(row, ScrollIntoViewAlignment.Leading);
            foreach (var r in _messages) r.Highlight = r == row;
            Status.Text = "jumped to message";
            _ = Task.Delay(3000).ContinueWith(_ =>
                DispatcherQueue.TryEnqueue(() => row.Highlight = false));
        }
        else Status.Text = "message not loadable";
    }

    private void RoomSearch_TextChanged(object sender, TextChangedEventArgs e) =>
        Refresh(_client.Rooms.Keys.ToList());

    private void Space_Click(object sender, RoutedEventArgs e) =>
        Status.Text = $"space: {(sender as Button)?.Tag}";

    private void Attach_Click(object sender, RoutedEventArgs e) => Status.Text = "Sending disabled";
    private void CancelReply_Click(object sender, RoutedEventArgs e) =>
        ReplyBanner.Visibility = Visibility.Collapsed;

    private void ShowPanel(string title, IEnumerable<UIElement> body)
    {
        PanelTitle.Text = title;
        PanelBody.Children.Clear();
        foreach (var el in body) PanelBody.Children.Add(el);
        Panel.Visibility = Visibility.Visible;
    }
    private void ClosePanel_Click(object sender, RoutedEventArgs e) =>
        Panel.Visibility = Visibility.Collapsed;

    private static TextBlock Text(string s) => new()
    {
        Text = s,
        Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 233, 237, 239)),
        TextWrapping = TextWrapping.Wrap
    };

    private async void Inbox_Click(object sender, RoutedEventArgs e)
    {
        ShowPanel("Inbox", new UIElement[] { Text("Loading mentions…") });
        var me = _client.Session.UserId;
        var local = RoomVm.Short(me);
        var loaded = _client.Rooms.Values
            .SelectMany(r => r.Timeline.Where(ev => ev.Type == "m.room.message"
                && ev.Sender != me
                && (ev.MentionsMe || ev.Body.Contains(me) || ev.Body.Contains("@" + local)
                    || (ev.ReplyTo != null && r.Timeline.Any(t => t.Id == ev.ReplyTo && t.Sender == me))))
                .Select(ev => (Room: r, Event: ev)));
        List<(MatrixRoom Room, MatrixEvent Event)> server = new();
        try { server = await _client.NotificationsAsync(); } catch { }
        var hits = server.Concat(loaded)
            .GroupBy(h => h.Event.Id).Select(g => g.First())
            .OrderByDescending(h => h.Event.Ts).Take(50).ToList();
        var body = new List<UIElement>();
        if (hits.Count == 0) body.Add(Text("No mentions or replies found."));
        foreach (var h in hits)
        {
            var btn = new Button
            {
                Content = $"{h.Room.Name} — {RoomVm.Short(h.Event.Sender)}: {h.Event.Body}",
                HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            var room = h.Room; var ev = h.Event;
            btn.Click += (_, _) => JumpToEvent(room, ev);
            body.Add(btn);
        }
        ShowPanel("Inbox", body);
    }

    private void Search_Click(object sender, RoutedEventArgs e)
    {
        var box = new TextBox { PlaceholderText = "Search messages" };
        var results = new StackPanel { Spacing = 6 };
        box.TextChanged += async (_, _) =>
        {
            int seq = ++_searchSeq;
            results.Children.Clear();
            if (string.IsNullOrWhiteSpace(box.Text)) return;
            results.Children.Add(Text("Searching…"));
            await Task.Delay(350);
            if (seq != _searchSeq) return;
            List<(MatrixRoom Room, MatrixEvent Event)> hits;
            try { hits = await _client.SearchAsync(box.Text.Trim()); }
            catch { hits = new(); }
            if (hits.Count == 0) // loaded fallback (e.g. search disabled)
                hits = _client.Rooms.Values
                    .SelectMany(r => r.Timeline.Where(ev => ev.Type == "m.room.message"
                        && ev.Body.Contains(box.Text, StringComparison.OrdinalIgnoreCase))
                        .Select(ev => (Room: r, Event: ev)))
                    .OrderByDescending(h => h.Event.Ts).Take(30).ToList();
            if (seq != _searchSeq) return;
            results.Children.Clear();
            if (hits.Count == 0) results.Children.Add(Text("No results."));
            foreach (var h in hits)
            {
                var btn = new Button
                {
                    Content = $"{h.Room.Name} — {RoomVm.Short(h.Event.Sender)}: {h.Event.Body}",
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                };
                var room = h.Room; var ev = h.Event;
                btn.Click += (_, _) => JumpToEvent(room, ev);
                results.Children.Add(btn);
            }
        };
        ShowPanel("Search", new UIElement[] { box, results });
    }

    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        var logout = new Button { Content = "Log out" };
        logout.Click += async (_, _) =>
        {
            _syncCts?.Cancel();
            await _client.LogoutAsync();
            _current = null; _messages.Clear(); _rowByEvent.Clear();
            _rooms.Clear(); _roomVmById.Clear(); _spacesSignature = "";
            Panel.Visibility = Visibility.Collapsed;
            LoginStatus.Text = "Logged out.";
            LoginOverlay.Visibility = Visibility.Visible;
        };
        ShowPanel("Settings", new UIElement[]
        {
            Text($"Account: {_client.Session.UserId}"),
            Text($"Homeserver: {_client.Session.Homeserver}"),
            Text("Sliding sync: MSC4186 (simplified)"),
            Text("Sending: disabled"),
            logout,
        });
    }
}
