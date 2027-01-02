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

// PC retest batch: markdown display, call-line collapse,
// edit canonical id, poison top-level shapes.
Check(room.Timeline.FirstOrDefault(e => e.Id == "$markdown")?.Body
        == "see the lamp (https://example.org/lamp) now code",
    "markdown link/bold/code stripped for display");
Check(MatrixClient.StripMarkdown("**bold** and snake_case_name")
        == "bold and snake_case_name",
    "StripMarkdown keeps snake_case");
var callLines = MatrixClient.CollapseCallLines(room.Timeline)
    .Where(e => e.SystemLabel?.Contains("the call") == true).ToList();
Check(callLines.Count == 2
        && callLines[0].Id == "$calljoin0"
        && callLines[1].Id == "$callleave",
    "duplicate call joins collapse to join+leave");
var edit = room.Timeline.FirstOrDefault(e => e.Id == "$edit");
Check(edit != null && MatrixClient.CanonicalEventId(edit) == "$markdown"
        && edit.Body == "edited lamp",
    "edit canonicalizes to original (inbox/search dedupe)");

// Poison top-level shapes must not throw or empty the rooms:
// extensions/rooms/presence as strings, receipts room as array.
try
{
    client.ApplySync(JsonDocument.Parse(
        """{"pos":"fixture-pos-3","rooms":"poison","extensions":"poison","presence":"poison"}""")
        .RootElement);
    client.ApplySync(JsonDocument.Parse(
        """{"extensions":{"receipts":{"rooms":{"!room:example.org":[1,2]}}},"presence":{"events":"poison"}}""")
        .RootElement);
    Check(client.Rooms.ContainsKey("!room:example.org")
            && room.Timeline.Count > 0,
        "poison sync shapes keep existing rooms");
}
catch (Exception ex)
{
    Check(false, $"poison sync shapes threw: {ex.Message}");
}


// ---- MatrixRTC listen-only ----
JsonElement J(string json) => JsonDocument.Parse(json).RootElement;
long now = 1_800_000_000_000;
var v1 = MatrixClient.ParseTransports(J(
    """{"transports":[{"type":"m.livekit","url":"wss://sfu.example.org"}]}"""));
Check(v1.Count == 1 && v1[0].SfuUrl == "wss://sfu.example.org",
    "rtc/transports v1 m.livekit parsed");
var unstable = MatrixClient.ParseTransports(J(
    """{"rtc_transports":[{"type":"livekit","livekit_service_url":"https://rtc.example.org/livekit/jwt"}]}"""));
Check(unstable.Count == 1
        && unstable[0].ServiceUrl == "https://rtc.example.org/livekit/jwt",
    "unstable rtc_transports livekit_service_url parsed");
var foci = MatrixClient.ParseTransports(J(
    """{"org.matrix.msc4143.rtc_foci":[{"type":"livekit","livekit_service_url":"https://a.example.org"},{"type":"livekit","livekit_service_url":"https://a.example.org"}]}"""));
Check(foci.Count == 1, "well-known rtc_foci parsed + deduped");
var fociObj = MatrixClient.ParseTransports(J(
    """{"org.matrix.msc4143.rtc_foci":{"type":"livekit","livekit_service_url":"https://a.example.org"}}"""));
Check(fociObj.Count == 1, "well-known rtc_foci single object parsed");
var poison = MatrixClient.ParseTransports(J(
    """{"transports":[{"type":"livekit","livekit_service_url":"http://evil.example.org"},{"type":"m.livekit","url":"wss://user:pass@sfu.example.org"},{"type":"other","url":"wss://x.example.org"},"junk",{"type":"m.livekit","url":"ws://127.0.0.1:7880"}]}"""));
Check(poison.Count == 1 && poison[0].SfuUrl == "ws://127.0.0.1:7880",
    "poison transports skipped (http, credentials, unknown), loopback ws kept");

var legacy = MatrixClient.ParseCallMemberEvent(J(
    $$$"""{"type":"org.matrix.msc3401.call.member","sender":"@alice:example.org","state_key":"_@alice:example.org_DEV_m.call","origin_server_ts":{{{now}}},"content":{"application":"m.call","call_id":"","scope":"m.room","device_id":"DEV","membershipID":"@alice:example.org:DEV","expires":14400000,"m.call.intent":"video","focus_active":{"type":"livekit","focus_selection":"multi_sfu"},"foci_preferred":[{"type":"livekit","livekit_service_url":"https://rtc.example.org/jwt","livekit_alias":"!r:example.org"}]}}"""),
    now);
Check(legacy != null && legacy.Identity == "@alice:example.org:DEV"
        && legacy.Transports.Count == 1 && !legacy.Sticky,
    "legacy call.member parsed with focus + identity");
