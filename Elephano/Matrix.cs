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

public sealed record PollAnswer(string Id, string Text);
public sealed record MatrixEvent(string Id, string Sender, string Type, string Body,
    string? Mxc, long Ts, string? ReplyTo, string? RelatesTo, string? ReactionKey,
    string? MsgType = null, string? MediaMxc = null,
    string? RoomId = null, bool MentionsMe = false,
    // Threads (MSC3440): root event id when this is a thread
    // reply; ThreadFallback = is_falling_back reply that also
    // belongs in the main timeline.
    string? ThreadRootId = null, bool ThreadFallback = false,
    // Polls (MSC3381, both m.poll.* and org.matrix.msc3381.poll.*):
    // start carries question/answers, response carries selections
    // and RelatesTo = poll event id. Read-only: voting disabled.
    string? PollQuestion = null, List<PollAnswer>? PollAnswers = null,
    int PollMaxSelections = 1, bool PollUndisclosed = false,
    List<string>? PollSelections = null,
    // Custom emoji (MSC2545): (mxc, :shortcode:) from
    // formatted_body emoticon <img> tags. Spoiler (MSC2010 text /
    // MSC4193 media). FirstUrl feeds preview_url link previews.
    List<(string Mxc, string Alt)>? Emoticons = null,
    bool Spoiler = false, string SpoilerReason = "",
    string? FirstUrl = null,
    // System/member/call timeline line (human label, never the
    // raw event type); edit (m.replace) and redaction flags;
    // media info for placeholder aspect + duration/size tiles.
    string? SystemLabel = null, bool Edited = false,
    bool Redacted = false, int MediaW = 0, int MediaH = 0,
    long DurationMs = 0, long SizeBytes = 0,
    string? Filename = null,
    // E2EE: decrypted events keep WasEncrypted + session id;
    // undecryptable ones keep ciphertext + honest reason so a
    // later key arrival can re-decrypt in place. FileJson /
    // ThumbFileJson are the encrypted-media file objects.
    bool WasEncrypted = false, string? EncryptedSessionId = null,
    string? EncryptedSenderKey = null,
    string? EncryptedCiphertext = null, string? DecryptError = null,
    string? FileJson = null, string? ThumbFileJson = null);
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
    // Read receipts for everyone (receipts extension): event id
    // -> user ids whose m.read/m.read.private sits there.
    public Dictionary<string, List<string>> ReceiptsByEvent = new();
    // Room image pack (MSC2545): shortcode (no colons) -> mxc.
    public Dictionary<string, string> Emotes = new();
    // Thread reply counts from /threads unsigned relations,
    // keyed by root event id (loaded replies may be fewer).
    public Dictionary<string, int> ThreadCounts = new();
    public string? PrevBatch;
    public long LastTs;
    // Per-room display names from m.room.member state ($LAZY +
    // timeline); falls back to the MXID localpart in the UI.
    public Dictionary<string, string> MemberNames = new();
    // MatrixRTC roster: member id -> member (legacy state +
    // sticky m.rtc.member), pruned on read by expiry. Slot:
    // open m.rtc.slot m.call#room + its encryption flag.
    public Dictionary<string, CallMember> CallMembers = new();
    public bool CallSlotOpen;
    public bool CallSlotEncryption;
}

public sealed partial class MatrixClient
{
    private E2ee? _crypto;
    public E2ee Crypto => _crypto ??= new E2ee(this);
    // Dropped for the session if the server rejects the
    // to_device/e2ee sliding-sync extensions (sync must not pin).
    private bool _cryptoExt = true;
    private readonly HttpClient _http;
    // Handler seam is for the fixture tests (hanging search);
    // production passes nothing.
    public MatrixClient(HttpMessageHandler? handler = null)
    {
        _http = handler == null ? new HttpClient()
            : new HttpClient(handler);
        _http.Timeout = TimeSpan.FromSeconds(40);
    }
    public MatrixSession Session { get; private set; } = new();
    public Dictionary<string, MatrixRoom> Rooms { get; } = new();
    // Sender avatar mxc by user id, from m.room.member state
    // ($LAZY required_state + timeline member events).
    public Dictionary<string, string> UserAvatars { get; } = new();
    // Global display names (member state + profile lookups).
    public Dictionary<string, string> UserNames { get; } = new();
    // Presence by user id: ("online"/"unavailable"/"offline",
    // last_active_ago ms or -1, status_msg). Filled from
    // /presence/{user}/status polls (simplified sliding sync has
    // no presence extension) and any m.presence that arrives.
    public Dictionary<string, (string State, long LastActiveAgo,
        string StatusMsg)> Presence { get; } = new();
    private readonly Dictionary<string, DateTime> _presenceAt = new();
    public sealed record LinkPreview(string Url, string Title,
        string Description, string? ImageMxc, string SiteName);
    private readonly Dictionary<string, LinkPreview?> _previewCache = new();
    private string? _pos;
    // Unique per launch: reusing a fixed conn_id across
    // restarts/instances lets the server answer from stale
    // connection state (empty room list, unknown-pos loops).
    private readonly string _connId =
        "elephano-" + Guid.NewGuid().ToString("N")[..12];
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

    // Defensive JSON access: server payloads in the wild carry
    // strings where the spec says objects (string-form receipts
    // killed every sync round with "requires an element of type
    // 'Object', but the target element has type 'String'"), and
    // vice versa. Every parse of server JSON goes through these
    // kind checks; a malformed entry skips, never throws.
    private static bool TryProp(JsonElement el, string name,
        out JsonElement v)
    {
        v = default;
        return el.ValueKind == JsonValueKind.Object
            && el.TryGetProperty(name, out v);
    }
    private static string? JsonStr(JsonElement el) =>
        el.ValueKind == JsonValueKind.String ? el.GetString() : null;
    private static string? PropStr(JsonElement el, string name) =>
        TryProp(el, name, out var v) ? JsonStr(v) : null;

    // Plain-text display of a markdown body: the timeline is a
    // TextBlock, so raw "[label](url)" / "**bold**" from
    // markdown senders showed literally (body and reply quote).
    // Link label wins, URL kept in parens when it differs so a
    // read-only client does not lose where it pointed.
    // Underscore emphasis is left alone (snake_case / URLs).
    public static string StripMarkdown(string body)
    {
        if (body.IndexOfAny(new[] { '[', '*', '`', '~', '#' }) < 0)
            return body;
        var rx = System.Text.RegularExpressions.RegexOptions.None;
        body = System.Text.RegularExpressions.Regex.Replace(body,
            @"!?\[([^\]]*)\]\((https?://[^\s)]+|mxc://[^\s)]+|mailto:[^\s)]+)\)",
            m => m.Groups[1].Value.Length == 0
                    || m.Groups[1].Value == m.Groups[2].Value
                ? m.Groups[2].Value
                : $"{m.Groups[1].Value} ({m.Groups[2].Value})", rx);
        body = System.Text.RegularExpressions.Regex.Replace(body,
            @"\*\*([^*]+)\*\*|__([^_]+)__|~~([^~]+)~~|`([^`]+)`",
            m => m.Groups[1].Value + m.Groups[2].Value
                + m.Groups[3].Value + m.Groups[4].Value, rx);
        body = System.Text.RegularExpressions.Regex.Replace(body,
            @"(?<![\w*])\*([^\s*][^*]*[^\s*]|[^\s*])\*(?![\w*])",
            "$1", rx);
        body = System.Text.RegularExpressions.Regex.Replace(body,
            @"(?m)^#{1,6}\s+", "", rx);
        return body;
    }

    // Edit events (m.replace) are the same message as their
    // original for inbox/search dedupe: server notifications
    // and local mention scans both surface original + edit as
    // two identical rows otherwise.
    public static string CanonicalEventId(MatrixEvent e) =>
        e.Edited && !string.IsNullOrEmpty(e.RelatesTo)
            ? e.RelatesTo! : e.Id;

