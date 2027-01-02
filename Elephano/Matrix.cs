using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Elephano;

// Real Matrix core, C# HTTP: MAS OIDC (MSC2965) + simplified sliding
// sync (MSC4186, unstable endpoint deployed form). Read-only by
// design for now: no send endpoints are called anywhere.
public sealed class MatrixSession
{
    // Properties, not fields: JsonSerializer ignores fields by
    // default, which saved "{}" and broke session restore.
    public string Homeserver { get; set; } = "https://matrix-client.matrix.org";
    public string Issuer { get; set; } = "";
    public string ClientId { get; set; } = "";
    public string AccessToken { get; set; } = "";
    public string RefreshToken { get; set; } = "";
    public string UserId { get; set; } = "";
    public string DeviceId { get; set; } = "";
    public string ToJson() => JsonSerializer.Serialize(this);
    public static MatrixSession? FromJson(string s) =>
        JsonSerializer.Deserialize<MatrixSession>(s);
}

// Token storage: Windows Credential Locker; elsewhere app-private file
// (Android sandbox / desktop user profile, chmod 600 where supported).
public static class TokenStore
{
    private static string FilePath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Elephano", "session.json");
    public static void Save(MatrixSession s)
    {
#if WINDOWS
        var vault = new Windows.Security.Credentials.PasswordVault();
        try { vault.Remove(vault.Retrieve("Elephano", "session")); } catch { }
        vault.Add(new Windows.Security.Credentials.PasswordCredential(
            "Elephano", "session", s.ToJson()));
#else
        Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
        File.WriteAllText(FilePath, s.ToJson());
        try { File.SetUnixFileMode(FilePath, UnixFileMode.UserRead | UnixFileMode.UserWrite); } catch { }
#endif
    }
    public static MatrixSession? Load()
    {
        try
        {
#if WINDOWS
            var vault = new Windows.Security.Credentials.PasswordVault();
            var c = vault.Retrieve("Elephano", "session"); c.RetrievePassword();
            return MatrixSession.FromJson(c.Password);
#else
            return File.Exists(FilePath) ? MatrixSession.FromJson(File.ReadAllText(FilePath)) : null;
#endif
        }
        catch { return null; }
    }
    public static void Clear()
    {
#if WINDOWS
        try { var v = new Windows.Security.Credentials.PasswordVault();
              v.Remove(v.Retrieve("Elephano", "session")); } catch { }
#else
        try { File.Delete(FilePath); } catch { }
#endif
    }
}

public sealed record MatrixEvent(string Id, string Sender, string Type, string Body,
    string? Mxc, long Ts, string? ReplyTo, string? RelatesTo, string? ReactionKey,
    string? MsgType = null, string? MediaMxc = null,
    string? RoomId = null, bool MentionsMe = false);
public sealed class MatrixRoom
{
    public string Id = "", Name = "", Topic = "", AvatarMxc = "";
    public int NotificationCount, HighlightCount;
    public bool Encrypted;
    // Sticky: room type is immutable, and some subspaces
    // (JuiceMC) carry no `type: m.space` in m.room.create —
    // they are only recognizable from hierarchy room_type /
    // children_state, from carrying m.space.child state, or
    // from fetching the child's own hierarchy/state. Once any
    // of those says space, a later untyped sync/hierarchy
    // payload must not demote it to an ordinary room.
    public bool IsSpace;
    // Seen in sliding sync (joined). Hierarchy/search may add
    // unjoined rooms; those show inside their space, not Home.
    public bool Joined;
    public string Alias = "";
    // Direct children of a space: child room id -> m.space.child
    // "order" hint (lexicographic, may be empty).
    public Dictionary<string, string> Children = new();
    // Eleflant parity: children present = space even before the
    // m.room.create type lands.
    public bool IsSpaceRoom => IsSpace || Children.Count > 0;
    public List<MatrixEvent> Timeline = new();
    // m.room.pinned_events state: event ids in pinned order
    // (newest pin last, per spec append convention).
    public List<string> PinnedEventIds = new();
    public string? ReadReceiptEventId;
    public string? PrevBatch;
    public long LastTs;
}

