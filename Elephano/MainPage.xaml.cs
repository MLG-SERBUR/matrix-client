using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Elephano;

public sealed partial class MainPage : Page
{
    public sealed class RoomVm
    {
        public required MatrixRoom Room { get; init; }
        public string Name => Room.Name;
        public string Initial => string.IsNullOrEmpty(Room.Name) ? "?" : Room.Name[..1].ToUpperInvariant();
        public string Preview => Room.Timeline.LastOrDefault(e => e.Type != "m.reaction") is { } e
            ? $"{Short(e.Sender)}: {e.Body}" : Room.Topic;
        public string Time => Room.LastTs == 0 ? ""
            : DateTimeOffset.FromUnixTimeMilliseconds(Room.LastTs).LocalDateTime.ToString("HH:mm");
        public string Unread => Room.NotificationCount > 0
            ? $"{Room.NotificationCount} unread" + (Room.HighlightCount > 0 ? $" · {Room.HighlightCount} mentions" : "")
            : "";
        public static string Short(string mxid) =>
            mxid.StartsWith('@') && mxid.Contains(':') ? mxid[1..mxid.IndexOf(':')] : mxid;
    }

    private readonly MatrixClient _client = new();
    private readonly ObservableCollection<Soak.Row> _messages = new();
    private readonly Dictionary<string, Soak.Row> _rowByEvent = new();
    private MatrixRoom? _current;
    private CancellationTokenSource? _syncCts;
    private DispatcherTimer? _soakTimer;
    private List<string>? _soakRooms;
    private Dictionary<string, List<(string, string, string?)>>? _soakRaw;
    private int _soakRoom, _soakIndex, _soakSteps;
    private bool _soakMode;