    // m.call.member is a state event refreshed per device /
    // expiry: one call produced ~10 identical "joined the
    // call" lines. Keep a join only when the sender is not
    // already shown in the call, a leave only when they are.
    // Other system lines pass through untouched.
    public static List<MatrixEvent> CollapseCallLines(
        IEnumerable<MatrixEvent> events)
    {
        var inCall = new HashSet<string>();
        var kept = new List<MatrixEvent>();
        foreach (var e in events)
        {
            bool callMember = e.Type is "m.call.member"
                or "org.matrix.msc3401.call.member" or "m.rtc.member";
            if (callMember && e.SystemLabel != null)
            {
                bool joined = e.SystemLabel.EndsWith(
                    "joined the call", StringComparison.Ordinal);
                if (joined && !inCall.Add(e.Sender)) continue;
                if (!joined && !inCall.Remove(e.Sender)) continue;
            }
            kept.Add(e);
        }
        return kept;
    }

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
            if (TryProp(wk, "m.homeserver", out var mh)
                && PropStr(mh, "base_url") is { Length: > 0 } baseUrl)
                hs = baseUrl.TrimEnd('/');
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
            var types = TryProp(flows, "flows", out var fl)
                && fl.ValueKind == JsonValueKind.Array
                ? fl.EnumerateArray().Select(f => PropStr(f, "type")).ToList()
                : new List<string?>();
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
                var code = PropStr(err, "errcode");
                var msg = PropStr(err, "error");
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
            AccessToken = PropStr(j, "access_token")
                ?? throw new InvalidOperationException("login response had no access_token"),
            UserId = PropStr(j, "user_id")
                ?? throw new InvalidOperationException("login response had no user_id"),
            DeviceId = PropStr(j, "device_id") ?? "",
            RefreshToken = PropStr(j, "refresh_token") ?? "",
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
        Session.Issuer = PropStr(meta, "issuer") ?? "";
        var authEp = PropStr(meta, "authorization_endpoint")
            ?? throw new InvalidOperationException("auth_metadata had no authorization_endpoint");
        var tokenEp = PropStr(meta, "token_endpoint")
            ?? throw new InvalidOperationException("auth_metadata had no token_endpoint");
        var regEp = PropStr(meta, "registration_endpoint")
            ?? throw new InvalidOperationException("auth_metadata had no registration_endpoint");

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
        Session.ClientId = PropStr(JsonDocument.Parse(
                await regResp.Content.ReadAsStringAsync(ct)).RootElement,
                "client_id")
            ?? throw new InvalidOperationException("registration response had no client_id");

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
        Session.AccessToken = PropStr(j, "access_token")
            ?? throw new InvalidOperationException("token response had no access_token");
        if (PropStr(j, "refresh_token") is { } refresh)
            Session.RefreshToken = refresh;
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
        _crypto?.Reset();
        Session = new(); Rooms.Clear(); _pos = null;
        Presence.Clear(); _presenceAt.Clear(); _previewCache.Clear();
        UserAvatars.Clear(); UserNames.Clear();
        _subscribed = null; _subscribedSpace = null;
        _classifyCache.Clear(); _classifyOrder.Clear();
        _classifyInFlight.Clear();
    }

    internal async Task<HttpResponseMessage> SendAsync(HttpMethod method, string path,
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
            await TokenRequestAsync(PropStr(meta, "token_endpoint")
                ?? throw new InvalidOperationException("auth_metadata had no token_endpoint"),
                new() { ["grant_type"] = "refresh_token",
                        ["refresh_token"] = Session.RefreshToken,
                        ["client_id"] = Session.ClientId }, ct);
            TokenStore.Save(Session);
            return await SendAsync(method, path, json, ct, retry: false);
        }
        return resp;
    }

    // JSON request/response for E2EE plumbing; throws with the
    // server's error text so Settings can show the exact failure.
    internal async Task<JsonElement> SendJsonAsync(HttpMethod method,
        string path, string? json, CancellationToken ct)
    {
        var resp = await SendAsync(method, path, json, ct);
        var text = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
        {
            string detail = text;
            try
            {
                var err = JsonDocument.Parse(text).RootElement;
                detail = PropStr(err, "error") ?? text;
            }
            catch { }
            throw new InvalidOperationException(
                $"{method} {path.Split('?')[0]} {resp.StatusCode}: {detail}");
        }
        return text.Length == 0
            ? JsonDocument.Parse("{}").RootElement.Clone()
            : JsonDocument.Parse(text).RootElement.Clone();
    }

    public async Task WhoAmIAsync(CancellationToken ct)
    {
        var resp = await SendAsync(HttpMethod.Get, "/_matrix/client/v3/account/whoami", null, ct);
        resp.EnsureSuccessStatusCode();
        Session.UserId = PropStr(JsonDocument.Parse(
                await resp.Content.ReadAsStringAsync(ct)).RootElement,
                "user_id") ?? Session.UserId;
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
            new[] { "im.ponies.room_emotes", "" },
            new[] { "m.room.image_pack", "*" },
            new[] { "m.space.child", "*" },
            new[] { "m.room.member", "$LAZY" },
            new[] { "org.matrix.msc3401.call.member", "*" },
            new[] { "m.call.member", "*" },
            new[] { "m.rtc.slot", "*" },
        };
        var body = new Dictionary<string, object?>
        {
            ["conn_id"] = _connId,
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
            ["extensions"] = Extensions(),
        };
        Dictionary<string, object> Extensions()
        {
            var ext = new Dictionary<string, object>
            {
                ["receipts"] = new Dictionary<string, object>
                    { ["enabled"] = true },
            };
            // MSC4480 sticky events: m.rtc.member memberships
            // arrive here, not in required_state. Dropped for
            // the session if the server rejects the extension
            // (see the sync error path), so sync never pins.
            if (_stickyExt)
                ext["org.matrix.msc4354.sticky_events"] =
                    new Dictionary<string, object>
                    { ["enabled"] = true, ["limit"] = 100 };
            // E2EE plumbing: to-device events (room keys, secret
            // sharing, verification) + one-time-key counts.
            if (_cryptoExt)
            {
                ext["to_device"] = new Dictionary<string, object>
                    { ["enabled"] = true };
                ext["e2ee"] = new Dictionary<string, object>
                    { ["enabled"] = true };
            }
            return ext;
        }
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
        {
            // Stale/expired pos: retrying it every 5s pinned the
            // error banner and left rooms empty at startup. Drop
            // it so the next round is a fresh initial sync.
            if (_pos != null && (text.Contains("M_UNKNOWN_POS")
                    || text.Contains("unknown pos", StringComparison.OrdinalIgnoreCase)))
                _pos = null;
            if (_stickyExt && text.Contains("sticky",
                    StringComparison.OrdinalIgnoreCase))
            {
                _stickyExt = false;
                return await SyncOnceAsync(ct);
            }
            if (_cryptoExt && (text.Contains("to_device",
                    StringComparison.OrdinalIgnoreCase)
                || text.Contains("e2ee",
                    StringComparison.OrdinalIgnoreCase)))
            {
                _cryptoExt = false;
                return await SyncOnceAsync(ct);
            }
            // Full server text, never truncated: the banner is
            // the only diagnostic the user can report back.
            throw new InvalidOperationException($"sync {resp.StatusCode}: {text}");
        }
        var root = JsonDocument.Parse(text).RootElement;
        return ApplySync(root);
    }

    // Parse one sliding-sync response into local state. Split
    // from the HTTP round so Elephano.Tests can feed it fixture
    // payloads (string-form receipts etc.) without a server.
    public List<string> ApplySync(JsonElement root)
    {
        // pos only advances on a string; a malformed pos keeps
        // the old one instead of throwing before any room lands.
        if (PropStr(root, "pos") is { Length: > 0 } pos) _pos = pos;
        var changed = new List<string>();
        if (TryProp(root, "rooms", out var rooms)
            && rooms.ValueKind == JsonValueKind.Object)
            foreach (var rp in rooms.EnumerateObject())
            {
                // One poison room skips; the rest of the round
                // (and the banner staying gone) must not depend
                // on every entry being spec-shaped.
                try { ApplyRoom(rp.Name, rp.Value); }
                catch { continue; }
                changed.Add(rp.Name);
            }
        // To-device events are deleted server-side once pos
        // advances: queue them durably (E2ee store) right here,
        // process async. Key counts feed OTK replenishment.
        if (TryProp(root, "extensions", out var extTd)
            && TryProp(extTd, "to_device", out var td)
            && TryProp(td, "events", out var tdEvents)
            && tdEvents.ValueKind == JsonValueKind.Array
            && tdEvents.GetArrayLength() > 0)
            Crypto.QueueToDevice(tdEvents.EnumerateArray()
                .Select(e => e.GetRawText()));
        if (TryProp(root, "extensions", out var extE2ee)
            && TryProp(extE2ee, "e2ee", out var e2eeExt))
        {
            int? otkCount = null;
            bool? fallbackUnused = null;
            if (TryProp(e2eeExt, "device_one_time_keys_count", out var counts)
                && TryProp(counts, "signed_curve25519", out var n)
                && n.ValueKind == JsonValueKind.Number)
                otkCount = n.GetInt32();
            if (TryProp(e2eeExt, "device_unused_fallback_key_types",
                    out var unused)
                && unused.ValueKind == JsonValueKind.Array)
                fallbackUnused = unused.EnumerateArray()
                    .Any(x => JsonStr(x) == "signed_curve25519");
            if (otkCount != null || fallbackUnused != null)
                Crypto.NoteSyncKeyCounts(otkCount, fallbackUnused);
        }
        if (TryProp(root, "extensions", out var ext)
            && TryProp(ext, "receipts", out var rec)
            && TryProp(rec, "rooms", out var recRooms)
            && recRooms.ValueKind == JsonValueKind.Object)
            foreach (var rp in recRooms.EnumerateObject())
            {
              try
              {
                if (!Rooms.TryGetValue(rp.Name, out var room)
                    || rp.Value.ValueKind != JsonValueKind.Object)
                    continue;
                // Everyone's receipts, not just ours: the timeline
                // shows "Seen by …" under the message each user
                // last read. Extension payloads are deltas, so a
                // user moves: drop them from their old event.
                // Shapes seen: spec object form
                // user -> kind -> {event_id, data}, and string
                // forms user -> "$event" / kind -> "$event" —
                // the string forms threw Object-vs-String on
                // every sync round and pinned the error banner.
                foreach (var user in rp.Value.EnumerateObject())
                {
                    string? at = JsonStr(user.Value);
                    if (at == null
                        && user.Value.ValueKind == JsonValueKind.Object)
                        foreach (var kind in new[] { "m.read", "m.read.private" })
                            if (TryProp(user.Value, kind, out var r)
                                && (JsonStr(r) ?? PropStr(r, "event_id"))
                                    is { Length: > 0 } found)
                                at = found;
                    if (string.IsNullOrEmpty(at)) continue;
                    foreach (var list in room.ReceiptsByEvent.Values)
                        list.Remove(user.Name);
                    if (!room.ReceiptsByEvent.TryGetValue(at, out var users))
                        room.ReceiptsByEvent[at] = users = new();
                    users.Add(user.Name);
                    if (user.Name == Session.UserId)
                        room.ReadReceiptEventId = at;
                }
                if (!changed.Contains(rp.Name)) changed.Add(rp.Name);
              }
              catch { continue; } // one poison receipt entry
            }
        // Sticky events extension (MSC4480, either name): feed
        // m.rtc.member into the call roster.
        if (TryProp(root, "extensions", out var extS))
            foreach (var extName in new[] { "sticky_events",
                         "org.matrix.msc4354.sticky_events" })
                if (TryProp(extS, extName, out var stickyExt)
                    && TryProp(stickyExt, "rooms", out var stickyRooms)
                    && stickyRooms.ValueKind == JsonValueKind.Object)
                    foreach (var rp in stickyRooms.EnumerateObject())
                    {
                        try
                        {
                            if (!Rooms.TryGetValue(rp.Name, out var sroom)
                                || !TryProp(rp.Value, "events",
                                    out var sevents)
                                || sevents.ValueKind
                                    != JsonValueKind.Array)
                                continue;
                            foreach (var sev in sevents.EnumerateArray())
                                ApplyCallEvent(sroom, sev);
                            if (!changed.Contains(rp.Name))
                                changed.Add(rp.Name);
                        }
                        catch { continue; }
                    }
        // m.presence, if a server ever sends it in sync: classic
        // top-level shape or a sliding-sync extension. Sender is
        // content.user_id in the extension form, sender in the
        // classic form; every field kind-checked.
        JsonElement presEvents = default;
        if (TryProp(root, "presence", out var pres))
            TryProp(pres, "events", out presEvents);
        if (presEvents.ValueKind != JsonValueKind.Array
            && TryProp(root, "extensions", out var ext2)
            && TryProp(ext2, "presence", out var pres2))
            TryProp(pres2, "events", out presEvents);
        if (presEvents.ValueKind == JsonValueKind.Array)
            foreach (var ev in presEvents.EnumerateArray())
            {
              try
              {
                if (PropStr(ev, "type") != "m.presence") continue;
                TryProp(ev, "content", out var pc);
                var userId = PropStr(pc, "user_id")
                    ?? PropStr(ev, "sender");
                if (string.IsNullOrEmpty(userId)) continue;
                Presence[userId] = (
                    PropStr(pc, "presence") ?? "offline",
                    TryProp(pc, "last_active_ago", out var la)
                        && la.ValueKind == JsonValueKind.Number
                        && la.TryGetInt64(out var agoMs) ? agoMs : -1,
                    PropStr(pc, "status_msg") ?? "");
              }
              catch { continue; } // one poison presence entry
            }
        return changed;
    }

    private void ApplyRoom(string id, JsonElement r)
    {
        if (r.ValueKind != JsonValueKind.Object) return;
        if (!Rooms.TryGetValue(id, out var room)) Rooms[id] = room = new MatrixRoom { Id = id };
        room.Joined = true;
        if (PropStr(r, "name") is { } name) room.Name = name;
        if (PropStr(r, "topic") is { } topic) room.Topic = topic;
        if (PropStr(r, "avatar") is { } avatar) room.AvatarMxc = avatar;
        if (TryProp(r, "notification_count", out var nc)
            && nc.ValueKind == JsonValueKind.Number
            && nc.TryGetInt32(out var nCount))
            room.NotificationCount = nCount;
        if (TryProp(r, "highlight_count", out var hc)
            && hc.ValueKind == JsonValueKind.Number
            && hc.TryGetInt32(out var hCount))
            room.HighlightCount = hCount;
        if (TryProp(r, "required_state", out var state)
            && state.ValueKind == JsonValueKind.Array)
            foreach (var ev in state.EnumerateArray())
            { ApplyState(room, ev); ApplyCallEvent(room, ev); }
        if (string.IsNullOrEmpty(room.Name)) room.Name = id;
        if (PropStr(r, "prev_batch") is { } pb) room.PrevBatch = pb;
        if (TryProp(r, "timeline", out var timeline)
            && timeline.ValueKind == JsonValueKind.Array)
        {
            // State events in the timeline (child added/removed,
            // rename, avatar, member) update the room too, in
            // timeline order so the latest wins (Eleflant parity).
            foreach (var ev in timeline.EnumerateArray())
            {
                if (TryProp(ev, "state_key", out _)) ApplyState(room, ev);
                ApplyCallEvent(room, ev);
            }
            var initial = TryProp(r, "initial", out var ini)
                && ini.ValueKind == JsonValueKind.True;
            var events = timeline.EnumerateArray().Select(ev => ParseEvent(ev, id))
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
        var type = PropStr(ev, "type");
        if (type == null) return;
        var content = TryProp(ev, "content", out var c)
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
            case "im.ponies.room_emotes":
            case "m.room.image_pack":
                // MSC2545 pack: images {shortcode: {url, usage}}.
                // Shortcodes arrive with or without colons.
                if (content.ValueKind == JsonValueKind.Object
                    && content.TryGetProperty("images", out var images)
                    && images.ValueKind == JsonValueKind.Object)
                    foreach (var img in images.EnumerateObject())
                        if (img.Value.ValueKind == JsonValueKind.Object
                            && img.Value.TryGetProperty("url", out var iu)
                            && iu.ValueKind == JsonValueKind.String
                            && iu.GetString() is { Length: > 0 } mxc)
                            room.Emotes[img.Name.Trim(':')] = mxc;
                break;
            case "m.room.member":
                if (PropStr(ev, "state_key") is { Length: > 0 } userId)
                {
                    var avatar = Str("avatar_url");
                    if (!string.IsNullOrEmpty(avatar))
                        UserAvatars[userId] = avatar;
                    else UserAvatars.Remove(userId);
                    var display = Str("displayname")?.Trim();
                    if (!string.IsNullOrEmpty(display))
                    {
                        room.MemberNames[userId] = display;
                        UserNames[userId] = display;
                    }
                    else room.MemberNames.Remove(userId);
                }
                break;
            case "m.space.child":
                // Only spaces carry m.space.child state, so its
                // presence (sync required_state/timeline, hierarchy
                // children_state, or fetched child state) classifies
                // the room as a space even when m.room.create has
                // no type and every child was removed.
                room.IsSpace = true;
                if (PropStr(ev, "state_key") is { Length: > 0 } childId)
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

    private static bool IsPollStart(string t) =>
        t is "org.matrix.msc3381.poll.start" or "m.poll.start";
    private static bool IsPollResponse(string t) =>
        t is "org.matrix.msc3381.poll.response" or "m.poll.response";
    private static bool IsPollEnd(string t) =>
        t is "org.matrix.msc3381.poll.end" or "m.poll.end";
    public static bool IsPoll(string t) =>
        IsPollStart(t) || IsPollResponse(t) || IsPollEnd(t);

    // MSC1767 text object: {"m.text": "…"} or the unstable
    // org.matrix.msc1767.text key, sometimes a plain string.
    private static string? PollText(JsonElement el)
    {
        if (el.ValueKind == JsonValueKind.String) return el.GetString();
        if (el.ValueKind != JsonValueKind.Object) return null;
        foreach (var key in new[] { "m.text", "org.matrix.msc1767.text",
                     "body" })
            if (el.TryGetProperty(key, out var v)
                && v.ValueKind == JsonValueKind.String)
                return v.GetString();
        return null;
    }

    // One malformed event (string content, object sender, ...)
    // skips instead of killing the sync/history/inbox round it
    // arrived in.
    private MatrixEvent? ParseEvent(JsonElement ev, string? roomId = null)
    {
        try { return ParseEventCore(ev, roomId); }
        catch { return null; }
    }

    private MatrixEvent? ParseEventCore(JsonElement ev, string? roomId = null)
    {
        var type = PropStr(ev, "type");
        var eventId = PropStr(ev, "event_id");
        var sender = PropStr(ev, "sender");
        if (type == null || string.IsNullOrEmpty(eventId)
            || sender == null) return null;
        var content = TryProp(ev, "content", out var c)
            && c.ValueKind == JsonValueKind.Object ? c : default;
        string body = "", mxc = null!, mediaMxc = null!;
        string? msgtype = null;
        string? replyTo = null, relatesTo = null, reactionKey = null;
        string? threadRoot = null; bool threadFallback = false;
        string? pollQuestion = null; List<PollAnswer>? pollAnswers = null;
        int pollMax = 1; bool pollUndisclosed = false;
        List<string>? pollSelections = null;
        List<(string, string)>? emoticons = null;
        bool spoiler = false; string spoilerReason = "";
        string? firstUrl = null;
        bool mentionsMe = false;
        string? systemLabel = null;
        bool edited = false;
        bool redacted = TryProp(ev, "unsigned", out var un0)
            && TryProp(un0, "redacted_because", out _);
        int mediaW = 0, mediaH = 0;
        long durationMs = 0, sizeBytes = 0;
        string? filename = null;
        string? fileJson = null, thumbFileJson = null;
        string ShortId(string mxid) => mxid.StartsWith('@')
            && mxid.Contains(':') ? mxid[1..mxid.IndexOf(':')] : mxid;
        string? Str(JsonElement o, string key) =>
            o.ValueKind == JsonValueKind.Object
            && o.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

        // Relations shared by messages/stickers/polls: thread
        // (MSC3440), reply fallback, poll reference.
        if (content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty("m.relates_to", out var rel)
            && rel.ValueKind == JsonValueKind.Object)
        {
            var relType = Str(rel, "rel_type");
            if (relType == "m.thread")
            {
                threadRoot = Str(rel, "event_id");
                threadFallback = rel.TryGetProperty("is_falling_back", out var fb)
                    && fb.ValueKind == JsonValueKind.True;
            }
            if (rel.TryGetProperty("m.in_reply_to", out var irt))
                replyTo = Str(irt, "event_id");
            if (type == "m.reaction" || IsPollResponse(type) || IsPollEnd(type))
            {
                relatesTo = Str(rel, "event_id");
                reactionKey = Str(rel, "key");
            }
            // Edit (m.replace): relatesTo = original; the row for
            // the original shows the replacement, this event hides.
            if (relType == "m.replace")
            {
                relatesTo = Str(rel, "event_id");
                edited = true;
            }
        }
        // Spoiler media (MSC4193) and variants seen in the wild.
        if (content.ValueKind == JsonValueKind.Object)
        {
            foreach (var key in new[] { "org.matrix.msc4193.spoiler",
                         "m.spoiler", "spoiler" })
                if (content.TryGetProperty(key, out var sp)
                    && sp.ValueKind == JsonValueKind.True) spoiler = true;
            if (content.TryGetProperty("info", out var inf)
                && inf.ValueKind == JsonValueKind.Object
                && inf.TryGetProperty("org.matrix.msc4193.spoiler", out var isp)
                && isp.ValueKind == JsonValueKind.True) spoiler = true;
        }

        if (content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty("info", out var minfo)
            && minfo.ValueKind == JsonValueKind.Object)
        {
            long Num(string k) => minfo.TryGetProperty(k, out var v)
                && v.ValueKind == JsonValueKind.Number
                && v.TryGetInt64(out var num) ? num : 0;
            mediaW = (int)Num("w"); mediaH = (int)Num("h");
            durationMs = Num("duration"); sizeBytes = Num("size");
        }
        filename = Str(content, "filename");

        if (type == "m.room.message" || type == "m.sticker")
        {
            // Non-object content (string-form poison) would land
            // as a blank row; skip it unless redacted placeholder.
            if (content.ValueKind != JsonValueKind.Object && !redacted)
                return null;
            body = Str(content, "body") ?? "";
            // Edit replacement wins over the "* …" fallback body.
            if (edited && TryProp(content, "m.new_content", out var nc)
                && Str(nc, "body") is { } newBody)
                body = newBody;
            else if (edited && body.StartsWith("* "))
                body = body[2..];
            // Rich-reply fallback quote: the quote renders as its
            // own clickable block, so strip "> …" lines + blank.
            if (replyTo != null && body.StartsWith(">"))
            {
                var lines = body.Split('\n');
                int i = 0;
                while (i < lines.Length && lines[i].StartsWith(">")) i++;
                if (i < lines.Length && lines[i].Trim().Length == 0) i++;
                body = string.Join("\n", lines.Skip(i)).TrimStart();
            }
            // Bridge/bot metadata caption lines ("* Direct URL:
            // https://… (0:44, 2.5 MiB, 376x78)") are not captions.
            if (body.Contains("Direct URL:", StringComparison.OrdinalIgnoreCase))
                body = string.Join("\n", body.Split('\n').Where(line =>
                    !System.Text.RegularExpressions.Regex.IsMatch(line,
                        @"^\s*\*?\s*Direct URL:\s*\S+",
                        System.Text.RegularExpressions.RegexOptions.IgnoreCase)))
                    .Trim();
            if (redacted) body = "🗑 Message deleted";
            msgtype = type == "m.sticker" ? "m.sticker" : Str(content, "msgtype");
            if (!redacted && Str(content, "url") is { } u) { mxc = u; mediaMxc = u; }
            // Encrypted media: content.file / info.thumbnail_file
            // carry the AES-CTR key+IV+hash; url is the ciphertext.
            if (!redacted && TryProp(content, "file", out var fileObj)
                && fileObj.ValueKind == JsonValueKind.Object
                && Str(fileObj, "url") is { } fileUrl)
            {
                fileJson = fileObj.GetRawText();
                mxc = fileUrl; mediaMxc = fileUrl;
            }
            // Videos/files: render info.thumbnail_url, not the media itself.
            if (!redacted && msgtype != "m.image" && msgtype != "m.sticker"
                && TryProp(content, "info", out var info)
                && Str(info, "thumbnail_url") is { } tu)
                mxc = tu;
            if (!redacted && TryProp(content, "info", out var info2)
                && TryProp(info2, "thumbnail_file", out var thumbObj)
                && thumbObj.ValueKind == JsonValueKind.Object
                && Str(thumbObj, "url") is { } thumbUrl)
            {
                thumbFileJson = thumbObj.GetRawText();
                mxc = thumbUrl;
            }
            if (TryProp(content, "m.mentions", out var men)
                && TryProp(men, "user_ids", out var uids)
                && uids.ValueKind == JsonValueKind.Array)
                mentionsMe = uids.EnumerateArray()
                    .Any(u => JsonStr(u) == Session.UserId);
            // Custom emoji + text spoiler from formatted_body
            // (MSC2545 emoticon imgs, MSC2010 data-mx-spoiler).
            if (Str(content, "formatted_body") is { } html)
            {
                foreach (System.Text.RegularExpressions.Match m in
                    System.Text.RegularExpressions.Regex.Matches(html,
                        "<img[^>]*>", System.Text.RegularExpressions
                            .RegexOptions.IgnoreCase))
                {
                    var tag = m.Value;
                    var src = System.Text.RegularExpressions.Regex.Match(
                        tag, "src\\s*=\\s*\"(mxc://[^\"]+)\"",
                        System.Text.RegularExpressions.RegexOptions.IgnoreCase);
                    if (!src.Success) continue;
                    bool emoticon = tag.Contains("data-mx-emoticon",
                        StringComparison.OrdinalIgnoreCase);
                    var alt = System.Text.RegularExpressions.Regex.Match(
                        tag, "(?:alt|title)\\s*=\\s*\"([^\"]*)\"",
                        System.Text.RegularExpressions.RegexOptions.IgnoreCase);
                    var label = alt.Success ? alt.Groups[1].Value : "";
                    if (!emoticon && !label.StartsWith(':')) continue;
                    (emoticons ??= new()).Add((src.Groups[1].Value, label));
                }
                var sp = System.Text.RegularExpressions.Regex.Match(html,
                    "data-mx-spoiler(?:\\s*=\\s*\"([^\"]*)\")?",
                    System.Text.RegularExpressions.RegexOptions.IgnoreCase);
                if (sp.Success)
                {
                    spoiler = true;
                    spoilerReason = sp.Groups[1].Value;
                }
            }
            if (msgtype is "m.text" or "m.notice" or "m.emote")
            {
                var um = System.Text.RegularExpressions.Regex.Match(body,
                    "https?://[^\\s<>\"')\\]]+");
                if (um.Success)
                    firstUrl = um.Value.TrimEnd('.', ',', '!', '?', ';');
            }
            if (!redacted) body = StripMarkdown(body);
        }
        else if (IsPollStart(type))
        {
            body = Str(content, "body") ?? "";
            JsonElement poll = default;
            foreach (var key in new[] { "org.matrix.msc3381.poll.start",
                         "m.poll.start", "m.poll" })
                if (TryProp(content, key, out var p)
                    && p.ValueKind == JsonValueKind.Object) { poll = p; break; }
            if (poll.ValueKind == JsonValueKind.Object)
            {
                if (poll.TryGetProperty("question", out var q))
                    pollQuestion = PollText(q);
                pollAnswers = new();
                if (poll.TryGetProperty("answers", out var answers)
                    && answers.ValueKind == JsonValueKind.Array)
                    foreach (var a in answers.EnumerateArray())
                        if (Str(a, "id") is { } aid)
                            pollAnswers.Add(new PollAnswer(aid,
                                PollText(a) ?? aid));
                if (poll.TryGetProperty("max_selections", out var ms)
                    && ms.ValueKind == JsonValueKind.Number
                    && ms.TryGetInt32(out var maxSel))
                    pollMax = Math.Max(1, maxSel);
                pollUndisclosed = (Str(poll, "kind") ?? "")
                    .Contains("undisclosed", StringComparison.OrdinalIgnoreCase);
            }
            pollQuestion ??= body.Length > 0 ? body : "Poll";
            if (body.Length == 0) body = "📊 " + pollQuestion;
            msgtype = "m.poll";
        }
        else if (IsPollResponse(type))
        {
            body = Str(content, "body") ?? "";
            pollSelections = new();
            foreach (var key in new[] { "org.matrix.msc3381.poll.response",
                         "m.poll.response" })
                if (TryProp(content, key, out var p)
                    && p.ValueKind == JsonValueKind.Object
                    && TryProp(p, "answers", out var answers)
                    && answers.ValueKind == JsonValueKind.Array)
                    pollSelections.AddRange(answers.EnumerateArray()
                        .Where(a => a.ValueKind == JsonValueKind.String)
                        .Select(a => a.GetString()!));
            msgtype = "m.poll.response";
        }
        else if (IsPollEnd(type))
        {
            body = Str(content, "body") ?? "Poll ended";
            msgtype = "m.poll.end";
        }
        else if (type == "m.reaction")
        {
            // relatesTo/reactionKey parsed above.
        }
        else if (type == "m.room.encrypted")
        {
            if (redacted) body = "🗑 Message deleted";
            else return DecryptEncryptedEvent(ev, content,
                roomId ?? PropStr(ev, "room_id"));
        }
        else if (type == "m.room.member")
        {
            // Human member line; profile churn with no visible
            // change hides instead of spamming the timeline.
            var senderId = sender;
            var stateKey = PropStr(ev, "state_key") ?? senderId;
            JsonElement prev = default;
            if (TryProp(ev, "unsigned", out var unm))
                TryProp(unm, "prev_content", out prev);
            string? PrevStr(string k) => prev.ValueKind == JsonValueKind.Object
                && prev.TryGetProperty(k, out var v)
                && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
            var membership = Str(content, "membership");
            var prevMembership = PrevStr("membership");
            var name = Str(content, "displayname")?.Trim();
            var shown = !string.IsNullOrEmpty(name) ? name : ShortId(stateKey);
            if (membership == "join" && prevMembership == "join")
            {
                var prevName = PrevStr("displayname")?.Trim();
                if (!string.IsNullOrEmpty(name) && name != prevName)
                    systemLabel = $"{ShortId(stateKey)} changed their display name to {name}";
                else if (Str(content, "avatar_url") != PrevStr("avatar_url"))
                    systemLabel = $"{shown} changed their avatar";
                else return null;
            }
            else systemLabel = membership switch
            {
                "join" => $"{shown} joined the room",
                "invite" => $"{ShortId(senderId)} invited {ShortId(stateKey)} to the room",
                "leave" => prevMembership == "invite"
                    ? $"{ShortId(stateKey)} declined the invite"
                    : senderId != stateKey
                        ? $"{ShortId(senderId)} removed {ShortId(stateKey)} from the room"
                        : $"{shown} left the room",
                "ban" => $"{ShortId(senderId)} banned {ShortId(stateKey)}",
                "knock" => $"{shown} knocked",
                _ => null,
            };
            if (systemLabel == null) return null;
            body = systemLabel;
        }
        else if (type is "m.call.member" or "org.matrix.msc3401.call.member"
                 or "m.rtc.member")
        {
            var senderId = sender;
            long originTs = TryProp(ev, "origin_server_ts", out var ots)
                && ots.ValueKind == JsonValueKind.Number
                && ots.TryGetInt64(out var otsMs) ? otsMs : 0;
            bool active = ParseCallMemberEvent(ev,
                originTs > 0 ? originTs : 0) != null;
            systemLabel = active
                ? $"{ShortId(senderId)} joined the call"
                : $"{ShortId(senderId)} left the call";
            body = systemLabel;
        }
        else if (type.StartsWith("m.call.", StringComparison.Ordinal))
        {
            var senderId = sender;
            systemLabel = type switch
            {
                "m.call.invite" => $"{ShortId(senderId)} started a call",
                "m.call.answer" => $"{ShortId(senderId)} answered the call",
                "m.call.hangup" => $"{ShortId(senderId)} ended the call",
                "m.call.reject" => $"{ShortId(senderId)} declined the call",
                _ => null,
            };
            if (systemLabel == null) return null;
            body = systemLabel;
        }
        else if (redacted)
            // Redacted pin target: keep a placeholder row instead of
            // dropping it, so the pins panel explains itself.
            body = "🗑 Message deleted";
        else return null;
        return new MatrixEvent(eventId, sender, type, body, mxc,
            TryProp(ev, "origin_server_ts", out var ts)
                && ts.ValueKind == JsonValueKind.Number
                && ts.TryGetInt64(out var tsMs) ? tsMs : 0,
            replyTo, relatesTo, reactionKey, msgtype, mediaMxc,
            PropStr(ev, "room_id"),
            mentionsMe, threadRoot, threadFallback,
            pollQuestion, pollAnswers, pollMax, pollUndisclosed,
            pollSelections, emoticons, spoiler, spoilerReason, firstUrl,
            systemLabel, edited, redacted, mediaW, mediaH,
            durationMs, sizeBytes, filename,
            FileJson: fileJson, ThumbFileJson: thumbFileJson);
    }

    // m.room.encrypted -> decrypted inner event (same event id /
    // sender / timestamp, inner type+content), or an honest
    // undecryptable placeholder carrying session id + ciphertext
    // so a later key arrival re-decrypts it in place.
    private MatrixEvent? DecryptEncryptedEvent(JsonElement ev,
        JsonElement content, string? roomId)
    {
        var eventId = PropStr(ev, "event_id")!;
        var sender = PropStr(ev, "sender")!;
        long ts = TryProp(ev, "origin_server_ts", out var tsEl)
            && tsEl.ValueKind == JsonValueKind.Number
            && tsEl.TryGetInt64(out var tsMs) ? tsMs : 0;
        string? Str(string key) => content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty(key, out var v)
            && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var sessionId = Str("session_id");
        var senderKey = Str("sender_key");
        var ciphertext = Str("ciphertext");
        var (plaintext, error) = Crypto.TryDecryptMegolm(
            sessionId, ciphertext, Str("algorithm"));
        if (plaintext != null)
        {
            try
            {
                using var doc = JsonDocument.Parse(plaintext);
                var inner = doc.RootElement;
                var innerType = PropStr(inner, "type");
                var innerRoom = PropStr(inner, "room_id");
                if (innerType != null && innerType != "m.room.encrypted"
                    && (innerRoom == null || roomId == null
                        || innerRoom == roomId)
                    && TryProp(inner, "content", out var innerContent))
                {
                    var synthetic = new System.Text.Json.Nodes.JsonObject
                    {
                        ["event_id"] = eventId,
                        ["sender"] = sender,
                        ["type"] = innerType,
                        ["content"] = System.Text.Json.Nodes.JsonNode
                            .Parse(innerContent.GetRawText()),
                        ["origin_server_ts"] = ts,
                        ["room_id"] = roomId,
                    };
                    if (TryProp(ev, "unsigned", out var unsigned))
                        synthetic["unsigned"] =
                            System.Text.Json.Nodes.JsonNode.Parse(
                                unsigned.GetRawText());
                    using var syntheticDoc = JsonDocument.Parse(
                        synthetic.ToJsonString());
                    if (ParseEventCore(syntheticDoc.RootElement, roomId)
                        is { } decrypted)
                        return decrypted with
                        {
                            WasEncrypted = true,
                            EncryptedSessionId = sessionId,
                            EncryptedSenderKey = senderKey,
                        };
                }
                error = innerRoom != null && roomId != null
                    && innerRoom != roomId
                    ? "decrypted payload is for a different room"
                    : "decrypted payload malformed";
            }
            catch { error = "decrypted payload malformed"; }
        }
        return new MatrixEvent(eventId, sender, "m.room.encrypted",
            $"🔒 Unable to decrypt — {error}", null, ts,
            null, null, null, null, null, roomId,
            EncryptedSessionId: sessionId,
            EncryptedSenderKey: senderKey,
            EncryptedCiphertext: ciphertext,
            DecryptError: error);
    }

    // Re-run decryption over loaded timelines after new keys land
    // (to-device room key, backup restore, secret sharing).
    // Returns how many events changed; UI refreshes on E2ee.Changed.
    public int RedecryptAll()
    {
        int changed = 0;
        foreach (var room in Rooms.Values)
            for (int i = 0; i < room.Timeline.Count; i++)
            {
                var e = room.Timeline[i];
                if (e.WasEncrypted || e.EncryptedCiphertext == null)
                    continue;
                var synthetic = new System.Text.Json.Nodes.JsonObject
                {
                    ["event_id"] = e.Id,
                    ["sender"] = e.Sender,
                    ["type"] = "m.room.encrypted",
                    ["origin_server_ts"] = e.Ts,
                    ["room_id"] = room.Id,
                    ["content"] = new System.Text.Json.Nodes.JsonObject
                    {
                        ["algorithm"] = "m.megolm.v1.aes-sha2",
                        ["session_id"] = e.EncryptedSessionId,
                        ["sender_key"] = e.EncryptedSenderKey,
                        ["ciphertext"] = e.EncryptedCiphertext,
                    },
                };
                using var doc = JsonDocument.Parse(synthetic.ToJsonString());
                if (ParseEvent(doc.RootElement, room.Id) is { } parsed
                    && (parsed.WasEncrypted
                        || parsed.DecryptError != e.DecryptError))
                {
                    room.Timeline[i] = parsed;
                    changed++;
                }
            }
        return changed;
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
                if (TryProp(root, "rooms", out var arr)
                    && arr.ValueKind == JsonValueKind.Array)
                    foreach (var item in arr.EnumerateArray())
                        any |= ApplyHierarchyRoom(item) != null;
                from = PropStr(root, "next_batch");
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
        var id = PropStr(item, "room_id");
        if (string.IsNullOrEmpty(id)) return null;
        if (!Rooms.TryGetValue(id, out var room))
            Rooms[id] = room = new MatrixRoom { Id = id };
        if (PropStr(item, "name") is { Length: > 0 } name) room.Name = name;
        if (PropStr(item, "avatar_url") is { Length: > 0 } avatar) room.AvatarMxc = avatar;
        if (PropStr(item, "topic") is { Length: > 0 } topic) room.Topic = topic;
        if (PropStr(item, "canonical_alias") is { Length: > 0 } alias) room.Alias = alias;
        if (PropStr(item, "room_type") == "m.space")
            room.IsSpace = true;
        if (string.IsNullOrEmpty(room.Name)) room.Name = id;
        if (TryProp(item, "children_state", out var children)
            && children.ValueKind == JsonValueKind.Array)
            foreach (var child in children.EnumerateArray())
                if (PropStr(child, "type") == "m.space.child")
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
                    if (TryProp(root, "rooms", out var arr)
                        && arr.ValueKind == JsonValueKind.Array)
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
                        if (PropStr(content, "type") == "m.space")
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
                                var type = PropStr(ev, "type");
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
        if (TryProp(root, "chunk", out var chunk)
            && chunk.ValueKind == JsonValueKind.Array)
            MergeEvents(room, chunk.EnumerateArray().Select(ev => ParseEvent(ev, room.Id))
                .Where(e => e != null).Cast<MatrixEvent>());
        room.PrevBatch = PropStr(root, "end");
        if (room.Timeline.Count == before) room.PrevBatch = null;
        return room.Timeline.Count - before;
    }

    // Make sure an event (inbox/search hit) is in the local timeline.
    public async Task<bool> EnsureEventAsync(MatrixRoom room, string eventId,
        CancellationToken ct = default, bool force = false)
    {
        // force: fetch /context even when a copy is loaded — the
        // loaded copy may have no timeline row (thread reply,
        // edit) or be a stale sync-replace remnant, and jumping
        // needs the surrounding context merged in.
        if (!force && room.Timeline.Any(e => e.Id == eventId)) return true;
        var path = $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}"
            + $"/context/{Uri.EscapeDataString(eventId)}?limit=20";
        var resp = await SendAsync(HttpMethod.Get, path, null, ct);
        if (!resp.IsSuccessStatusCode) return false;
        var root = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct)).RootElement;
        var events = new List<MatrixEvent>();
        foreach (var key in new[] { "events_before", "events_after" })
            if (TryProp(root, key, out var arr)
                && arr.ValueKind == JsonValueKind.Array)
                events.AddRange(arr.EnumerateArray().Select(ev => ParseEvent(ev, room.Id))
                    .Where(e => e != null).Cast<MatrixEvent>());
        if (TryProp(root, "event", out var ev)
            && (ParseEvent(ev, room.Id) ?? PlaceholderEvent(ev)) is { } one)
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
        return ParseEvent(ev, room.Id) ?? PlaceholderEvent(ev);
    }

    // Pinned state/non-message event: placeholder row so the pins
    // panel and jump target exist instead of vanishing.
    private MatrixEvent? PlaceholderEvent(JsonElement ev)
    {
        if (PropStr(ev, "event_id") is not { Length: > 0 } eventId)
            return null;
        var type = PropStr(ev, "type");
        return new MatrixEvent(eventId,
            PropStr(ev, "sender") ?? "",
            type ?? "", $"📌 Pinned event ({type ?? "unknown"})", null,
            TryProp(ev, "origin_server_ts", out var ts)
                && ts.ValueKind == JsonValueKind.Number
                && ts.TryGetInt64(out var tsMs) ? tsMs : 0,
            null, null, null, null, null,
            PropStr(ev, "room_id"));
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
                $"/_matrix/client/v3/profile/{Uri.EscapeDataString(userId)}",
                null, ct);
            if (resp.IsSuccessStatusCode)
            {
                var j = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                avatar = PropStr(j, "avatar_url") ?? "";
                if (PropStr(j, "displayname")?.Trim()
                    is { Length: > 0 } display)
                    UserNames[userId] = display;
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
                detail = PropStr(err, "error") ?? text;
            }
            catch { }
            throw new InvalidOperationException(
                $"notifications {resp.StatusCode}: {detail}");
        }
        var root = JsonDocument.Parse(text).RootElement;
        var items = new List<Notification>();
        if (TryProp(root, "notifications", out var arr)
            && arr.ValueKind == JsonValueKind.Array)
            foreach (var n in arr.EnumerateArray())
            {
                var roomId = PropStr(n, "room_id");
                if (roomId == null || !TryProp(n, "event", out var ev))
                    continue;
                if (!Rooms.TryGetValue(roomId, out var room))
                    Rooms[roomId] = room = new MatrixRoom { Id = roomId, Name = roomId };
                if (ParseEvent(ev, roomId) is not { } parsed) continue;
                bool read = TryProp(n, "read", out var rd)
                    && rd.ValueKind == JsonValueKind.True;
                long ts = TryProp(n, "ts", out var t)
                    && t.ValueKind == JsonValueKind.Number
                    && t.TryGetInt64(out var tsMs) ? tsMs : parsed.Ts;
                // Highlight = push actions set the highlight tweak.
                bool highlight = TryProp(n, "actions", out var acts)
                    && acts.ValueKind == JsonValueKind.Array
                    && acts.EnumerateArray().Any(a =>
                        a.ValueKind == JsonValueKind.Object
                        && PropStr(a, "set_tweak") == "highlight"
                        && !(TryProp(a, "value", out var v)
                            && v.ValueKind == JsonValueKind.False));
                items.Add(new Notification(room, parsed, read, ts,
                    highlight || onlyHighlight));
            }
        var next = PropStr(root, "next_token");
        // A token that repeats the one we just used would page
        // forever; treat it as the end.
        if (string.IsNullOrEmpty(next) || next == from) next = null;
        return new NotificationsPage(items, next);
    }

    // Presence for a bounded set of users (recent senders in the
    // open room). Simplified sliding sync has no presence
    // extension, so poll /presence/{user}/status; each user at
    // most once a minute, at most 24 per call. Servers with
    // presence disabled just leave the map empty. Returns true
    // when any state changed (caller re-renders dots/labels).
    public async Task<bool> FetchPresenceAsync(
        IEnumerable<string> userIds, CancellationToken ct = default)
    {
        var now = DateTime.UtcNow;
        var wanted = userIds.Distinct()
            .Where(u => u.Length > 0
                && (!_presenceAt.TryGetValue(u, out var at)
                    || now - at > TimeSpan.FromMinutes(1)))
            .Take(24).ToList();
        if (wanted.Count == 0) return false;
        foreach (var u in wanted) _presenceAt[u] = now;
        bool changed = false;
        using var gate = new SemaphoreSlim(6);
        await Task.WhenAll(wanted.Select(async userId =>
        {
            await gate.WaitAsync(ct);
            try
            {
                var resp = await SendAsync(HttpMethod.Get,
                    $"/_matrix/client/v3/presence/{Uri.EscapeDataString(userId)}/status",
                    null, ct);
                if (!resp.IsSuccessStatusCode) return;
                var j = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                var state = PropStr(j, "presence") ?? "offline";
                long ago = TryProp(j, "last_active_ago", out var la)
                    && la.ValueKind == JsonValueKind.Number
                    && la.TryGetInt64(out var agoMs) ? agoMs : -1;
                var msg = PropStr(j, "status_msg") ?? "";
                lock (Presence)
                {
                    if (!Presence.TryGetValue(userId, out var old)
                        || old.State != state || old.StatusMsg != msg)
                        changed = true;
                    Presence[userId] = (state, ago, msg);
                }
            }
            catch (OperationCanceledException) { throw; }
            catch { /* presence is decoration; never break sync */ }
            finally { gate.Release(); }
        }));
        return changed;
    }

    // Link preview via the homeserver's preview_url endpoint
    // (OpenGraph). Cached per URL including failures, so a dead
    // link is not refetched on every timeline render.
    public async Task<LinkPreview?> FetchLinkPreviewAsync(string url,
        CancellationToken ct = default)
    {
        if (_previewCache.TryGetValue(url, out var cached)) return cached;
        LinkPreview? preview = null;
        try
        {
            var resp = await SendAsync(HttpMethod.Get,
                "/_matrix/client/v3/preview_url?url="
                + Uri.EscapeDataString(url), null, ct);
            if (resp.IsSuccessStatusCode)
            {
                var j = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                string? Og(string key) => PropStr(j, key);
                var title = Og("og:title") ?? "";
                var desc = Og("og:description") ?? "";
                if (title.Length > 0 || desc.Length > 0)
                    preview = new LinkPreview(url, title, desc,
                        Og("og:image"), Og("og:site_name") ?? "");
            }
        }
        catch (OperationCanceledException) { throw; }
        catch { /* no preview card */ }
        _previewCache[url] = preview;
        return preview;
    }

    // Thread roots in a room (MSC3440 /threads), newest activity
    // first. Merges roots into the timeline and records reply
    // counts from unsigned m.relations. Best-effort: servers
    // without threads support return the locally known roots.
    public async Task<List<MatrixEvent>> FetchThreadsAsync(MatrixRoom room,
        CancellationToken ct = default)
    {
        try
        {
            var path = $"/_matrix/client/v1/rooms/{Uri.EscapeDataString(room.Id)}"
                + "/threads?include=all&limit=50";
            var resp = await SendAsync(HttpMethod.Get, path, null, ct);
            if (resp.IsSuccessStatusCode)
            {
                var root = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                if (TryProp(root, "chunk", out var chunk)
                    && chunk.ValueKind == JsonValueKind.Array)
                {
                    var roots = new List<MatrixEvent>();
                    foreach (var ev in chunk.EnumerateArray())
                    {
                        if (ParseEvent(ev, room.Id) is not { } parsed) continue;
                        roots.Add(parsed);
                        if (TryProp(ev, "unsigned", out var un)
                            && TryProp(un, "m.relations", out var rels)
                            && TryProp(rels, "m.thread", out var th)
                            && TryProp(th, "count", out var cnt)
                            && cnt.ValueKind == JsonValueKind.Number
                            && cnt.TryGetInt32(out var tCount))
                            room.ThreadCounts[parsed.Id] = tCount;
                    }
                    MergeEvents(room, roots);
                }
            }
        }
        catch (OperationCanceledException) { throw; }
        catch { /* local roots below */ }
        var replyRoots = room.Timeline
            .Where(e => e.ThreadRootId != null)
            .Select(e => e.ThreadRootId!).ToHashSet();
        return room.Timeline
            .Where(e => replyRoots.Contains(e.Id)
                || room.ThreadCounts.ContainsKey(e.Id))
            .OrderByDescending(e => room.Timeline
                .Where(r => r.ThreadRootId == e.Id)
                .Select(r => r.Ts).DefaultIfEmpty(e.Ts).Max())
            .ToList();
    }

    // All replies in one thread (MSC3440 /relations), merged
    // into the room timeline so counts and the main view agree.
    // Falls back to locally loaded replies when the endpoint
    // fails. Chronological, root not included.
    public async Task<List<MatrixEvent>> FetchThreadRepliesAsync(
        MatrixRoom room, string rootId, CancellationToken ct = default)
    {
        try
        {
            var path = $"/_matrix/client/v1/rooms/{Uri.EscapeDataString(room.Id)}"
                + $"/relations/{Uri.EscapeDataString(rootId)}/m.thread"
                + "?limit=100&dir=b";
            var resp = await SendAsync(HttpMethod.Get, path, null, ct);
            if (resp.IsSuccessStatusCode)
            {
                var root = JsonDocument.Parse(
                    await resp.Content.ReadAsStringAsync(ct)).RootElement;
                if (TryProp(root, "chunk", out var chunk)
                    && chunk.ValueKind == JsonValueKind.Array)
                    MergeEvents(room, chunk.EnumerateArray()
                        .Select(ev => ParseEvent(ev, room.Id)).Where(e => e != null)
                        .Cast<MatrixEvent>());
            }
        }
        catch (OperationCanceledException) { throw; }
        catch { /* local replies below */ }
        return room.Timeline.Where(e => e.ThreadRootId == rootId)
            .OrderBy(e => e.Ts).ToList();
    }

    // Server search gets this long before the UI settles on the
    // local hits it already showed; an unscoped (Home) search
    // on a big account ran past 30s behind a blank panel. Same
    // bound as Eleflant. The 40s HttpClient timeout stays for
    // sync/media.
    public static readonly TimeSpan SearchTimeout =
        TimeSpan.FromSeconds(8);

    // Loaded-timeline hits, synchronously: the panel shows
    // these (under "Searching…") the moment it opens or the
    // term changes, instead of blank until the server answers.
    // Scoped like the server search; edited bodies count
    // (mapped to the original), deduped, newest first.
    public List<(MatrixRoom Room, MatrixEvent Event)> LocalSearch(
        string term, IReadOnlyCollection<string>? roomIds = null) =>
        Rooms.Values
            .Where(r => roomIds == null || roomIds.Contains(r.Id))
            .SelectMany(r => r.Timeline.Where(ev =>
                    ev.Type == "m.room.message"
                    && ev.Body.Contains(term,
                        StringComparison.OrdinalIgnoreCase))
                .Select(ev => (Room: r, Event: ev)))
            .GroupBy(h => h.Room.Id + "\n" + CanonicalEventId(h.Event))
            .Select(g => g.OrderByDescending(h => h.Event.Ts).First())
            .OrderByDescending(h => h.Event.Ts).Take(30).ToList();

    // Server hits plus any local hit the server did not return
    // (search disabled, timed out, or blind inside encrypted
    // rooms where decrypted local timelines can see), one row
    // per message, newest first.
    public static List<(MatrixRoom Room, MatrixEvent Event)>
        MergeSearchHits(
            List<(MatrixRoom Room, MatrixEvent Event)> server,
            List<(MatrixRoom Room, MatrixEvent Event)> local)
    {
        var seen = server.Select(h => h.Room.Id + "\n"
            + CanonicalEventId(h.Event)).ToHashSet();
        return server.Concat(local.Where(h => seen.Add(
                h.Room.Id + "\n" + CanonicalEventId(h.Event))))
            .OrderByDescending(h => h.Event.Ts).Take(60).ToList();
    }

    // Server-side search; loaded-only was too narrow. Scoped to
    // the selected space's rooms when given: an unscoped recent
    // 30 lets hits elsewhere crowd out the space's own match
    // ("lamp" in a space showed no message results). Bounded by
    // SearchTimeout (timeout override is for tests): expiry
    // throws TimeoutException, caller cancellation still throws
    // OperationCanceledException.
    public async Task<List<(MatrixRoom Room, MatrixEvent Event)>> SearchAsync(
        string term, IReadOnlyCollection<string>? roomIds = null,
        CancellationToken ct = default, TimeSpan? timeout = null)
    {
        var bound = timeout ?? SearchTimeout;
        using var limit = CancellationTokenSource
            .CreateLinkedTokenSource(ct);
        limit.CancelAfter(bound);
        var hits = new List<(MatrixRoom Room, MatrixEvent Event)>();
        var filter = new Dictionary<string, object> { ["limit"] = 30 };
        if (roomIds is { Count: > 0 })
            filter["rooms"] = roomIds.ToArray();
        var body = JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["search_categories"] = new Dictionary<string, object>
            {
                ["room_events"] = new Dictionary<string, object>
                {
                    ["search_term"] = term,
                    ["order_by"] = "recent",
                    ["filter"] = filter,
                },
            },
        });
        HttpResponseMessage resp;
        string payload;
        try
        {
            resp = await SendAsync(HttpMethod.Post,
                "/_matrix/client/v3/search", body, limit.Token);
            payload = await resp.Content
                .ReadAsStringAsync(limit.Token);
        }
        catch (OperationCanceledException)
            when (!ct.IsCancellationRequested)
        {
            throw new TimeoutException(
                $"server search timed out after {bound.TotalSeconds:0.#}s");
        }
        if (!resp.IsSuccessStatusCode)
        {
            string detail = payload;
            try
            {
                var err = JsonDocument.Parse(payload).RootElement;
                detail = PropStr(err, "error") ?? payload;
            }
            catch { }
            throw new InvalidOperationException(
                $"search {resp.StatusCode}: {detail}");
        }
        var root = JsonDocument.Parse(payload).RootElement;
        if (!TryProp(root, "search_categories", out var cats)
            || !TryProp(cats, "room_events", out var re)
            || !TryProp(re, "results", out var results)
            || results.ValueKind != JsonValueKind.Array) return hits;
        foreach (var item in results.EnumerateArray())
        {
            if (!TryProp(item, "result", out var ev)) continue;
            if (ParseEvent(ev) is not { } parsed || parsed.RoomId == null) continue;
            if (!Rooms.TryGetValue(parsed.RoomId, out var room))
                Rooms[parsed.RoomId] = room = new MatrixRoom { Id = parsed.RoomId, Name = parsed.RoomId };
            // Original + its edit both index: one hit per message.
            if (hits.Any(h => h.Room.Id == room.Id
                    && CanonicalEventId(h.Event)
                        == CanonicalEventId(parsed)))
                continue;
            hits.Add((room, parsed));
        }
        return hits;
    }

    // Authenticated full media download -> cache file (video playback).
    // fileJson: encrypted-media file object; ciphertext is
    // SHA-256 verified + AES-256-CTR decrypted before caching.
    public async Task<string?> DownloadAsync(string mxc, string hintName,
        string? fileJson = null)
    {
        if (!mxc.StartsWith("mxc://")) return null;
        var parts = mxc[6..].Split('/', 2);
        if (parts.Length != 2) return null;
        var ext = Path.GetExtension(hintName);
        if (ext.Length is 0 or > 6) ext = ".mp4";
        var dir = Path.Combine(Path.GetTempPath(), "elephano-media");
        Directory.CreateDirectory(dir);
        // Keep the original filename (sanitized) so a file tile
        // opened in the OS app shows its real name, not the
        // media id; media id prefix keeps cache entries unique.
        var safe = string.Concat(hintName.Select(ch =>
            char.IsLetterOrDigit(ch) || ch is '.' or '-' or '_'
                ? ch : '_'));
        if (safe.Length == 0 || safe == ext)
            safe = parts[1] + ext.ToLowerInvariant();
        var file = Path.Combine(dir, parts[1]
            + (fileJson == null ? "-" : "-enc-") + safe);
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
                if (bytes.Length == 0) continue; // small files are real
                if (fileJson != null)
                    bytes = MatrixCrypto.DecryptMedia(bytes,
                        JsonDocument.Parse(fileJson).RootElement);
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
    public async Task<string?> ThumbnailAsync(string mxc, int width = 800,
        bool crop = false, string? fileJson = null, int height = 0)
    {
        if (!mxc.StartsWith("mxc://")) return null;
        var parts = mxc[6..].Split('/', 2);
        if (parts.Length != 2) return null;
        var dir = Path.Combine(Path.GetTempPath(), "elephano-media");
        Directory.CreateDirectory(dir);
        // v2: pre-fix crop cache could hold the full-size download
        // fallback (non-square), which then stretched in avatars.
        if (height <= 0) height = width;
        var stem = Path.Combine(dir, parts[1] + "-" + width
            + (height == width ? "" : "x" + height)
            + (crop ? "c2" : "") + (fileJson == null ? "" : "-enc"));
        foreach (var ext in new[] { ".png", ".jpg", ".gif", ".webp" })
            if (File.Exists(stem + ext) && new FileInfo(stem + ext).Length > 0)
                return stem + ext;
        // Crop (avatars): thumbnail endpoints ONLY. Falling back
        // to the full download caches a non-square original under
        // the crop name and avatars render it stretched (bot oval,
        // Robrix squished). No crop -> initial fallback instead.
        // Encrypted media has no server thumbnail: download the
        // ciphertext (thumbnail_file or the file itself) and
        // decrypt locally.
        var paths = fileJson != null ? new[]
        {
            $"/_matrix/client/v1/media/download/{parts[0]}/{parts[1]}",
            $"/_matrix/media/v3/download/{parts[0]}/{parts[1]}",
        } : crop ? new[]
        {
            $"/_matrix/client/v1/media/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=crop",
            $"/_matrix/media/v3/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={width}&method=crop",
        } : new[]
        {
            $"/_matrix/client/v1/media/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={height}&method=scale",
            $"/_matrix/client/v1/media/download/{parts[0]}/{parts[1]}",
            $"/_matrix/media/v3/thumbnail/{parts[0]}/{parts[1]}"
                + $"?width={width}&height={height}&method=scale",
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
                if (fileJson != null)
                    bytes = MatrixCrypto.DecryptMedia(bytes,
                        JsonDocument.Parse(fileJson).RootElement);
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
