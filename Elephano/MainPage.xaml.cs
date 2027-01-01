using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Elephano;

public sealed partial class MainPage : Page
{
    public sealed record Room(string Name, string Preview, string Time, string Unread)
    { public string Initial => Name[..1].ToUpperInvariant(); }

    private readonly List<Room> _allRooms = new()
    {
        new("general", "alice: ship it", "12:04", "3 unread"),
        new("media", "bob sent 4 photos", "11:58", "12 unread"),
        new("calls", "carol started a call", "11:30", ""),
        new("dev", "ci green", "10:12", "1 unread"),
        new("random", "dave: lol", "09:41", ""),
    };
    private readonly ObservableCollection<Soak.Row> _messages = new();
    private string? _replyTo;
    private DispatcherTimer? _soakTimer;
    private List<string>? _soakRooms;
    private Dictionary<string, List<(string, string, string?)>>? _soakRaw;
    private int _soakRoom, _soakIndex, _soakSteps;

    public MainPage()
    {
        InitializeComponent();
        Rooms.ItemsSource = _allRooms;
        Rooms.SelectedIndex = 0;
        SeedTimeline("general");
    }

    private void SeedTimeline(string room)
    {
        _messages.Clear();
        for (int i = 0; i < 40; i++)
            _messages.Add(new Soak.Row($"user{i % 6} · 12:{i % 60:00}",
                i % 7 == 3 ? $"[image] caption for photo {i} in #{room} — text travels with media"
                           : $"message {i} in #{room}: cohesive timeline, replies, reactions, threads",
                null)
            {
                Reply = i % 5 == 2 ? "↩ replying to earlier message" : "",
                Reactions = i % 3 == 0 ? "👍 2  ❤️ 1" : "",
            });
        Timeline.ItemsSource = _messages;
        RoomTitle.Text = "#" + room;
    }

    private void Rooms_SelectionChanged(object sender, SelectionChangedEventArgs e)
    { if (Rooms.SelectedItem is Room r) SeedTimeline(r.Name); }

    private void RoomSearch_TextChanged(object sender, TextChangedEventArgs e) =>
        Rooms.ItemsSource = _allRooms.Where(r =>
            r.Name.Contains(RoomSearch.Text, StringComparison.OrdinalIgnoreCase)).ToList();

    private void Space_Click(object sender, RoutedEventArgs e) =>
        Status.Text = $"space: {(sender as Button)?.Tag} (mock)";

    private void Reply_Click(object sender, RoutedEventArgs e)
    {
        _replyTo = (sender as Button)?.Tag as string;
        ReplyText.Text = "Replying: " + _replyTo;
        ReplyBanner.Visibility = Visibility.Visible;
        Composer.Focus(FocusState.Programmatic);
    }

    private void CancelReply_Click(object sender, RoutedEventArgs e)
    { _replyTo = null; ReplyBanner.Visibility = Visibility.Collapsed; }

    private void React_Click(object sender, RoutedEventArgs e) =>
        Status.Text = $"reaction added to {(sender as Button)?.Tag} (mock)";

    private void Attach_Click(object sender, RoutedEventArgs e) =>
        Status.Text = "attach: multi-upload + caption in one message (mock picker)";

    private void Send_Click(object sender, RoutedEventArgs e) => Send();
    private void Composer_KeyDown(object sender, KeyRoutedEventArgs e)
    { if (e.Key == VirtualKey.Enter) Send(); }

    private void Send()
    {
        if (string.IsNullOrWhiteSpace(Composer.Text)) return;
        _messages.Add(new Soak.Row("you · now", Composer.Text, null)
            { Reply = _replyTo == null ? "" : "↩ " + _replyTo });
        Composer.Text = "";
        CancelReply_Click(this, new RoutedEventArgs());
        Timeline.ScrollIntoView(_messages[^1]);
    }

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

    private void Inbox_Click(object sender, RoutedEventArgs e) => ShowPanel("Inbox", new UIElement[]
    {
        Text("@you in #general — alice mentioned you"),
        Text("Reply in #media — bob replied to your photo"),
        Text("Thread in #dev — 4 new replies"),
    });

    private void Search_Click(object sender, RoutedEventArgs e)
    {
        var box = new TextBox { PlaceholderText = "Search all rooms" };
        var results = new StackPanel { Spacing = 6 };
        box.TextChanged += (_, _) =>
        {
            results.Children.Clear();
            foreach (var m in _messages.Where(m =>
                m.Body.Contains(box.Text, StringComparison.OrdinalIgnoreCase)).Take(10))
                results.Children.Add(Text($"{m.Header}: {m.Body}"));
        };
        ShowPanel("Search", new UIElement[] { box, results });
    }

    private void Settings_Click(object sender, RoutedEventArgs e) => ShowPanel("Settings", new UIElement[]
    {
        Text("Account: @you:example.org (mock)"),
        Text("Sliding sync: required"),
        Text("Notifications: mentions + replies"),
        Text("Media: thumbnails at display size, originals on tap"),
        new ToggleSwitch { Header = "Invisible presence", IsOn = false },
        new ToggleSwitch { Header = "Read receipts", IsOn = true },
    });

    private void Call_Click(object sender, RoutedEventArgs e)
    {
        var body = new List<UIElement> { Text("Multiview — per-participant + per-stream volume") };
        foreach (var name in new[] { "alice (camera)", "bob (camera)", "carol (screen share)", "dave (camera)" })
        {
            body.Add(Text(name));
            var slider = new Slider { Minimum = 0, Maximum = 200, Value = 100 };
            var label = Text("100%");
            slider.ValueChanged += (_, args) => label.Text = $"{args.NewValue:0}%";
            body.Add(slider); body.Add(label);
        }
        body.Add(new Button { Content = "Join call (mock)" });
        ShowPanel("Call", body);
    }

    private void Soak_Click(object sender, RoutedEventArgs e)
    {
        var dir = Soak.FixtureDir();
        if (dir == null) { Status.Text = "No media-fixture/ beside exe (or MATRIX_FIXTURE)"; return; }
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
