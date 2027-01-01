using System.Text.Json;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Elephano;

// Media soak: external synthetic fixture (spikes/media-fixture).
// Place fixture folder (manifest.json + thumbs/) beside exe as
// "media-fixture/", or set MATRIX_FIXTURE to its path.
public static class Soak
{
    public sealed partial record Row(string Header, string Body, BitmapImage? Thumb)
    {
        public string Reply { get; init; } = "";
        public string Reactions { get; init; } = "";
        public Microsoft.UI.Xaml.Visibility ReplyVisibility =>
            string.IsNullOrEmpty(Reply) ? Microsoft.UI.Xaml.Visibility.Collapsed
                                        : Microsoft.UI.Xaml.Visibility.Visible;
    }

    public static string? FixtureDir()
    {
        var env = Environment.GetEnvironmentVariable("MATRIX_FIXTURE");
        foreach (var c in new[] { env,
            Path.Combine(AppContext.BaseDirectory, "media-fixture"),
            Path.Combine(Directory.GetCurrentDirectory(), "media-fixture"),
            Path.Combine(Directory.GetCurrentDirectory(), "spikes/media-fixture/out") })
            if (!string.IsNullOrEmpty(c) && File.Exists(Path.Combine(c, "manifest.json")))
                return c;
        return null;
    }

    // Rows built per room on switch so BitmapImages from prior rooms
    // are released; decode capped at 440px wide (display size).
    public static (List<string> Rooms, Dictionary<string, List<(string, string, string?)>> Raw)
        Load(string dir)
    {
        using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(dir, "manifest.json")));
        var rooms = new List<string>();
        foreach (var r in doc.RootElement.GetProperty("rooms").EnumerateArray())
            rooms.Add(r.GetProperty("room_id").GetString()!);
        var raw = new Dictionary<string, List<(string, string, string?)>>();
        foreach (var m in doc.RootElement.GetProperty("messages").EnumerateArray())
        {
            var room = m.GetProperty("room_id").GetString()!;
            if (!raw.TryGetValue(room, out var list)) raw[room] = list = new();
            var type = m.GetProperty("type").GetString();
            string? thumb = m.TryGetProperty("thumbnail", out var t)
                ? Path.Combine(dir, t.GetString()!) : null;
            var body = type == "text" ? m.GetProperty("body").GetString()!
                : $"[{type}] " + (m.TryGetProperty("caption", out var cap) ? cap.GetString() : "");
            list.Add((m.GetProperty("sender").GetString()!, body, thumb));
        }
        return (rooms, raw);
    }

    public static List<Row> RowsFor(List<(string, string, string?)> raw) => raw.Select(r =>
        new Row(r.Item1, r.Item2, r.Item3 == null ? null
            : new BitmapImage(new Uri(r.Item3)) { DecodePixelWidth = 440 })).ToList();
}
