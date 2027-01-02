using System.Text.Json;
using Elephano;

// Fixture runner for the sliding-sync parser. The payload in
// sync-fixture.json carries the shapes behind the recurring
// "requires an element of type 'Object', but the target element
// has type 'String'" sync banner: string-form receipts
// (user -> "$event" and kind -> "$event") beside the spec
// object form, plus poison string entries in rooms, required
// state, timeline, and presence. One malformed entry must skip,
// never kill the whole sync round. Threads/gallery assertions
// pin that the good events still land.
int failures = 0;
void Check(bool ok, string name)
{
    Console.WriteLine((ok ? "ok   " : "FAIL ") + name);
    if (!ok) failures++;
}

var path = Path.Combine(AppContext.BaseDirectory, "sync-fixture.json");
var root = JsonDocument.Parse(File.ReadAllText(path)).RootElement;
var client = new MatrixClient();
List<string> changed;
try
{
    changed = client.ApplySync(root);
}
catch (Exception ex)
{
    Console.WriteLine($"FAIL ApplySync threw: {ex.GetType().Name}: {ex.Message}");
    return 1;
}
Check(changed.Contains("!room:example.org"), "sync round completes, room reported changed");
Check(client.Rooms.TryGetValue("!room:example.org", out var room), "fixture room exists");
if (room == null) return 1;
Check(room.Name == "Fixture room", "room name parsed");
Check(room.Timeline.Any(e => e.Id == "$root"), "thread root in timeline");
Check(room.Timeline.FirstOrDefault(e => e.Id == "$reply")?.ThreadRootId == "$root",
    "thread reply carries root id (threads panel)");
Check(room.Timeline.Any(e => e.Id == "$image" && e.MediaMxc == "mxc://example.org/photo"),
    "image event with media mxc (gallery)");
Check(room.Timeline.Any(e => e.Id == "$poison-mentions"),
    "string m.mentions event still lands as a message");
Check(room.Timeline.All(e => e.Id != "$poison-content"),
    "string-content event skipped, no blank row");
Check(room.ReceiptsByEvent.TryGetValue("$image", out var alice)
    && alice.Contains("@alice:example.org"), "object-form receipt recorded");
Check(room.ReceiptsByEvent.TryGetValue("$root", out var bob)
    && bob.Contains("@bob:example.org"), "kind-as-string receipt recorded");
Check(room.ReceiptsByEvent.TryGetValue("$reply", out var carol)
    && carol.Contains("@carol:example.org"), "user-as-string receipt recorded");
Check(client.Presence.TryGetValue("@alice:example.org", out var pres)
    && pres.State == "online" && pres.StatusMsg == "here", "presence parsed");
Check(client.Presence.TryGetValue("@carol:example.org", out var carolPres)
    && carolPres.State == "offline", "object-form presence fields degrade, not throw");

// Second round: delta with only poison must also complete, so
// the banner cannot recur every retry.
var delta = JsonDocument.Parse(
    """{"pos":"fixture-pos-2","extensions":{"receipts":{"rooms":{"!room:example.org":{"@alice:example.org":"$root"}}}}}""")
    .RootElement;
try
{
    client.ApplySync(delta);
    Check(room.ReceiptsByEvent.TryGetValue("$root", out var moved)
        && moved.Contains("@alice:example.org")
        && !(room.ReceiptsByEvent.TryGetValue("$image", out var old)
            && old.Contains("@alice:example.org")),
        "receipt delta moves the user");
}
catch (Exception ex)
{
    Check(false, $"delta ApplySync threw: {ex.Message}");
}

Console.WriteLine(failures == 0 ? "all fixture checks passed"
    : $"{failures} fixture check(s) failed");
return failures == 0 ? 0 : 1;

namespace Windows.System
{
    // Matrix.cs falls back to the WinRT launcher for SSO on
    // desktop/Windows heads; the fixture runner never logs in,
    // it only needs the symbol to link Matrix.cs standalone.
    public static class Launcher
    {
        public static Task<bool> LaunchUriAsync(Uri uri) =>
            Task.FromResult(false);
    }
}