    public MainPage()
    {
        InitializeComponent();
        Timeline.ItemsSource = _messages;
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
        finally
        {
            LoginButton.IsEnabled = true;
            PasswordLoginButton.IsEnabled = true;
        }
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
                DispatcherQueue.TryEnqueue(() => Refresh(changed));
            }
            catch (OperationCanceledException) { return; }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() => Status.Text = "sync error: " + ex.Message);
                await Task.Delay(5000, ct);
            }
        }
    }

    private void Refresh(List<string> changed)
    {
        var selectedId = _current?.Id;
        var vms = _client.Rooms.Values
            .OrderByDescending(r => r.LastTs).Select(r => new RoomVm { Room = r }).ToList();
        Rooms.ItemsSource = FilterRooms(vms);
        if (selectedId != null)
            Rooms.SelectedItem = vms.FirstOrDefault(v => v.Room.Id == selectedId);
        else if (vms.Count > 0 && _current == null) Rooms.SelectedIndex = 0;
        if (_current != null && changed.Contains(_current.Id) && !_soakMode)
            RenderTimeline(keepScroll: true);
        Status.Text = $"{_client.Session.UserId} · {_client.Rooms.Count} rooms · read-only";
        UpdateJumpButtons();
    }

    private List<RoomVm> FilterRooms(List<RoomVm> vms) =>
        string.IsNullOrWhiteSpace(RoomSearch.Text) ? vms
        : vms.Where(v => v.Name.Contains(RoomSearch.Text, StringComparison.OrdinalIgnoreCase)).ToList();

    private void Rooms_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Rooms.SelectedItem is not RoomVm vm) return;
        _soakMode = false; _soakTimer?.Stop();
        _current = vm.Room;
        _client.Subscribe(_current.Id);
        RoomTitle.Text = _current.Name;
        RenderTimeline(keepScroll: false);
    }

    private void RenderTimeline(bool keepScroll)
    {
        if (_current == null) return;
        var reactions = _current.Timeline.Where(e => e.Type == "m.reaction"
                && e.RelatesTo != null && e.ReactionKey != null)
            .GroupBy(e => e.RelatesTo!)
            .ToDictionary(g => g.Key, g => string.Join("  ",
                g.GroupBy(e => e.ReactionKey!).Select(k => $"{k.Key} {k.Count()}")));
        var byId = _current.Timeline.ToDictionary(e => e.Id);
        Timeline.ItemsSource = _messages;
        _messages.Clear(); _rowByEvent.Clear();
        foreach (var e in _current.Timeline.Where(e => e.Type != "m.reaction"))
        {
            var row = new Soak.Row(
                $"{RoomVm.Short(e.Sender)} · {DateTimeOffset.FromUnixTimeMilliseconds(e.Ts).LocalDateTime:HH:mm}",
                e.Body, null)
            {
                Reply = e.ReplyTo != null && byId.TryGetValue(e.ReplyTo, out var target)
                    ? $"↩ {RoomVm.Short(target.Sender)}: {target.Body}" : "",
                Reactions = reactions.GetValueOrDefault(e.Id, ""),
            };
            _messages.Add(row); _rowByEvent[e.Id] = row;
            if (e.Mxc != null) _ = LoadThumbAsync(e.Mxc, row);
        }
        if (!keepScroll && _messages.Count > 0) Timeline.ScrollIntoView(_messages[^1]);
        UpdateJumpButtons();
    }

    private async Task LoadThumbAsync(string mxc, Soak.Row row)
    {
        var file = await _client.ThumbnailAsync(mxc);
        if (file == null) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            var idx = _messages.IndexOf(row);
            if (idx < 0) return;
            _messages[idx] = row with
            { Thumb = new BitmapImage(new Uri(file)) { DecodePixelWidth = 440 } };
            var ev = _rowByEvent.FirstOrDefault(kv => kv.Value == row).Key;
            if (ev != null) _rowByEvent[ev] = _messages[idx];
        });
    }

    private void UpdateJumpButtons() =>
        JumpUnread.Visibility = _current is { NotificationCount: > 0 }
            ? Visibility.Visible : Visibility.Collapsed;

    private void JumpBottom_Click(object sender, RoutedEventArgs e)
    { if (_messages.Count > 0) Timeline.ScrollIntoView(_messages[^1]); }

    private void JumpUnread_Click(object sender, RoutedEventArgs e)
    {
        if (_current == null) return;
        var target = UnreadTarget(_current);
        if (target != null && _rowByEvent.TryGetValue(target.Id, out var row))
        { Timeline.ScrollIntoView(row); Status.Text = "jumped to first unread"; }
        else Status.Text = "unread marker not in loaded timeline";
    }

    // First event after own read receipt; fallback: notification_count
    // from the end.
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

    private void JumpToEvent(MatrixRoom room, MatrixEvent ev)
    {
        var vm = (Rooms.ItemsSource as IEnumerable<RoomVm>)?
            .FirstOrDefault(v => v.Room.Id == room.Id);
        if (vm != null) Rooms.SelectedItem = vm;
        else { _current = room; _client.Subscribe(room.Id); RoomTitle.Text = room.Name; RenderTimeline(false); }
        if (_rowByEvent.TryGetValue(ev.Id, out var row)) Timeline.ScrollIntoView(row);
        Panel.Visibility = Visibility.Collapsed;
    }

    private void RoomSearch_TextChanged(object sender, TextChangedEventArgs e) => Refresh(new());

    private void Space_Click(object sender, RoutedEventArgs e) =>
        Status.Text = $"space: {(sender as Button)?.Tag}";

    private void Reply_Click(object sender, RoutedEventArgs e) =>
        Status.Text = "sending disabled (read-only test)";
    private void React_Click(object sender, RoutedEventArgs e) =>
        Status.Text = "sending disabled (read-only test)";
    private void Attach_Click(object sender, RoutedEventArgs e) =>
        Status.Text = "sending disabled (read-only test)";
    private void Send_Click(object sender, RoutedEventArgs e) =>
        Status.Text = "sending disabled (read-only test)";
    private void Composer_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e) { }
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
        { Text = s, Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(
            Windows.UI.Color.FromArgb(255, 233, 237, 239)), TextWrapping = TextWrapping.Wrap };

    private void Inbox_Click(object sender, RoutedEventArgs e)
    {
        var me = _client.Session.UserId;
        var local = RoomVm.Short(me);
        var hits = _client.Rooms.Values
            .SelectMany(r => r.Timeline.Where(ev => ev.Type == "m.room.message"
                && ev.Sender != me
                && (ev.Body.Contains(me) || ev.Body.Contains("@" + local)
                    || (ev.ReplyTo != null && r.Timeline.Any(t => t.Id == ev.ReplyTo && t.Sender == me))))
                .Select(ev => (Room: r, Event: ev)))
            .OrderByDescending(h => h.Event.Ts).Take(50).ToList();
        var body = new List<UIElement>();
        if (hits.Count == 0) body.Add(Text("No mentions or replies in loaded timelines."));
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
        var box = new TextBox { PlaceholderText = "Search loaded messages" };
        var results = new StackPanel { Spacing = 6 };
        box.TextChanged += (_, _) =>
        {
            results.Children.Clear();
            if (string.IsNullOrWhiteSpace(box.Text)) return;
            var hits = _client.Rooms.Values
                .SelectMany(r => r.Timeline.Where(ev => ev.Type == "m.room.message"
                    && ev.Body.Contains(box.Text, StringComparison.OrdinalIgnoreCase))
                    .Select(ev => (Room: r, Event: ev)))
                .OrderByDescending(h => h.Event.Ts).Take(30);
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
        ShowPanel("Search (loaded)", new UIElement[] { box, results });
    }

    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        var logout = new Button { Content = "Log out" };
        logout.Click += async (_, _) =>
        {
            _syncCts?.Cancel();
            await _client.LogoutAsync();
            _current = null; _messages.Clear(); Rooms.ItemsSource = null;
            Panel.Visibility = Visibility.Collapsed;
            LoginStatus.Text = "Logged out.";
            LoginOverlay.Visibility = Visibility.Visible;
        };
        ShowPanel("Settings", new UIElement[]
        {
            Text($"Account: {_client.Session.UserId}"),
            Text($"Homeserver: {_client.Session.Homeserver}"),
            Text("Sliding sync: MSC4186 (simplified)"),
            Text("Sending: disabled (read-only test)"),
            logout,
        });
    }

    private void Call_Click(object sender, RoutedEventArgs e)
    {
        var body = new List<UIElement> { Text("Multiview — per-participant + per-stream volume (mock)") };
        foreach (var name in new[] { "alice (camera)", "bob (camera)", "carol (screen share)", "dave (camera)" })
        {
            body.Add(Text(name));
            var slider = new Slider { Minimum = 0, Maximum = 200, Value = 100 };
            var label = Text("100%");
            slider.ValueChanged += (_, args) => label.Text = $"{args.NewValue:0}%";
            body.Add(slider); body.Add(label);
        }
        ShowPanel("Call", body);
    }

    private void Soak_Click(object sender, RoutedEventArgs e)
    {
        var dir = Soak.FixtureDir();
        if (dir == null) { Status.Text = "No media-fixture/ beside exe (or MATRIX_FIXTURE)"; return; }
        _soakMode = true;
        (_soakRooms, _soakRaw) = Soak.Load(dir);
        ShowSoakRoom(0);
        _soakTimer?.Stop();
        _soakTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(400) };
        _soakTimer.Tick += (_, _) =>
        {
            if (Timeline.ItemsSource is not System.Collections.IList items || items.Count == 0) return;
            _soakIndex = Math.Min(_soakIndex + 3, items.Count - 1);
            Timeline.ScrollIntoView(items[_soakIndex]);
            if (++_soakSteps >= 40 && _soakRooms != null)
            { _soakSteps = 0; _soakIndex = 0; ShowSoakRoom((_soakRoom + 1) % _soakRooms.Count); }
            else if (_soakIndex >= items.Count - 1) _soakIndex = 0;
        };
        _soakTimer.Start();
    }

    private void ShowSoakRoom(int idx)
    {
        _soakRoom = idx;
        var rows = Soak.RowsFor(_soakRaw![_soakRooms![idx]]);
        Timeline.ItemsSource = rows;
        Status.Text = $"SOAK room {idx + 1}/{_soakRooms.Count} {_soakRooms[idx]} rows={rows.Count}";
    }
}