public sealed class MatrixClient
{
    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(40) };
    public MatrixSession Session { get; private set; } = new();
    public Dictionary<string, MatrixRoom> Rooms { get; } = new();
    // Sender avatar mxc by user id, from m.room.member state
    // ($LAZY required_state + timeline member events).
    public Dictionary<string, string> UserAvatars { get; } = new();
    private string? _pos;
    private string? _subscribed;
    private string? _subscribedSpace;
    // Bounded child-classification cache: room id -> (isSpace,
    // when checked), FIFO-evicted at ClassifyCacheCap so a huge
    // space cannot grow it without bound or refetch per sync.
    // Positive results are sticky on the room itself; negative
    // results expire (ClassifyNegativeTtl) so a transient fetch
    // failure or a later state change can still classify.
    private const int ClassifyCacheCap = 256;
    private static readonly TimeSpan ClassifyNegativeTtl =
        TimeSpan.FromMinutes(5);
    private readonly Dictionary<string, (bool IsSpace, DateTime At)>
        _classifyCache = new();
    private readonly Queue<string> _classifyOrder = new();
    private readonly Dictionary<string, Task<bool>> _classifyInFlight =
        new();
    // At most 4 classification fetches at once, however many
    // unknown children a space has.
    private readonly SemaphoreSlim _classifyGate = new(4);

    private static string B64Url(byte[] b) =>
        Convert.ToBase64String(b).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    // Homeserver discovery: bare name or URL -> base_url via
    // .well-known/matrix/client; input may already be the base URL.
    private async Task<string> DiscoverHomeserverAsync(string serverName,
        CancellationToken ct)
    {
        var hs = serverName.Trim().TrimEnd('/');
        if (hs.Length == 0) throw new InvalidOperationException("Enter a homeserver.");
        if (!hs.StartsWith("http", StringComparison.OrdinalIgnoreCase)) hs = "https://" + hs;
        try
        {
            var wk = JsonDocument.Parse(await _http.GetStringAsync(
                hs + "/.well-known/matrix/client", ct)).RootElement;
            hs = wk.GetProperty("m.homeserver").GetProperty("base_url").GetString()!.TrimEnd('/');
        }
        catch (OperationCanceledException) { throw; }
        catch { /* hs may already be base url */ }
        Session.Homeserver = hs;
        return hs;
    }

    // ---- Username/password login (m.login.password) ----
    public async Task LoginPasswordAsync(string serverName, string username,
        string password, Action<string> status, CancellationToken ct)
    {
        username = username.Trim();
        if (username.Length == 0) throw new InvalidOperationException("Enter a username.");
        if (password.Length == 0) throw new InvalidOperationException("Enter a password.");
        // Full MXID @user:server with untouched homeserver field: discover
        // from the MXID's server part.
        if (username.StartsWith('@') && username.Contains(':')
            && serverName.Trim() is "" or "matrix.org")
            serverName = username[(username.IndexOf(':') + 1)..];
        status("Finding homeserver…");
        var hs = await DiscoverHomeserverAsync(serverName, ct);

        // Check the server actually offers password login (some are SSO-only).
        try
        {
            var flows = JsonDocument.Parse(await _http.GetStringAsync(
                hs + "/_matrix/client/v3/login", ct)).RootElement;
            var types = flows.GetProperty("flows").EnumerateArray()
                .Select(f => f.GetProperty("type").GetString()).ToList();
            if (!types.Contains("m.login.password"))
                throw new InvalidOperationException(
                    "This homeserver does not offer username/password login. Use SSO.");
        }
        catch (OperationCanceledException) { throw; }
        catch (InvalidOperationException) { throw; }
        catch { /* flow check best-effort; login attempt decides */ }

        status("Signing in…");
        var body = JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["type"] = "m.login.password",
            ["identifier"] = new Dictionary<string, object>
            { ["type"] = "m.id.user", ["user"] = username },
            ["password"] = password,
            ["initial_device_display_name"] = "Elephano",
        });
        var resp = await _http.PostAsync(hs + "/_matrix/client/v3/login",
            new StringContent(body, Encoding.UTF8, "application/json"), ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
        {
            string detail = text;
            try
            {
                var err = JsonDocument.Parse(text).RootElement;
                var code = err.TryGetProperty("errcode", out var c) ? c.GetString() : null;
                var msg = err.TryGetProperty("error", out var m) ? m.GetString() : null;
                detail = code switch
                {
                    "M_FORBIDDEN" => "Invalid username or password.",
                    "M_USER_DEACTIVATED" => "This account has been deactivated.",
                    "M_LIMIT_EXCEEDED" => "Too many attempts. Wait and try again.",
                    _ => msg ?? text,
                };
            }
            catch { }
            throw new InvalidOperationException(detail);
        }
        var j = JsonDocument.Parse(text).RootElement;
        Session = new MatrixSession
        {
            Homeserver = hs,
            AccessToken = j.GetProperty("access_token").GetString()!,
            UserId = j.GetProperty("user_id").GetString()!,
            DeviceId = j.TryGetProperty("device_id", out var d) ? d.GetString() ?? "" : "",
            RefreshToken = j.TryGetProperty("refresh_token", out var r) ? r.GetString() ?? "" : "",
        };
        TokenStore.Save(Session);
    }

    // ---- OIDC login (authorization code + PKCE, dynamic registration) ----
    public async Task LoginSsoAsync(string serverName, Action<string> status,
        CancellationToken ct)
    {
        var hs = await DiscoverHomeserverAsync(serverName, ct);
        var meta = JsonDocument.Parse(await _http.GetStringAsync(
            hs + "/_matrix/client/v1/auth_metadata", ct)).RootElement;
        Session.Issuer = meta.GetProperty("issuer").GetString()!;
        var authEp = meta.GetProperty("authorization_endpoint").GetString()!;
        var tokenEp = meta.GetProperty("token_endpoint").GetString()!;
        var regEp = meta.GetProperty("registration_endpoint").GetString()!;

        Session.DeviceId = "ELEPHANO" + B64Url(RandomNumberGenerator.GetBytes(6)).ToUpperInvariant()[..8];

        // Loopback redirect on desktop/windows; custom scheme on Android.
        string redirect; HttpListener? listener = null;
#if __ANDROID__
        redirect = "elephano://callback";
#else
        var port = 0;
        using (var probe = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0))
        { probe.Start(); port = ((IPEndPoint)probe.LocalEndpoint).Port; }
        redirect = $"http://127.0.0.1:{port}/callback";
        listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();
#endif
        status("Registering client…");
        var regBody = JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["client_name"] = "Elephano",
            ["client_uri"] = "https://github.com/MLG-SERBUR/matrix-client",
            ["redirect_uris"] = new[] { redirect },
            ["grant_types"] = new[] { "authorization_code", "refresh_token" },
            ["response_types"] = new[] { "code" },
            ["token_endpoint_auth_method"] = "none",
            ["application_type"] = "native",
        });
        var regResp = await _http.PostAsync(regEp,
            new StringContent(regBody, Encoding.UTF8, "application/json"), ct);
        regResp.EnsureSuccessStatusCode();
        Session.ClientId = JsonDocument.Parse(await regResp.Content.ReadAsStringAsync(ct))
            .RootElement.GetProperty("client_id").GetString()!;

        var verifier = B64Url(RandomNumberGenerator.GetBytes(48));
        var challenge = B64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
        var state = B64Url(RandomNumberGenerator.GetBytes(16));
        var scope = $"openid urn:matrix:client:api:* urn:matrix:client:device:{Session.DeviceId}";
        var url = authEp + "?response_type=code"
            + "&client_id=" + Uri.EscapeDataString(Session.ClientId)
            + "&redirect_uri=" + Uri.EscapeDataString(redirect)
            + "&scope=" + Uri.EscapeDataString(scope)
            + "&state=" + state
            + "&code_challenge=" + challenge + "&code_challenge_method=S256";
        status("Opening browser for SSO…");
#if __ANDROID__
        await Windows.System.Launcher.LaunchUriAsync(new Uri(url));
        var callback = await AndroidCallback.WaitAsync(ct);
        var query = System.Web.HttpUtility.ParseQueryString(new Uri(callback).Query);
#else
        try { System.Diagnostics.Process.Start(
            new System.Diagnostics.ProcessStartInfo(url) { UseShellExecute = true }); }
        catch { await Windows.System.Launcher.LaunchUriAsync(new Uri(url)); }
        var ctx = await listener!.GetContextAsync().WaitAsync(ct);
        var query = ctx.Request.QueryString;
        var html = Encoding.UTF8.GetBytes(
            "<html><body><h2>Elephano signed in. You can close this tab.</h2></body></html>");
        ctx.Response.ContentType = "text/html";
        await ctx.Response.OutputStream.WriteAsync(html, ct);
        ctx.Response.Close(); listener.Stop();
