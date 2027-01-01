using Microsoft.UI.Xaml;

namespace Elephano;

public sealed partial class MainPage : Page
{
    private List<string>? _rooms;
    private Dictionary<string, List<(string, string, string?)>>? _raw;
    private int _roomIdx, _index, _steps;

    public MainPage()
    {
        this.InitializeComponent();
        var dir = Soak.FixtureDir();
        if (dir != null)
        {
            (_rooms, _raw) = Soak.Load(dir);
            ShowRoom(0);
        }
        else
        {
            Status.Text = "No media-fixture/ beside exe (or MATRIX_FIXTURE); text timeline";
            Timeline.ItemsSource = Enumerable.Range(0, 10_000)
                .Select(i => new Soak.Row($"user{i % 50}  12:{i % 60:00}",
                    string.Join(' ', Enumerable.Repeat($"message {i} body text", 1 + i % 4)), null))
                .ToList();
        }
        // Auto-scroll soak: step through rows, cycle rooms.
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(400) };
        timer.Tick += (_, _) =>
        {
            if (Timeline.ItemsSource is not System.Collections.IList items || items.Count == 0) return;
            _index = Math.Min(_index + 3, items.Count - 1);
            Timeline.ScrollIntoView(items[_index]);
            if (++_steps >= 40 && _rooms != null)
            {
                _steps = 0; _index = 0; ShowRoom((_roomIdx + 1) % _rooms.Count);
            }
            else if (_index >= items.Count - 1) _index = 0;
        };
        timer.Start();
    }

    private void ShowRoom(int idx)
    {
        _roomIdx = idx;
        var rows = Soak.RowsFor(_raw![_rooms![idx]]);
        Timeline.ItemsSource = rows;
        Status.Text = $"SOAK room {idx + 1}/{_rooms.Count} {_rooms[idx]} rows={rows.Count}";
    }
}