Check(MatrixClient.ParseCallMemberEvent(J(
        """{"type":"org.matrix.msc3401.call.member","sender":"@alice:example.org","origin_server_ts":1,"content":{}}"""),
        now) == null,
    "legacy empty content = left");
Check(MatrixClient.ParseCallMemberEvent(J(
        $$$"""{"type":"org.matrix.msc3401.call.member","sender":"@alice:example.org","origin_server_ts":{{{now - 20_000_000}}},"content":{"application":"m.call","call_id":"","device_id":"DEV","expires":14400000}}"""),
        now) == null,
    "legacy expired membership ignored");
var memberships = MatrixClient.ParseCallMemberEvent(J(
    $$$"""{"type":"m.call.member","sender":"@bob:example.org","origin_server_ts":{{{now}}},"content":{"memberships":[{"application":"m.call","call_id":"","device_id":"B1","expires":14400000,"foci_preferred":[{"type":"livekit","livekit_service_url":"https://rtc.example.org"}]}]}}"""),
    now);
Check(memberships?.DeviceId == "B1", "memberships[] form parsed");

var sticky = MatrixClient.ParseCallMemberEvent(J(
    $$$"""{"type":"m.rtc.member","sender":"@carol:example.org","origin_server_ts":{{{now}}},"sticky":{"duration_ms":3600000},"unsigned":{"sticky_duration_remaining_ms":3000000},"content":{"slot_id":"m.call#room","member":{"id":"abc123","membership":"join"},"application":{"type":"m.call","intent":"m.video"},"transports":{"published":[{"type":"m.livekit","url":"wss://sfu.example.org"}],"can_subscribe":["m.livekit"]},"sticky_key":"abc123"}}"""),
    now);
Check(sticky != null && sticky.Sticky
        && sticky.Transports[0].SfuUrl == "wss://sfu.example.org"
        && sticky.ExpiresAtMs == now + 3_000_000,
    "sticky m.rtc.member parsed, remaining TTL authoritative");
Check(sticky!.Identity
        == MatrixClient.LiveKitIdentity("@carol:example.org", "abc123")
        && sticky.Identity.Length == 43
        && !sticky.Identity.Contains('='),
    "sticky LiveKit identity is unpadded base64 sha256");
Check(MatrixClient.ParseCallMemberEvent(J(
        """{"type":"m.rtc.member","sender":"@carol:example.org","content":{"slot_id":"m.call#room","member":{"id":"abc123","membership":"leave"},"sticky_key":"abc123"}}"""),
        now) == null,
    "sticky leave = not a member");

var legacyBody = J(MatrixClient.BuildLegacyMembership(
    "@me:example.org", "MYDEV", "!r:example.org",
    new RtcTransport("livekit", "https://rtc.example.org/jwt", null)));
Check(legacyBody.GetProperty("membershipID").GetString()
        == "@me:example.org:MYDEV"
        && legacyBody.GetProperty("m.call.intent").GetString() == "audio"
        && legacyBody.GetProperty("foci_preferred")[0]
            .GetProperty("livekit_service_url").GetString()
            == "https://rtc.example.org/jwt",
    "legacy join content: listen intent + focus");
var stickyBody = J(MatrixClient.BuildStickyMembership("mid1", join: true));
Check(stickyBody.GetProperty("transports")
        .GetProperty("published").GetArrayLength() == 0
        && stickyBody.GetProperty("sticky_key").GetString() == "mid1",
    "sticky join content: publishes nothing, can_subscribe only");
Check(MatrixClient.LegacyStateKey("@me:example.org", "MYDEV")
        == "_@me:example.org_MYDEV_m.call", "legacy state key shape");
Check(MatrixClient.ClampVolume(2) == 1 && MatrixClient.ClampVolume(-1) == 0
        && MatrixClient.ClampVolume(double.NaN) == 1,
    "volume clamped 0..1, NaN = full");

var targets = MatrixClient.SfuTargets(
    new[] { legacy!, sticky },
    new[] { new RtcTransport("livekit",
        "https://rtc.example.org/jwt", null) });
Check(targets.Count == 2, "SFU targets deduped across members+discovery");

var html = CallPage.Html("/*sdk*/");
Check(html.Contains("getUserMedia = deny")
        && html.Contains("getDisplayMedia")
        && html.Contains("autoSubscribe: true")
        && html.Contains("setVolume")
        && !html.Contains("setMicrophoneEnabled")
        && !html.Contains("setCameraEnabled")
        && !html.Contains("setScreenShareEnabled")
        && !html.Contains("publishTrack"),
    "call page: capture denied, subscribe-only, per-track volume, no publish calls");
Check(html.Contains("Screenshare audio")
        && html.Contains("stereo"),
    "call page: screenshare audio labelled, stereo kept");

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