#endif
        if (query["state"] != state) throw new InvalidOperationException("state mismatch");
        var code = query["code"] ?? throw new InvalidOperationException(
            "no code: " + (query["error"] ?? "unknown"));
        status("Exchanging code…");
        await TokenRequestAsync(tokenEp, new Dictionary<string, string>
        {
            ["grant_type"] = "authorization_code", ["code"] = code,
            ["redirect_uri"] = redirect, ["client_id"] = Session.ClientId,
            ["code_verifier"] = verifier,
        }, ct);
        await WhoAmIAsync(ct);
        TokenStore.Save(Session);
    }

    private async Task TokenRequestAsync(string tokenEp,
        Dictionary<string, string> form, CancellationToken ct)
    {
        var resp = await _http.PostAsync(tokenEp, new FormUrlEncodedContent(form), ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"token {resp.StatusCode}: {text}");
        var j = JsonDocument.Parse(text).RootElement;
        Session.AccessToken = j.GetProperty("access_token").GetString()!;
        if (j.TryGetProperty("refresh_token", out var r)) Session.RefreshToken = r.GetString() ?? "";
    }

    public bool Restore()
    {
        var s = TokenStore.Load();
        if (s == null || string.IsNullOrEmpty(s.AccessToken)) return false;
        Session = s; return true;
    }

    public async Task LogoutAsync()
    {
        try { await SendAsync(HttpMethod.Post, "/_matrix/client/v3/logout", null, default); }
        catch { }
        TokenStore.Clear();
        Session = new(); Rooms.Clear(); _pos = null;
        _classifyCache.Clear(); _classifyOrder.Clear();
        _classifyInFlight.Clear();
    }

    private async Task<HttpResponseMessage> SendAsync(HttpMethod method, string path,
        string? json, CancellationToken ct, bool retry = true)
    {
        using var req = new HttpRequestMessage(method, Session.Homeserver + path);
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Session.AccessToken);
        if (json != null) req.Content = new StringContent(json, Encoding.UTF8, "application/json");
        var resp = await _http.SendAsync(req, ct);
        if (resp.StatusCode == HttpStatusCode.Unauthorized && retry
            && !string.IsNullOrEmpty(Session.RefreshToken)
            && !string.IsNullOrEmpty(Session.ClientId))
        {
            var meta = JsonDocument.Parse(await _http.GetStringAsync(
                Session.Homeserver + "/_matrix/client/v1/auth_metadata", ct)).RootElement;
            await TokenRequestAsync(meta.GetProperty("token_endpoint").GetString()!,
                new() { ["grant_type"] = "refresh_token",
                        ["refresh_token"] = Session.RefreshToken,
                        ["client_id"] = Session.ClientId }, ct);
            TokenStore.Save(Session);
            return await SendAsync(method, path, json, ct, retry: false);
        }
        return resp;
    }

    public async Task WhoAmIAsync(CancellationToken ct)
    {
        var resp = await SendAsync(HttpMethod.Get, "/_matrix/client/v3/account/whoami", null, ct);
        resp.EnsureSuccessStatusCode();
        Session.UserId = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct))
            .RootElement.GetProperty("user_id").GetString()!;
    }

    public void Subscribe(string? roomId) => _subscribed = roomId;
    // Eleflant parity: subscribe the selected space too, so its
    // m.space.child state arrives even outside the list window.
    public void SubscribeSpace(string? spaceId) => _subscribedSpace = spaceId;

    // One sliding-sync round. Returns room ids that changed.
    public async Task<List<string>> SyncOnceAsync(CancellationToken ct)
    {
        // Simplified sliding sync (MSC4186): timeline_limit and
        // required_state are flat on the list. The old MSC3575
        // room_details nesting is rejected M_BAD_JSON by matrix.org.
        static string[][] RequiredState() => new[]
        {
            new[] { "m.room.name", "" }, new[] { "m.room.avatar", "" },
            new[] { "m.room.topic", "" }, new[] { "m.room.create", "" },
            new[] { "m.room.encryption", "" },
            new[] { "m.room.canonical_alias", "" },
            new[] { "m.room.pinned_events", "" },
            new[] { "m.space.child", "*" },
            new[] { "m.room.member", "$LAZY" },
        };
        var body = new Dictionary<string, object?>
        {
            ["conn_id"] = "elephano",
            ["lists"] = new Dictionary<string, object>
            {
                ["all"] = new Dictionary<string, object>
                {
                    ["ranges"] = new[] { new[] { 0, 199 } },
                    ["sort"] = new[] { "by_recency", "by_name" },
                    ["timeline_limit"] = 20,
                    ["required_state"] = RequiredState(),
                },
            },
            ["extensions"] = new Dictionary<string, object>
            {
                ["receipts"] = new Dictionary<string, object> { ["enabled"] = true },
            },
        };
        var subs = new Dictionary<string, object>();
        if (_subscribedSpace != null)
            subs[_subscribedSpace] = new Dictionary<string, object>
            {
                ["timeline_limit"] = 20,
                ["required_state"] = RequiredState(),
            };
        if (_subscribed != null)
            subs[_subscribed] = new Dictionary<string, object>
            {
                ["timeline_limit"] = 50,
                ["required_state"] = RequiredState(),
            };
        if (subs.Count > 0) body["room_subscriptions"] = subs;
        var path = "/_matrix/client/unstable/org.matrix.simplified_msc3575/sync"
            + (_pos == null ? "?timeout=0" : $"?pos={Uri.EscapeDataString(_pos)}&timeout=25000");
        var resp = await SendAsync(HttpMethod.Post, path, JsonSerializer.Serialize(body), ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"sync {resp.StatusCode}: {text[..Math.Min(300, text.Length)]}");
        var root = JsonDocument.Parse(text).RootElement;
        _pos = root.GetProperty("pos").GetString();
        var changed = new List<string>();
        if (root.TryGetProperty("rooms", out var rooms))
            foreach (var rp in rooms.EnumerateObject())
            {
                ApplyRoom(rp.Name, rp.Value);
                changed.Add(rp.Name);
            }
        if (root.TryGetProperty("extensions", out var ext)
            && ext.TryGetProperty("receipts", out var rec)
            && rec.TryGetProperty("rooms", out var recRooms))
            foreach (var rp in recRooms.EnumerateObject())
                if (Rooms.TryGetValue(rp.Name, out var room)
                    && rp.Value.TryGetProperty(Session.UserId, out var mine)
                    && mine.TryGetProperty("m.read", out var read)
                    && read.TryGetProperty("event_id", out var eid))
                    room.ReadReceiptEventId = eid.GetString();
        return changed;
    }

    private void ApplyRoom(string id, JsonElement r)
    {
        if (!Rooms.TryGetValue(id, out var room)) Rooms[id] = room = new MatrixRoom { Id = id };
        room.Joined = true;
        if (r.TryGetProperty("name", out var n) && n.ValueKind == JsonValueKind.String)
            room.Name = n.GetString()!;
        if (r.TryGetProperty("topic", out var tp) && tp.ValueKind == JsonValueKind.String)
            room.Topic = tp.GetString() ?? "";
        if (r.TryGetProperty("avatar", out var av) && av.ValueKind == JsonValueKind.String)
            room.AvatarMxc = av.GetString() ?? "";
        if (r.TryGetProperty("notification_count", out var nc)) room.NotificationCount = nc.GetInt32();
        if (r.TryGetProperty("highlight_count", out var hc)) room.HighlightCount = hc.GetInt32();
        if (r.TryGetProperty("required_state", out var state))
            foreach (var ev in state.EnumerateArray()) ApplyState(room, ev);
        if (string.IsNullOrEmpty(room.Name)) room.Name = id;
        if (r.TryGetProperty("prev_batch", out var pb) && pb.ValueKind == JsonValueKind.String)
            room.PrevBatch = pb.GetString();
        if (r.TryGetProperty("timeline", out var timeline))
        {
            // State events in the timeline (child added/removed,
            // rename, avatar, member) update the room too, in
            // timeline order so the latest wins (Eleflant parity).
            foreach (var ev in timeline.EnumerateArray())
                if (ev.TryGetProperty("state_key", out _)) ApplyState(room, ev);
            var initial = r.TryGetProperty("initial", out var ini) && ini.GetBoolean();
            var events = timeline.EnumerateArray().Select(ParseEvent)
                .Where(e => e != null).Cast<MatrixEvent>().ToList();
            if (initial) room.Timeline = events;
            else foreach (var e in events)
                if (room.Timeline.All(x => x.Id != e.Id)) room.Timeline.Add(e);
            room.Timeline = room.Timeline.OrderBy(e => e.Ts).ToList();
            if (room.Timeline.Count > 0) room.LastTs = room.Timeline[^1].Ts;
        }
    }

    private void ApplyState(MatrixRoom room, JsonElement ev)
    {
        if (!ev.TryGetProperty("type", out var tp)) return;
        var type = tp.GetString();
        var content = ev.TryGetProperty("content", out var c)
            && c.ValueKind == JsonValueKind.Object ? c : default;
        string? Str(string key) => content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        switch (type)
        {
            case "m.room.name":
                if (Str("name") is { } nm) room.Name = nm;
                break;
            case "m.room.avatar":
                // Empty/missing url = avatar removed; clear, don't
                // keep showing the old image.
                room.AvatarMxc = Str("url") ?? "";
                break;
            case "m.room.topic":
                room.Topic = Str("topic") ?? "";
                break;
            case "m.room.create":
                // Sticky (see MatrixRoom.IsSpace): an untyped
                // create must not demote a subspace hierarchy or
                // child classification already proved.
                if (Str("type") == "m.space") room.IsSpace = true;
                break;
            case "m.room.encryption":
                room.Encrypted = Str("algorithm") != null;
                break;
            case "m.room.canonical_alias":
                room.Alias = Str("alias") ?? "";
                if (string.IsNullOrEmpty(room.Name)) room.Name = room.Alias;
                break;
            case "m.room.pinned_events":
                // Empty/missing pinned = all unpinned; clear, don't
                // keep showing stale pins. Dedupe, keep pinned order.
                room.PinnedEventIds = content.ValueKind == JsonValueKind.Object
                    && content.TryGetProperty("pinned", out var pinned)
                    && pinned.ValueKind == JsonValueKind.Array
                    ? pinned.EnumerateArray()
                        .Where(p => p.ValueKind == JsonValueKind.String)
                        .Select(p => p.GetString()!)
                        .Where(id => id.Length > 0).Distinct().ToList()
                    : new List<string>();
                break;
            case "m.room.member":
                if (ev.TryGetProperty("state_key", out var mk)
                    && mk.GetString() is { Length: > 0 } userId)
                {
                    var avatar = Str("avatar_url");
                    if (!string.IsNullOrEmpty(avatar))
                        UserAvatars[userId] = avatar;
                    else UserAvatars.Remove(userId);
                }
                break;
            case "m.space.child":
                // Only spaces carry m.space.child state, so its
                // presence (sync required_state/timeline, hierarchy
                // children_state, or fetched child state) classifies
                // the room as a space even when m.room.create has
                // no type and every child was removed.
                room.IsSpace = true;
                if (ev.TryGetProperty("state_key", out var sk)
                    && sk.GetString() is { Length: > 0 } childId)
                {
                    // Empty content = child removed. A child with
                    // no `via` (suggested/order only) still counts:
                    // the state event proved the parent-child link,
                    // and dropping it hid JuiceMC's rooms/subspaces
                    // from the filter.
                    if (content.ValueKind == JsonValueKind.Object
                        && content.EnumerateObject().Any())
                        room.Children[childId] = Str("order") ?? "";
                    else room.Children.Remove(childId);
                }
                break;
        }
    }

    private MatrixEvent? ParseEvent(JsonElement ev)
    {
        var type = ev.GetProperty("type").GetString()!;
        var content = ev.TryGetProperty("content", out var c) ? c : default;
        string body = "", mxc = null!, mediaMxc = null!;
        string? msgtype = null;
        string? replyTo = null, relatesTo = null, reactionKey = null;
        bool mentionsMe = false;
        if (type == "m.room.message")
        {
            body = content.TryGetProperty("body", out var b) ? b.GetString() ?? "" : "";
            if (body.Length == 0 && ev.TryGetProperty("unsigned", out var un)
                && un.TryGetProperty("redacted_because", out _))
                body = "🗑 Message deleted";
            msgtype = content.TryGetProperty("msgtype", out var mt) ? mt.GetString() : null;
            if (content.TryGetProperty("url", out var u)) { mxc = u.GetString()!; mediaMxc = mxc; }
            // Videos/files: render info.thumbnail_url, not the media itself.
            if (msgtype != "m.image" && content.TryGetProperty("info", out var info)
                && info.TryGetProperty("thumbnail_url", out var tu))
                mxc = tu.GetString()!;
            if (content.TryGetProperty("m.relates_to", out var rel)
                && rel.TryGetProperty("m.in_reply_to", out var irt))
                replyTo = irt.GetProperty("event_id").GetString();
            if (content.TryGetProperty("m.mentions", out var men)
                && men.TryGetProperty("user_ids", out var uids))
                mentionsMe = uids.EnumerateArray().Any(u => u.GetString() == Session.UserId);
        }
        else if (type == "m.reaction")
        {
            if (content.TryGetProperty("m.relates_to", out var rel))
            {
                relatesTo = rel.TryGetProperty("event_id", out var e) ? e.GetString() : null;
                reactionKey = rel.TryGetProperty("key", out var k) ? k.GetString() : null;
            }
        }
        else if (type == "m.room.encrypted")
            body = "🔒 Encrypted message (decryption not yet supported)";
        else if (ev.TryGetProperty("unsigned", out var unsigned)
            && unsigned.TryGetProperty("redacted_because", out _))
            // Redacted pin target: keep a placeholder row instead of
            // dropping it, so the pins panel explains itself.
            body = "🗑 Message deleted";
        else return null;
        return new MatrixEvent(ev.GetProperty("event_id").GetString()!,
            ev.GetProperty("sender").GetString()!, type, body, mxc,
            ev.TryGetProperty("origin_server_ts", out var ts) ? ts.GetInt64() : 0,
            replyTo, relatesTo, reactionKey, msgtype, mediaMxc,
            ev.TryGetProperty("room_id", out var rid) ? rid.GetString() : null,
            mentionsMe);
    }


    private void MergeEvents(MatrixRoom room, IEnumerable<MatrixEvent> events)
    {
        foreach (var e in events)
            if (room.Timeline.All(x => x.Id != e.Id)) room.Timeline.Add(e);
        room.Timeline = room.Timeline.OrderBy(e => e.Ts).ToList();
        if (room.Timeline.Count > 0) room.LastTs = Math.Max(room.LastTs, room.Timeline[^1].Ts);
    }

    // Space children via /hierarchy: sliding sync only returns the
    // first 200 rooms by recency, so a space's rooms (and the space
    // itself) may be missing locally. No max_depth: server recurses
    // into subspaces. Populates name/avatar/topic/type for every
    // room in the hierarchy and every space's direct children
    // (children_state) with their order hints, so the client can
    // walk the tree recursively. Then classifies direct children
    // the payload left ambiguous (see ClassifyChildrenAsync), so
    // a nested subspace drills even when the parent hierarchy
    // omitted its room_type/children_state or its summary.
    public async Task<bool> LoadSpaceHierarchyAsync(MatrixRoom space,
        CancellationToken ct = default)
    {
        bool any = false;
        try
        {
            string? from = null;
            for (int page = 0; page < 10; page++)
            {
                var path = $"/_matrix/client/v1/rooms/{Uri.EscapeDataString(space.Id)}/hierarchy"
                    + "?limit=100"
                    + (from == null ? "" : $"&from={Uri.EscapeDataString(from)}");
                var resp = await SendAsync(HttpMethod.Get, path, null, ct);
                if (!resp.IsSuccessStatusCode) break;
                var root = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                if (root.TryGetProperty("rooms", out var arr))
                    foreach (var item in arr.EnumerateArray())
                        any |= ApplyHierarchyRoom(item) != null;
                from = root.TryGetProperty("next_batch", out var nb)
                    && nb.ValueKind == JsonValueKind.String ? nb.GetString() : null;
                if (string.IsNullOrEmpty(from)) break;
            }
        }
        catch (OperationCanceledException) { throw; }
        catch { /* classify from sync-known children below */ }
        any |= await ClassifyChildrenAsync(space, ct);
        return any;
    }

    // One /hierarchy rooms[] entry: summary fields plus sticky
    // classification — room_type m.space, or a children_state
    // carrying m.space.child entries (via ApplyState, which also
    // records the child links, via or no via). Neither demotes a
    // known space when absent: a nested subspace entry may omit
    // both. Returns the room, or null for a malformed entry.
    private MatrixRoom? ApplyHierarchyRoom(JsonElement item)
    {
        var id = item.TryGetProperty("room_id", out var rid)
            ? rid.GetString() : null;
        if (string.IsNullOrEmpty(id)) return null;
        if (!Rooms.TryGetValue(id, out var room))
            Rooms[id] = room = new MatrixRoom { Id = id };
        if (item.TryGetProperty("name", out var nm)
            && nm.GetString() is { Length: > 0 } name) room.Name = name;
        if (item.TryGetProperty("avatar_url", out var av)
            && av.GetString() is { Length: > 0 } avatar) room.AvatarMxc = avatar;
        if (item.TryGetProperty("topic", out var tp)
            && tp.GetString() is { Length: > 0 } topic) room.Topic = topic;
        if (item.TryGetProperty("canonical_alias", out var al)
            && al.GetString() is { Length: > 0 } alias) room.Alias = alias;
        if (item.TryGetProperty("room_type", out var rt)
            && rt.ValueKind == JsonValueKind.String
            && rt.GetString() == "m.space")
            room.IsSpace = true;
        if (string.IsNullOrEmpty(room.Name)) room.Name = id;
        if (item.TryGetProperty("children_state", out var children)
            && children.ValueKind == JsonValueKind.Array)
            foreach (var child in children.EnumerateArray())
                if (child.TryGetProperty("type", out var ctype)
                    && ctype.GetString() == "m.space.child")
                    ApplyState(room, child);
        return room;
    }

    // Classify a space's direct children that sync + parent
    // hierarchy left ambiguous: not yet known spaces, including
    // children with no local room object at all (summary omitted
    // from the parent payload). Each candidate gets its own
    // hierarchy/state fetched (ClassifyChildAsync) through the
    // bounded cache, so re-selecting a space or syncing again
    // does not refetch. At most ClassifyCacheCap candidates per
    // load, order hint then name; cached candidates are skipped,
    // so a larger space classifies the rest on later selections.
    // Returns true when any child is (now) a space or gained a
    // summary, i.e. the room list may need a rebuild.
    private async Task<bool> ClassifyChildrenAsync(MatrixRoom space,
        CancellationToken ct)
    {
        var candidates = space.Children
            .OrderBy(kv => kv.Value.Length > 0 ? kv.Value : "~",
                StringComparer.Ordinal)
            .ThenBy(kv => Rooms.TryGetValue(kv.Key, out var r)
                ? r.Name : kv.Key, StringComparer.OrdinalIgnoreCase)
            .Select(kv => kv.Key)
            .Where(id => id != space.Id
                && !(Rooms.TryGetValue(id, out var r) && r.IsSpaceRoom)
                && !ClassifyCacheFresh(id))
            .Take(ClassifyCacheCap)
            .ToList();
        if (candidates.Count == 0) return false;
        var placeholders = new HashSet<string>();
        foreach (var id in candidates)
            if (!Rooms.ContainsKey(id))
            {
                Rooms[id] = new MatrixRoom { Id = id, Name = id };
                placeholders.Add(id);
            }
        var results = await Task.WhenAll(candidates.Select(
            id => ClassifyChildAsync(Rooms[id], ct)));
        bool any = false;
        for (int i = 0; i < candidates.Count; i++)
        {
            if (!Rooms.TryGetValue(candidates[i], out var room)) continue;
            any |= results[i] || room.Name != room.Id;
            // A placeholder that stayed nameless and unclassified
            // (fetch refused, no summary anywhere) goes back to
            // hidden instead of showing a raw room id row; the
            // cache entry keeps it from refetching every load.
            // Never remove one sync claimed as joined meanwhile.
            if (placeholders.Contains(room.Id) && !room.IsSpaceRoom
                && !room.Joined && room.Name == room.Id)
                Rooms.Remove(room.Id);
        }
        return any;
    }

    private bool ClassifyCacheFresh(string id) =>
        _classifyCache.TryGetValue(id, out var hit)
        && (hit.IsSpace
            || DateTime.UtcNow - hit.At < ClassifyNegativeTtl);

    private void ClassifyCacheStore(string id, bool isSpace)
    {
        if (!_classifyCache.ContainsKey(id)) _classifyOrder.Enqueue(id);
        _classifyCache[id] = (isSpace, DateTime.UtcNow);
        while (_classifyCache.Count > ClassifyCacheCap
            && _classifyOrder.Count > 0)
            _classifyCache.Remove(_classifyOrder.Dequeue());
    }

    // Is this child a space? Fetch the child's own hierarchy
    // first (depth 1: room_type + children_state + direct child
    // summaries, works for world-readable unjoined subspaces);
    // if that is refused or inconclusive, fetch its state and
    // look for
    // m.room.create type m.space or any m.space.child event
    // (joined rooms; tombstones count). Best-effort: failures
    // classify as not-a-space for now and negative-cache briefly.
    // In-flight calls for the same room share one fetch.
    private Task<bool> ClassifyChildAsync(MatrixRoom room,
        CancellationToken ct)
    {
        if (room.IsSpaceRoom) return Task.FromResult(true);
        if (_classifyInFlight.TryGetValue(room.Id, out var running))
            return running;
        var task = ClassifyChildCoreAsync(room, ct);
        _classifyInFlight[room.Id] = task;
        _ = task.ContinueWith(_ => _classifyInFlight.Remove(room.Id),
            TaskScheduler.Default);
        return task;
    }

    private async Task<bool> ClassifyChildCoreAsync(MatrixRoom room,
        CancellationToken ct)
    {
        await _classifyGate.WaitAsync(ct);
        try
        {
            bool conclusive = false;
            try
            {
                var path = $"/_matrix/client/v1/rooms/{Uri.EscapeDataString(room.Id)}/hierarchy"
                    + "?limit=100&max_depth=1";
                var resp = await SendAsync(HttpMethod.Get, path, null, ct);
                if (resp.IsSuccessStatusCode)
                {
                    var root = JsonDocument.Parse(
                        await resp.Content.ReadAsStringAsync(ct)).RootElement;
                    if (root.TryGetProperty("rooms", out var arr))
                        foreach (var item in arr.EnumerateArray())
                            if (ApplyHierarchyRoom(item)?.Id == room.Id)
                                conclusive = true;
                }
            }
            catch (OperationCanceledException) { throw; }
            catch { /* state fallback below */ }
            if (!room.IsSpaceRoom)
            {
                // Cheap targeted check: m.room.create content
                // alone, in case hierarchy omitted room_type for
                // a typed space.
                try
                {
                    var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}/state/m.room.create/";
                    var resp = await SendAsync(HttpMethod.Get, path, null, ct);
                    if (resp.IsSuccessStatusCode)
                    {
                        var content = JsonDocument.Parse(
                            await resp.Content.ReadAsStringAsync(ct)).RootElement;
                        if (content.TryGetProperty("type", out var rt)
                            && rt.GetString() == "m.space")
                            room.IsSpace = true;
                    }
                }
                catch (OperationCanceledException) { throw; }
                catch { /* full-state fallback below */ }
            }
            if (!room.IsSpaceRoom && !conclusive)
            {
                try
                {
                    var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}/state";
                    var resp = await SendAsync(HttpMethod.Get, path, null, ct);
                    if (resp.IsSuccessStatusCode)
                    {
                        var root = JsonDocument.Parse(
                            await resp.Content.ReadAsStringAsync(ct)).RootElement;
                        if (root.ValueKind == JsonValueKind.Array)
                            foreach (var ev in root.EnumerateArray())
                            {
                                // Only classification/summary state;
                                // member events would flood avatars.
                                var type = ev.TryGetProperty("type", out var tp)
                                    ? tp.GetString() : null;
                                if (type is "m.room.create" or "m.space.child"
                                    or "m.room.name" or "m.room.avatar"
                                    or "m.room.topic"
                                    or "m.room.canonical_alias")
                                    ApplyState(room, ev);
                            }
                    }
                }
                catch (OperationCanceledException) { throw; }
                catch { /* not-a-space for now; negative cache */ }
            }
            if (string.IsNullOrEmpty(room.Name)) room.Name = room.Id;
            ClassifyCacheStore(room.Id, room.IsSpaceRoom);
            return room.IsSpaceRoom;
        }
        finally { _classifyGate.Release(); }
    }

    // Older history via /messages from the sliding-sync prev_batch.
    public async Task<int> LoadOlderAsync(MatrixRoom room, CancellationToken ct = default)
    {
        if (string.IsNullOrEmpty(room.PrevBatch)) return 0;
        var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}/messages"
            + $"?dir=b&from={Uri.EscapeDataString(room.PrevBatch)}&limit=50";
        var resp = await SendAsync(HttpMethod.Get, path, null, ct);
        if (!resp.IsSuccessStatusCode) return 0;
        var root = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct)).RootElement;
        var before = room.Timeline.Count;
        if (root.TryGetProperty("chunk", out var chunk))
            MergeEvents(room, chunk.EnumerateArray().Select(ParseEvent)
                .Where(e => e != null).Cast<MatrixEvent>());
        room.PrevBatch = root.TryGetProperty("end", out var end)
            && end.ValueKind == JsonValueKind.String ? end.GetString() : null;
        if (room.Timeline.Count == before) room.PrevBatch = null;
        return room.Timeline.Count - before;
    }

    // Make sure an event (inbox/search hit) is in the local timeline.
    public async Task<bool> EnsureEventAsync(MatrixRoom room, string eventId,
        CancellationToken ct = default)
    {
        if (room.Timeline.Any(e => e.Id == eventId)) return true;
        var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}"
            + $"/context/{Uri.EscapeDataString(eventId)}?limit=20";
        var resp = await SendAsync(HttpMethod.Get, path, null, ct);
        if (!resp.IsSuccessStatusCode) return false;
        var root = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct)).RootElement;
        var events = new List<MatrixEvent>();
        foreach (var key in new[] { "events_before", "events_after" })
            if (root.TryGetProperty(key, out var arr))
                events.AddRange(arr.EnumerateArray().Select(ParseEvent)
                    .Where(e => e != null).Cast<MatrixEvent>());
        if (root.TryGetProperty("event", out var ev)
            && (ParseEvent(ev) ?? PlaceholderEvent(ev)) is { } one)
            events.Add(one);
        MergeEvents(room, events);
        return room.Timeline.Any(e => e.Id == eventId);
    }

    // One event by id (pinned message not in the loaded timeline).
    // Read-only fetch; does not merge into the timeline — jumping
    // does that via EnsureEventAsync /context. Null = server could
    // not return it (deleted, no access, unknown id).
    public async Task<MatrixEvent?> GetEventAsync(MatrixRoom room,
        string eventId, CancellationToken ct = default)
    {
        var known = room.Timeline.FirstOrDefault(e => e.Id == eventId);
        if (known != null) return known;
        var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}"
            + $"/event/{Uri.EscapeDataString(eventId)}";
        var resp = await SendAsync(HttpMethod.Get, path, null, ct);
        if (!resp.IsSuccessStatusCode) return null;
        var ev = JsonDocument.Parse(
            await resp.Content.ReadAsStringAsync(ct)).RootElement;
        return ParseEvent(ev) ?? PlaceholderEvent(ev);
    }

    // Pinned state/non-message event: placeholder row so the pins
    // panel and jump target exist instead of vanishing.
    private MatrixEvent? PlaceholderEvent(JsonElement ev)
    {
        if (!ev.TryGetProperty("event_id", out var id)
            || id.GetString() is not { Length: > 0 } eventId) return null;
        var type = ev.TryGetProperty("type", out var t) ? t.GetString() : null;
        return new MatrixEvent(eventId,
            ev.TryGetProperty("sender", out var s) ? s.GetString() ?? "" : "",
            type ?? "", $"📌 Pinned event ({type ?? "unknown"})", null,
            ev.TryGetProperty("origin_server_ts", out var ts)
                && ts.ValueKind == JsonValueKind.Number ? ts.GetInt64() : 0,
            null, null, null, null, null,
            ev.TryGetProperty("room_id", out var rid) ? rid.GetString() : null);
    }

    // Sender avatar for someone outside the $LAZY member set (old
    // pinned message). Negative-cached as "" so the panel does not
    // refetch on every render; member state overwrites it later.
    public async Task<string> GetUserAvatarAsync(string userId,
        CancellationToken ct = default)
    {
        if (UserAvatars.TryGetValue(userId, out var known)) return known;
        string avatar = "";
        try
        {
            var resp = await SendAsync(HttpMethod.Get,
                $"/_matrix/client/v3/profile/{Uri.EscapeDataString(userId)}/avatar_url",
                null, ct);
            if (resp.IsSuccessStatusCode)
            {
                var j = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                if (j.TryGetProperty("avatar_url", out var a)
                    && a.ValueKind == JsonValueKind.String)
                    avatar = a.GetString() ?? "";
            }
        }
        catch { /* initial fallback */ }
        UserAvatars[userId] = avatar;
        return avatar;
    }

    public sealed record Notification(MatrixRoom Room, MatrixEvent Event,
        bool Read, long Ts, bool Highlight = false);
    public sealed record NotificationsPage(List<Notification> Items,
        string? NextToken);

    // Server notifications, Cinny-style unified inbox: All
    // (no `only`, every push-rule notification) or Highlights
    // (only=highlight, mentions). One page per call: pass the
    // previous page's NextToken as `from` to load more. Throws
    // on failure so the inbox can show an error banner over its
    // local fallback instead of silently looking empty.
    public async Task<NotificationsPage> NotificationsAsync(
        bool onlyHighlight, string? from = null,
        CancellationToken ct = default)
    {
        var path = "/_matrix/client/v3/notifications?limit=50"
            + (onlyHighlight ? "&only=highlight" : "")
            + (string.IsNullOrEmpty(from) ? ""
                : $"&from={Uri.EscapeDataString(from)}");
        var resp = await SendAsync(HttpMethod.Get, path, null, ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
        {
            string detail = text;
            try
            {
                var err = JsonDocument.Parse(text).RootElement;
                detail = err.TryGetProperty("error", out var m)
                    ? m.GetString() ?? text : text;
            }
            catch { }
            throw new InvalidOperationException(
                $"notifications {resp.StatusCode}: {detail}");
        }
        var root = JsonDocument.Parse(text).RootElement;
        var items = new List<Notification>();
        if (root.TryGetProperty("notifications", out var arr))
            foreach (var n in arr.EnumerateArray())
            {
                var roomId = n.TryGetProperty("room_id", out var r)
                    ? r.GetString() : null;
                if (roomId == null || !n.TryGetProperty("event", out var ev))
                    continue;
                if (!Rooms.TryGetValue(roomId, out var room))
                    Rooms[roomId] = room = new MatrixRoom { Id = roomId, Name = roomId };
                if (ParseEvent(ev) is not { } parsed) continue;
                bool read = n.TryGetProperty("read", out var rd)
                    && rd.ValueKind == JsonValueKind.True;
                long ts = n.TryGetProperty("ts", out var t)
                    && t.ValueKind == JsonValueKind.Number
                    ? t.GetInt64() : parsed.Ts;
                // Highlight = push actions set the highlight tweak.
                bool highlight = n.TryGetProperty("actions", out var acts)
                    && acts.ValueKind == JsonValueKind.Array
                    && acts.EnumerateArray().Any(a =>
                        a.ValueKind == JsonValueKind.Object
                        && a.TryGetProperty("set_tweak", out var tw)
                        && tw.GetString() == "highlight"
                        && !(a.TryGetProperty("value", out var v)
                            && v.ValueKind == JsonValueKind.False));
                items.Add(new Notification(room, parsed, read, ts,
                    highlight || onlyHighlight));
            }
        var next = root.TryGetProperty("next_token", out var nt)
            && nt.ValueKind == JsonValueKind.String ? nt.GetString() : null;
        // A token that repeats the one we just used would page
        // forever; treat it as the end.
        if (string.IsNullOrEmpty(next) || next == from) next = null;
        return new NotificationsPage(items, next);
    }

    // Server-side search across joined rooms; loaded-only was too narrow.
    public async Task<List<(MatrixRoom Room, MatrixEvent Event)>> SearchAsync(
        string term, CancellationToken ct = default)
    {
        var hits = new List<(MatrixRoom, MatrixEvent)>();
        var body = JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["search_categories"] = new Dictionary<string, object>
            {
                ["room_events"] = new Dictionary<string, object>
                {
                    ["search_term"] = term,
                    ["order_by"] = "recent",
                    ["filter"] = new Dictionary<string, object> { ["limit"] = 30 },
                },
            },
        });
        var resp = await SendAsync(HttpMethod.Post, "/_matrix/client/v3/search", body, ct);
        if (!resp.IsSuccessStatusCode) return hits;
        var root = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct)).RootElement;
        if (!root.TryGetProperty("search_categories", out var cats)
            || !cats.TryGetProperty("room_events", out var re)
            || !re.TryGetProperty("results", out var results)) return hits;
        foreach (var item in results.EnumerateArray())
        {
            if (!item.TryGetProperty("result", out var ev)) continue;
            if (ParseEvent(ev) is not { } parsed || parsed.RoomId == null) continue;
            if (!Rooms.TryGetValue(parsed.RoomId, out var room))
                Rooms[parsed.RoomId] = room = new MatrixRoom { Id = parsed.RoomId, Name = parsed.RoomId };
            hits.Add((room, parsed));
        }
        return hits;
    }

    // Authenticated full media download -> cache file (video playback).
    public async Task<string?> DownloadAsync(string mxc, string hintName)
    {
        if (!mxc.StartsWith("mxc://")) return null;
        var parts = mxc[6..].Split('/', 2);
        if (parts.Length != 2) return null;
        var ext = Path.GetExtension(hintName);
        if (ext.Length is 0 or > 6) ext = ".mp4";
        var dir = Path.Combine(Path.GetTempPath(), "elephano-media");
        Directory.CreateDirectory(dir);
        var file = Path.Combine(dir, parts[1] + ext.ToLowerInvariant());
        if (File.Exists(file) && new FileInfo(file).Length > 0) return file;
        foreach (var path in new[]
        {
            $"/_matrix/client/v1/media/download/{parts[0]}/{parts[1]}",
            $"/_matrix/media/v3/download/{parts[0]}/{parts[1]}",
        })
        {
            try
            {
                var resp = await SendAsync(HttpMethod.Get, path, null, default);
                if (!resp.IsSuccessStatusCode) continue;
                var bytes = await resp.Content.ReadAsByteArrayAsync();
                if (bytes.Length < 1024) continue;
                await File.WriteAllBytesAsync(file, bytes);
                return file;
            }
            catch { }
        }
        return null;
    }

    // Authenticated media thumbnail -> local cache file path.
    // Cache file MUST carry a real image extension: BitmapImage on
    // Uno/WinUI will not decode an extensionless path, which left
    // every image blank (filename text only).
    public async Task<string?> ThumbnailAsync(string mxc, int width = 440,
        bool crop = false)
    {
        if (!mxc.StartsWith("mxc://")) return null;
        var parts = mxc[6..].Split('/', 2);
        if (parts.Length != 2) return null;
        var dir = Path.Combine(Path.GetTempPath(), "elephano-media");
        Directory.CreateDirectory(dir);
        // v2: pre-fix crop cache could hold the full-size download
        // fallback (non-square), which then stretched in avatars.
        var stem = Path.Combine(dir, parts[1] + "-" + width + (crop ? "c2" : ""));
        foreach (var ext in new[] { ".png", ".jpg", ".gif", ".webp" })
            if (File.Exists(stem + ext) && new FileInfo(stem + ext).Length > 0)
                return stem + ext;
        // Crop (avatars): thumbnail endpoints ONLY. Falling back
        // to the full download caches a non-square original under
        // the crop name and avatars render it stretched (bot oval,
        // Robrix squished). No crop -> initial fallback instead.
        var paths = crop ? new[]
        {
            $"/_matrix/client/v1/media/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=crop",
            $"/_matrix/media/v3/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=crop",
        } : new[]
        {
            $"/_matrix/client/v1/media/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=scale",
            $"/_matrix/client/v1/media/download/{parts[0]}/{parts[1]}",
            $"/_matrix/media/v3/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=scale",
            $"/_matrix/media/v3/download/{parts[0]}/{parts[1]}",
        };
        foreach (var path in paths)
        {
            try
            {
                var resp = await SendAsync(HttpMethod.Get, path, null, default);
                if (!resp.IsSuccessStatusCode) continue;
                var bytes = await resp.Content.ReadAsByteArrayAsync();
                if (bytes.Length < 16) continue;
                var ext = resp.Content.Headers.ContentType?.MediaType switch
                {
                    "image/png" => ".png", "image/gif" => ".gif",
                    "image/webp" => ".webp", _ => ".jpg",
                };
                // Trust magic bytes over a lying content-type.
                if (bytes[0] == 0x89 && bytes[1] == 'P') ext = ".png";
                else if (bytes[0] == 'G' && bytes[1] == 'I') ext = ".gif";
                else if (bytes[0] == 0xFF && bytes[1] == 0xD8) ext = ".jpg";
                else if (bytes[0] == 'R' && bytes[1] == 'I') ext = ".webp";
                else continue; // not an image (error JSON etc.)
                var file = stem + ext;
                await File.WriteAllBytesAsync(file, bytes);
                return file;
            }
            catch { /* try next endpoint */ }
        }
        return null;
    }
}

#if __ANDROID__
public static class AndroidCallback
{
    private static TaskCompletionSource<string>? _tcs;
    public static Task<string> WaitAsync(CancellationToken ct)
    {
        _tcs = new TaskCompletionSource<string>();
        ct.Register(() => _tcs.TrySetCanceled());
        return _tcs.Task;
    }
    public static void Deliver(string uri) => _tcs?.TrySetResult(uri);
}
#endif
