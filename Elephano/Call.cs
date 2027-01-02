using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Elephano;

// MatrixRTC listen-only calls. Safety contract, enforced here and
// in the bundled page: no chat sending, no microphone / camera /
// screen publishing, ever. The only writes are call membership
// (legacy org.matrix.msc3401.call.member state, or sticky
// m.rtc.member when the room has an open m.rtc.slot) plus its
// delayed-leave dead man's switch, and only from the explicit
// "Join listen" button. Media is subscribe-only LiveKit in a
// WebView (see docs/calls.md for the route decision).
public sealed record RtcTransport(string Type, string? ServiceUrl,
    string? SfuUrl, string? ServerName = null)
{
    public string Key => (ServiceUrl ?? "") + "|" + (SfuUrl ?? "")
        + "|" + (ServerName ?? "");
    public string Describe() => ServiceUrl != null
        ? $"livekit service {ServiceUrl}"
        : $"livekit SFU {SfuUrl}"
            + (ServerName != null ? $" ({ServerName})" : "");
}

public sealed record CallMember(string UserId, string DeviceId,
    string MemberId, string Intent, long ExpiresAtMs,
    List<RtcTransport> Transports, bool Sticky,
    string SlotId = "m.call#room")
{
    // LiveKit participant identity: legacy is user:device, sticky
    // (MSC4195) is the pseudonymised hash of [sender, member.id].
    public string Identity => Sticky
        ? MatrixClient.LiveKitIdentity(UserId, MemberId)
        : UserId + ":" + DeviceId;
}

public sealed class CallSession
{
    public required string RoomId;
    public required string RoomName;
    public required string MemberId;
    public required bool Sticky;
    public string SlotId = "m.call#room";
    public long CreatedTs;
    public string? DelayedLeaveId;
    public List<(string Url, string Jwt, string Label)> Connections = new();
    public Dictionary<string, string> Names = new();
    public List<string> Warnings = new();
    public CancellationTokenSource Keepalive = new();
}

public sealed partial class MatrixClient
{
    public const string CallSlotId = "m.call#room";
    private bool _stickyExt = true;

    // ---- pure helpers (fixture-tested) ----

    // RTC URLs come from other users' membership events and from
    // discovery: only https/wss, plain http/ws on loopback only,
    // never credentials in the URL (they would leak to the SFU
    // service / show in logs).
    public static bool ValidRtcUrl(string? url, bool websocket)
    {
        if (string.IsNullOrWhiteSpace(url)
            || !Uri.TryCreate(url.Trim(), UriKind.Absolute, out var u)
            || u.UserInfo.Length > 0 || u.Host.Length == 0)
            return false;
        string secure = websocket ? "wss" : "https";
        string plain = websocket ? "ws" : "http";
        return u.Scheme == secure
            || (u.Scheme == plain && u.IsLoopback);
    }

    private static RtcTransport? ParseTransport(JsonElement el)
    {
        if (el.ValueKind != JsonValueKind.Object) return null;
        var type = PropStr(el, "type");
        if (type is not ("livekit" or "m.livekit")) return null;
        var service = PropStr(el, "livekit_service_url")?.TrimEnd('/');
        var sfu = PropStr(el, "url");
        if (service != null && !ValidRtcUrl(service, websocket: false))
            service = null;
        if (sfu != null && !ValidRtcUrl(sfu, websocket: true))
            sfu = null;
        if (service == null && sfu == null) return null;
        return new RtcTransport(type, service, sfu,
            PropStr(el, "server_name"));
    }

    // Every discovery shape in the wild: MSC4143 v1
    // {transports:[...]}, unstable {rtc_transports:[...]},
    // well-known org.matrix.msc4143.rtc_foci as list or single
    // object, and a bare array. Unknown/poison entries skip.
    public static List<RtcTransport> ParseTransports(JsonElement root)
    {
        var list = new List<RtcTransport>();
        void Add(JsonElement el)
        {
            if (el.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in el.EnumerateArray()) Add(item);
                return;
            }
            if (ParseTransport(el) is { } t
                && list.All(x => x.Key != t.Key) && list.Count < 16)
                list.Add(t);
        }
        if (root.ValueKind == JsonValueKind.Array) Add(root);
        else if (root.ValueKind == JsonValueKind.Object)
            foreach (var key in new[] { "transports", "rtc_transports",
                         "org.matrix.msc4143.rtc_foci", "rtc_foci" })
                if (TryProp(root, key, out var v)) Add(v);
        return list;
    }

    public static string LiveKitIdentity(string userId, string memberId)
    {
        // MSC4195: unpadded base64 SHA-256 of canonical JSON
        // [sender, member.id]. Canonical form of a string array
        // is just compact JSON with Matrix string escaping.
        var canonical = JsonSerializer.Serialize(
            new[] { userId, memberId });
        return Convert.ToBase64String(SHA256.HashData(
            Encoding.UTF8.GetBytes(canonical))).TrimEnd('=');
    }

    public static double ClampVolume(double v) =>
        double.IsNaN(v) ? 1.0 : Math.Clamp(v, 0.0, 1.0);

    private static long JsonLong(JsonElement el, string name,
        long fallback = 0) =>
        TryProp(el, name, out var v)
            && v.ValueKind == JsonValueKind.Number
            && v.TryGetInt64(out var n) ? n : fallback;

    // One call membership event (legacy state or sticky) ->
    // member, or null when left / expired / not the room call /
    // malformed. nowMs is injected so fixtures are deterministic.
    public static CallMember? ParseCallMemberEvent(JsonElement ev,
        long nowMs)
    {
        try { return ParseCallMemberCore(ev, nowMs); }
        catch { return null; }
    }

    private static CallMember? ParseCallMemberCore(JsonElement ev,
        long nowMs)
    {
        var type = PropStr(ev, "type");
        var sender = PropStr(ev, "sender");
        if (type == null || string.IsNullOrEmpty(sender)) return null;
        var content = TryProp(ev, "content", out var c)
            && c.ValueKind == JsonValueKind.Object ? c : default;
        if (content.ValueKind != JsonValueKind.Object) return null;
        long origin = JsonLong(ev, "origin_server_ts");

        if (type == "m.rtc.member")
        {
            var slot = PropStr(content, "slot_id") ?? "";
            if (!slot.StartsWith("m.call", StringComparison.Ordinal))
                return null;
            if (!TryProp(content, "member", out var member)
                || PropStr(member, "membership") != "join")
                return null;
            var memberId = PropStr(member, "id");
            if (string.IsNullOrEmpty(memberId)) return null;
            // Sticky expiry: authoritative remaining TTL when the
            // server sent it, else origin + duration, else 1h.
            long expires;
            long remaining = TryProp(ev, "unsigned", out var un)
                ? Math.Max(JsonLong(un, "sticky_duration_remaining_ms"),
                    JsonLong(un, "msc4354_sticky_duration_ttl_ms")) : 0;
            long duration = 0;
            foreach (var key in new[] { "sticky", "msc4354_sticky" })
                if (TryProp(ev, key, out var st))
                    duration = Math.Max(duration,
                        JsonLong(st, "duration_ms"));
            if (remaining > 0) expires = nowMs + remaining;
            else if (origin > 0)
                expires = origin + (duration > 0
                    ? Math.Min(duration, 3_600_000) : 3_600_000);
            else expires = nowMs + 3_600_000;
            if (expires <= nowMs) return null;
            var transports = new List<RtcTransport>();
            if (TryProp(content, "transports", out var tr)
                && TryProp(tr, "published", out var pub))
                transports = ParseTransports(pub);
            string intent = "";
            if (TryProp(content, "application", out var app))
                intent = PropStr(app, "intent") ?? "";
            return new CallMember(sender, "", memberId, intent,
                expires, transports, Sticky: true, slot);
        }

        if (type is not ("org.matrix.msc3401.call.member"
                or "m.call.member"))
            return null;
        // Legacy content is either the membership object itself
        // (Element Call) or {memberships:[...]} (MSC3401 draft).
        JsonElement m = content;
        if (TryProp(content, "memberships", out var ms)
            && ms.ValueKind == JsonValueKind.Array)
        {
            m = default;
            foreach (var item in ms.EnumerateArray())
                if (PropStr(item, "application") is null or "m.call"
                    && (PropStr(item, "call_id") ?? "") == "")
                { m = item; break; }
            if (m.ValueKind != JsonValueKind.Object) return null;
        }
        if (!content.EnumerateObject().Any()) return null; // leave
        var application = PropStr(m, "application");
        if (application != null && application != "m.call")
            return null;
        if ((PropStr(m, "call_id") ?? "") != "") return null;
        var device = PropStr(m, "device_id") ?? "";
        long created = JsonLong(m, "created_ts", origin);
        long expiresMs = JsonLong(m, "expires", 4 * 3_600_000);
        // Clamp hostile timestamps instead of overflowing.
        long expiresAt = created <= 0 ? nowMs + expiresMs
            : created > long.MaxValue - expiresMs
                ? long.MaxValue : created + expiresMs;
        if (expiresAt <= nowMs) return null;
        var foci = new List<RtcTransport>();
        if (TryProp(m, "foci_preferred", out var fp))
            foci = ParseTransports(fp);
        if (foci.Count == 0 && TryProp(m, "focus_active", out var fa))
            foci = ParseTransports(fa);
        return new CallMember(sender, device,
            PropStr(m, "membershipID") ?? sender + ":" + device,
            PropStr(m, "m.call.intent") ?? "", expiresAt, foci,
            Sticky: false);
    }

    // Legacy membership content in the shape Element Call writes.
    // intent "audio" = listen intent; we publish no media, the
    // focus is only where others may subscribe to us (nothing).
    public static string BuildLegacyMembership(string userId,
        string deviceId, string roomId, RtcTransport? transport,
        long? createdTs = null)
    {
        var preferred = new List<Dictionary<string, object?>>();
        if (transport?.ServiceUrl != null)
            preferred.Add(new()
            {
                ["type"] = "livekit",
                ["livekit_service_url"] = transport.ServiceUrl,
                ["livekit_alias"] = roomId,
            });
        else if (transport?.SfuUrl != null)
            preferred.Add(new()
            {
                ["type"] = "livekit",
                ["url"] = transport.SfuUrl,
                ["livekit_alias"] = roomId,
            });
        var content = new Dictionary<string, object?>
        {
            ["application"] = "m.call",
            ["call_id"] = "",
            ["scope"] = "m.room",
            ["device_id"] = deviceId,
            ["membershipID"] = userId + ":" + deviceId,
            ["expires"] = 4 * 3_600_000L,
            ["m.call.intent"] = "audio",
            ["m.call.capabilities"] = new[]
                { "m.render_audio", "m.render_video" },
            ["focus_active"] = new Dictionary<string, object?>
            {
                ["type"] = "livekit",
                ["focus_selection"] = "multi_sfu",
            },
            ["foci_preferred"] = preferred,
        };
        if (createdTs is { } ts) content["created_ts"] = ts;
        return JsonSerializer.Serialize(content);
    }

    // Sticky membership: published is EMPTY (subscribe-only, no
    // media to offer), can_subscribe advertises LiveKit.
    public static string BuildStickyMembership(string memberId,
        bool join) => JsonSerializer.Serialize(join
        ? new Dictionary<string, object?>
        {
            ["slot_id"] = CallSlotId,
            ["member"] = new Dictionary<string, object?>
                { ["id"] = memberId, ["membership"] = "join" },
            ["application"] = new Dictionary<string, object?>
            {
                ["type"] = "m.call",
                ["intent"] = "m.audio",
                ["capabilities"] = new[]
                    { "m.render_audio", "m.render_video" },
            },
            ["transports"] = new Dictionary<string, object?>
            {
                ["published"] = Array.Empty<object>(),
                ["can_subscribe"] = new[] { "m.livekit", "livekit" },
            },
            ["sticky_key"] = memberId,
        }
        : new Dictionary<string, object?>
        {
            ["slot_id"] = CallSlotId,
            ["member"] = new Dictionary<string, object?>
                { ["id"] = memberId, ["membership"] = "leave" },
            ["leave_reason"] = new Dictionary<string, object?>
                { ["code"] = "leave" },
            ["sticky_key"] = memberId,
        });

    public static string LegacyStateKey(string userId, string deviceId) =>
        $"_{userId}_{deviceId}_m.call";

    // Distinct SFU/service targets to connect to: every member's
    // published transport first (that is where their media is),
    // then our discovered ones. Deduped, capped.
    public static List<RtcTransport> SfuTargets(
        IEnumerable<CallMember> members,
        IEnumerable<RtcTransport> discovered)
    {
        var list = new List<RtcTransport>();
        foreach (var t in members.SelectMany(m => m.Transports)
                     .Concat(discovered))
            if (list.All(x => x.Key != t.Key) && list.Count < 8)
                list.Add(t);
        return list;
    }

    // ---- room call state ----

    public List<CallMember> ActiveCallMembers(MatrixRoom room)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var active = room.CallMembers.Values
            .Where(m => m.ExpiresAtMs > now)
            .OrderBy(m => m.UserId).ThenBy(m => m.DeviceId).ToList();
        foreach (var dead in room.CallMembers
                     .Where(kv => kv.Value.ExpiresAtMs <= now)
                     .Select(kv => kv.Key).ToList())
            room.CallMembers.Remove(dead);
        return active;
    }

    // Feed one event (state, timeline, or sticky extension) into
    // the room's call roster. Leave/expired removes the member.
    internal void ApplyCallEvent(MatrixRoom room, JsonElement ev)
    {
        var type = PropStr(ev, "type");
        if (type == "m.rtc.slot")
        {
            if (PropStr(ev, "state_key") == CallSlotId
                && TryProp(ev, "content", out var c))
            {
                room.CallSlotOpen = PropStr(c, "status") == "open";
                room.CallSlotEncryption =
                    TryProp(c, "encryption", out var enc)
                    && PropStr(enc, "type") != null;
            }
            return;
        }
        if (type is not ("org.matrix.msc3401.call.member"
                or "m.call.member" or "m.rtc.member"))
            return;
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var member = ParseCallMemberEvent(ev, now);
        if (member != null)
        {
            room.CallMembers[member.MemberId] = member;
            return;
        }
        // Leave / expired: drop by sender+device or sticky id.
        var sender = PropStr(ev, "sender") ?? "";
        string? stickyId = null;
        if (TryProp(ev, "content", out var content)
            && TryProp(content, "member", out var mem))
            stickyId = PropStr(mem, "id");
        foreach (var key in room.CallMembers
                     .Where(kv => kv.Value.UserId == sender
                         && (stickyId == null
                             || kv.Value.MemberId == stickyId))
                     .Select(kv => kv.Key).ToList())
            room.CallMembers.Remove(key);
    }

    // Full room state (read-only): legacy call members and the
    // slot may sit outside the sliding-sync window.
    public async Task FetchCallStateAsync(MatrixRoom room,
        CancellationToken ct = default)
    {
        var resp = await SendAsync(HttpMethod.Get,
            $"/_matrix/client/v3/rooms/{Uri.EscapeDataString(room.Id)}/state",
            null, ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(
                $"room state {resp.StatusCode}: "
                + await resp.Content.ReadAsStringAsync(ct));
        var root = JsonDocument.Parse(
            await resp.Content.ReadAsStringAsync(ct)).RootElement;
        if (root.ValueKind != JsonValueKind.Array) return;
        // State is authoritative for legacy members + slot:
        // clear those, keep sticky (not in state).
        foreach (var key in room.CallMembers
                     .Where(kv => !kv.Value.Sticky)
                     .Select(kv => kv.Key).ToList())
            room.CallMembers.Remove(key);
        room.CallSlotOpen = false;
        room.CallSlotEncryption = false;
        foreach (var ev in root.EnumerateArray())
        {
            try { ApplyState(room, ev); ApplyCallEvent(room, ev); }
            catch { /* one poison state event skips */ }
        }
    }

    // ---- transport discovery (read-only) ----

    public async Task<(List<RtcTransport> Transports,
        List<string> Notes)> DiscoverTransportsAsync(
        CancellationToken ct = default)
    {
        var found = new List<RtcTransport>();
        var notes = new List<string>();
        void Merge(List<RtcTransport> list, string source)
        {
            int added = 0;
            foreach (var t in list)
                if (found.All(x => x.Key != t.Key))
                { found.Add(t); added++; }
            if (added > 0) notes.Add($"{source}: {added} transport(s)");
        }
        foreach (var path in new[]
                 {
                     "/_matrix/client/v1/rtc/transports",
                     "/_matrix/client/unstable/org.matrix.msc4143/rtc/transports",
                 })
        {
            try
            {
                var resp = await SendAsync(HttpMethod.Get, path, null, ct);
                var text = await resp.Content.ReadAsStringAsync(ct);
                if (!resp.IsSuccessStatusCode)
                { notes.Add($"{path}: {(int)resp.StatusCode}"); continue; }
                Merge(ParseTransports(
                    JsonDocument.Parse(text).RootElement), path);
                if (found.Count > 0) break;
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex) { notes.Add($"{path}: {ex.Message}"); }
        }
        if (found.Count == 0)
        {
            // Legacy well-known foci (pre-MSC4143 endpoint). The
            // server name in the session URL may differ from the
            // homeserver base; well-known lives on the base host
            // for matrix.org-style deployments and on the server
            // name otherwise — try the base first.
            try
            {
                var text = await _http.GetStringAsync(
                    Session.Homeserver + "/.well-known/matrix/client", ct);
                Merge(ParseTransports(
                    JsonDocument.Parse(text).RootElement),
                    ".well-known rtc_foci");
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex)
            { notes.Add($".well-known: {ex.Message}"); }
        }
        return (found, notes);
    }

    // ---- join listen (explicit button only; writes membership) ----

    private async Task<(int Status, string Text)> SendRawAsync(
        HttpMethod method, string path, string? json,
        CancellationToken ct)
    {
        var resp = await SendAsync(method, path, json, ct);
        return ((int)resp.StatusCode,
            await resp.Content.ReadAsStringAsync(ct));
    }

    private string TxnId() => "elephano-call-"
        + Guid.NewGuid().ToString("N")[..16];

    private async Task PublishMembershipAsync(CallSession session,
        RtcTransport? own, CancellationToken ct)
    {
        string room = Uri.EscapeDataString(session.RoomId);
        if (session.Sticky)
        {
            var body = BuildStickyMembership(session.MemberId, join: true);
            foreach (var param in new[] { "sticky_duration_ms",
                         "org.matrix.msc4354.sticky_duration_ms" })
            {
                var (status, text) = await SendRawAsync(HttpMethod.Put,
                    $"/_matrix/client/v3/rooms/{room}/send/m.rtc.member/"
                    + $"{TxnId()}?{param}=3600000", body, ct);
                if (status is >= 200 and < 300) return;
                if (param == "org.matrix.msc4354.sticky_duration_ms")
                    throw new InvalidOperationException(
                        $"join membership {status}: {text}");
            }
            return;
        }
        var key = Uri.EscapeDataString(
            LegacyStateKey(Session.UserId, Session.DeviceId));
        var (s2, t2) = await SendRawAsync(HttpMethod.Put,
            $"/_matrix/client/v3/rooms/{room}/state/"
            + $"org.matrix.msc3401.call.member/{key}",
            BuildLegacyMembership(Session.UserId, Session.DeviceId,
                session.RoomId, own,
                session.CreatedTs > 0 ? session.CreatedTs : null), ct);
        if (s2 is < 200 or >= 300)
            throw new InvalidOperationException(
                $"join membership {s2}: {t2}");
    }

    private async Task SendLeaveAsync(CallSession session,
        CancellationToken ct)
    {
        string room = Uri.EscapeDataString(session.RoomId);
        if (session.Sticky)
            await SendRawAsync(HttpMethod.Put,
                $"/_matrix/client/v3/rooms/{room}/send/m.rtc.member/"
                + $"{TxnId()}?sticky_duration_ms=3600000",
                BuildStickyMembership(session.MemberId, join: false), ct);
        else
        {
            var key = Uri.EscapeDataString(
                LegacyStateKey(Session.UserId, Session.DeviceId));
            await SendRawAsync(HttpMethod.Put,
                $"/_matrix/client/v3/rooms/{room}/state/"
                + $"org.matrix.msc3401.call.member/{key}", "{}", ct);
        }
    }

    // MSC4140 delayed leave: if we vanish, the homeserver sends
    // the leave for us. Best-effort — expiry is the backstop.
    private async Task ScheduleDelayedLeaveAsync(
        CallSession session, CancellationToken ct)
    {
        try
        {
            string room = Uri.EscapeDataString(session.RoomId);
            var payload = session.Sticky
                ? new Dictionary<string, object?>
                {
                    ["delay"] = 30_000,
                    ["sticky_duration_ms"] = 3_600_000,
                    ["content"] = JsonDocument.Parse(
                        BuildStickyMembership(session.MemberId,
                            join: false)).RootElement,
                }
                : new Dictionary<string, object?>
                {
                    ["delay"] = 30_000,
                    ["state_key"] = LegacyStateKey(
                        Session.UserId, Session.DeviceId),
                    ["content"] = new Dictionary<string, object?>(),
                };
            var type = session.Sticky
                ? "m.rtc.member" : "org.matrix.msc3401.call.member";
            var (status, text) = await SendRawAsync(HttpMethod.Put,
                $"/_matrix/client/v3/rooms/{room}/delayed_event/"
                + $"{type}/{TxnId()}",
                JsonSerializer.Serialize(payload), ct);
            if (status is >= 200 and < 300)
                session.DelayedLeaveId = PropStr(
                    JsonDocument.Parse(text).RootElement, "delay_id");
            else session.Warnings.Add(
                $"delayed leave unavailable ({status}); "
                + "membership expiry is the backstop");
        }
        catch (Exception ex)
        {
            session.Warnings.Add(
                "delayed leave unavailable: " + ex.Message);
        }
    }

    private async Task<JsonElement> OpenIdTokenAsync(
        CancellationToken ct)
    {
        var (status, text) = await SendRawAsync(HttpMethod.Post,
            "/_matrix/client/v3/user/"
            + Uri.EscapeDataString(Session.UserId)
            + "/openid/request_token", "{}", ct);
        if (status is < 200 or >= 300)
            throw new InvalidOperationException(
                $"openid token {status}: {text}");
        return JsonDocument.Parse(text).RootElement.Clone();
    }

    // Token for one target. Service URL -> lk-jwt-service with an
    // OpenID token (never the Matrix access token). Bare SFU URL
    // -> homeserver MSC4195 get_token.
    private async Task<(string Url, string Jwt)> TokenForAsync(
        CallSession session, RtcTransport target,
        Func<Task<JsonElement>> openId, CancellationToken ct)
    {
        var errors = new List<string>();
        if (target.ServiceUrl != null)
        {
            var token = await openId();
            var attempts = session.Sticky
                ? new[]
                {
                    ("/get_token", (object)new Dictionary<string, object?>
                    {
                        ["room_id"] = session.RoomId,
                        ["slot_id"] = session.SlotId,
                        ["openid_token"] = token,
                        ["member"] = new Dictionary<string, object?>
                        {
                            ["id"] = session.MemberId,
                            ["claimed_device_id"] = Session.DeviceId,
                        },
                    }),
                    ("/sfu/get", (object)new Dictionary<string, object?>
                    {
                        ["room"] = session.RoomId,
                        ["openid_token"] = token,
                        ["device_id"] = Session.DeviceId,
                    }),
                }
                : new[]
                {
                    ("/sfu/get", (object)new Dictionary<string, object?>
                    {
                        ["room"] = session.RoomId,
                        ["openid_token"] = token,
                        ["device_id"] = Session.DeviceId,
                    }),
                    ("/get_token", (object)new Dictionary<string, object?>
                    {
                        ["room_id"] = session.RoomId,
                        ["slot_id"] = session.SlotId,
                        ["openid_token"] = token,
                        ["member"] = new Dictionary<string, object?>
                        {
                            ["id"] = session.MemberId,
                            ["claimed_device_id"] = Session.DeviceId,
                        },
                    }),
                };
            foreach (var (path, body) in attempts)
            {
                try
                {
                    // No Authorization header: _http carries none
                    // by default and SendAsync (which adds it) is
                    // homeserver-only.
                    using var resp = await _http.PostAsync(
                        target.ServiceUrl + path,
                        new StringContent(JsonSerializer.Serialize(body),
                            Encoding.UTF8, "application/json"), ct);
                    var text = await resp.Content.ReadAsStringAsync(ct);
                    if (!resp.IsSuccessStatusCode)
                    {
                        errors.Add($"{path} {(int)resp.StatusCode}");
                        continue;
                    }
                    var root = JsonDocument.Parse(text).RootElement;
                    var url = PropStr(root, "url");
                    var jwt = PropStr(root, "jwt");
                    if (jwt != null && ValidRtcUrl(url, websocket: true))
                        return (url!, jwt);
                    errors.Add($"{path}: no usable url/jwt");
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex) { errors.Add($"{path}: {ex.Message}"); }
            }
        }
        if (target.SfuUrl != null)
        {
            var serverName = target.ServerName
                ?? (Session.UserId.Contains(':')
                    ? Session.UserId[(Session.UserId.IndexOf(':') + 1)..]
                    : null);
            var body = JsonSerializer.Serialize(
                new Dictionary<string, object?>
                {
                    ["server_name"] = serverName,
                    ["url"] = target.SfuUrl,
                    ["room_id"] = session.RoomId,
                    ["slot_id"] = session.SlotId,
                    ["member_id"] = session.MemberId,
                });
            foreach (var path in new[]
                     {
                         "/_matrix/client/v1/rtc/livekit/get_token",
                         "/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token",
                     })
            {
                var (status, text) = await SendRawAsync(
                    HttpMethod.Post, path, body, ct);
                if (status is >= 200 and < 300
                    && PropStr(JsonDocument.Parse(text).RootElement,
                        "jwt") is { } jwt)
                    return (target.SfuUrl, jwt);
                errors.Add($"get_token {status}");
            }
        }
        throw new InvalidOperationException(
            $"no LiveKit token from {target.Describe()} "
            + $"({string.Join(", ", errors)})");
    }

    public async Task<CallSession> JoinListenAsync(MatrixRoom room,
        List<RtcTransport> discovered, CancellationToken ct = default)
    {
        var members = ActiveCallMembers(room);
        var targets = SfuTargets(members, discovered);
        if (targets.Count == 0)
            throw new InvalidOperationException(
                "No LiveKit transport discovered for this room "
                + "(no member foci, no rtc/transports, "
                + "no well-known rtc_foci).");
        bool sticky = room.CallSlotOpen;
        var session = new CallSession
        {
            RoomId = room.Id,
            RoomName = room.Name,
            Sticky = sticky,
            MemberId = sticky
                ? B64Url(RandomNumberGenerator.GetBytes(16))
                : Session.UserId + ":" + Session.DeviceId,
            CreatedTs = DateTimeOffset.UtcNow
                .ToUnixTimeMilliseconds(),
        };
        if (room.Encrypted || room.CallSlotEncryption)
            session.Warnings.Add(
                "Encrypted room: call media is end-to-end "
                + "encrypted and Elephano has no E2EE keys yet — "
                + "tiles may stay black/silent.");
        foreach (var m in members)
            session.Names[m.Identity] = UserNames.GetValueOrDefault(
                m.UserId, room.MemberNames.GetValueOrDefault(
                    m.UserId, m.UserId));
        session.Names[sticky
            ? LiveKitIdentity(Session.UserId, session.MemberId)
            : session.MemberId] = "You (listening)";

        // Membership first: never lurk on the SFU unannounced.
        await PublishMembershipAsync(session,
            discovered.FirstOrDefault(), ct);
        try
        {
            JsonElement? openId = null;
            async Task<JsonElement> OpenId() =>
                openId ??= await OpenIdTokenAsync(ct);
            foreach (var target in targets)
            {
                try
                {
                    var (url, jwt) = await TokenForAsync(
                        session, target, OpenId, ct);
                    if (session.Connections.All(c => c.Url != url))
                        session.Connections.Add(
                            (url, jwt, target.Describe()));
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex)
                { session.Warnings.Add(ex.Message); }
            }
            if (session.Connections.Count == 0)
                throw new InvalidOperationException(
                    "Membership published but no SFU token could "
                    + "be obtained; leaving again. "
                    + string.Join(" ", session.Warnings));
        }
        catch
        {
            try { await SendLeaveAsync(session, default); }
            catch { /* expiry backstop */ }
            throw;
        }
        await ScheduleDelayedLeaveAsync(session, ct);
        _ = KeepaliveAsync(session);
        return session;
    }

    // Restart the delayed leave; refresh sticky membership well
    // before its 1h stickiness lapses. Legacy membership lives
    // 4h from created_ts and is not refreshed (Element parity:
    // the delayed leave is the lifecycle).
    private async Task KeepaliveAsync(CallSession session)
    {
        var ct = session.Keepalive.Token;
        var lastSticky = DateTime.UtcNow;
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(10), ct);
                if (session.DelayedLeaveId != null)
                    try
                    {
                        await SendRawAsync(HttpMethod.Post,
                            "/_matrix/client/v1/delayed_events/"
                            + Uri.EscapeDataString(
                                session.DelayedLeaveId) + "/restart",
                            "{}", ct);
                    }
                    catch { /* next tick retries */ }
                if (session.Sticky
                    && DateTime.UtcNow - lastSticky
                        > TimeSpan.FromMinutes(20))
                {
                    await PublishMembershipAsync(session, null, ct);
                    lastSticky = DateTime.UtcNow;
                }
            }
        }
        catch (OperationCanceledException) { }
        catch { /* leave/expiry still bounds membership */ }
    }

    public async Task LeaveListenAsync(CallSession session)
    {
        session.Keepalive.Cancel();
        if (session.DelayedLeaveId != null)
            try
            {
                await SendRawAsync(HttpMethod.Post,
                    "/_matrix/client/v1/delayed_events/"
                    + Uri.EscapeDataString(session.DelayedLeaveId)
                    + "/cancel", "{}", default);
            }
            catch { /* leave below still sent */ }
        await SendLeaveAsync(session, default);
    }
}

// The subscribe-only call page. livekitJs is the bundled
// livekit-client UMD build (Apache-2.0, see
// Assets/Call/NOTICE.txt); it is inlined so the page works
// offline and no CDN ever sees the SFU token. getUserMedia /
// getDisplayMedia are stubbed to reject before the SDK loads:
// this page cannot capture mic/camera/screen even if a future
// edit asked it to.
public static class CallPage
{
    public static string Html(string livekitJs) =>
        Template.Replace("__LIVEKIT_JS__", livekitJs);

    private const string Template = """
<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
 body{margin:0;background:#151019;color:#ede7f6;font-family:system-ui,sans-serif}
 #status{padding:8px 10px;font-size:13px;color:#b9a8cc}
 #sound{display:none;margin:0 10px 8px;padding:10px 14px;border:0;border-radius:18px;background:#6d4c9f;color:#fff;font-size:15px}
 #grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:10px;padding:10px}
 .tile{background:#241b30;border-radius:12px;padding:8px;border:2px solid transparent}
 .tile.speaking{border-color:#7ee787}
 .tile.screen{grid-column:span 2}
 .tile video{width:100%;aspect-ratio:16/9;background:#000;border-radius:8px;object-fit:contain}
 .name{font-weight:600;margin:4px 0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
 .src{font-size:11px;color:#b9a8cc}
 .vol{display:flex;align-items:center;gap:6px;font-size:12px;margin-top:4px}
 .vol input{flex:1}
 footer{padding:0 10px 10px;font-size:11px;color:#8e7ca8}
</style>
<script>
 // Subscribe-only guard, installed before the SDK loads.
 if (navigator.mediaDevices) {
   const deny = () => Promise.reject(new Error(
     "Elephano listen-only: capture is disabled"));
   navigator.mediaDevices.getUserMedia = deny;
   if (navigator.mediaDevices.getDisplayMedia)
     navigator.mediaDevices.getDisplayMedia = deny;
 }
</script>
<script>__LIVEKIT_JS__</script>
</head><body>
<div id="status">Not connected.</div>
<button id="sound">Tap to enable sound</button>
<div id="grid"></div>
<footer>Listen-only: nothing is published. Per-track volume
0–100% (no boost). Screenshare audio is kept stereo as
published; nothing here downmixes to mono.</footer>
<script>
const LK = window.LivekitClient;
const tiles = new Map(); // conn|identity -> {el, videos, vols}
const rooms = [];
let names = {};
const savedVol = {};
try { Object.assign(savedVol,
  JSON.parse(localStorage.getItem("elephano-vol") || "{}")); }
catch (e) {}
function post(msg) {
  try {
    if (window.chrome && chrome.webview)
      chrome.webview.postMessage(msg);
    else if (window.unoWebView)
      unoWebView.postMessage(JSON.stringify(msg));
    else if (window.webkit && webkit.messageHandlers
        && webkit.messageHandlers.unoWebView)
      webkit.messageHandlers.unoWebView
        .postMessage(JSON.stringify(msg));
  } catch (e) {}
}
function setStatus(s) {
  document.getElementById("status").textContent = s;
  post({ kind: "status", text: s });
}
function sourceLabel(pub) {
  const s = String(pub.source || "");
  if (s.includes("screen_share_audio")
      || s === "screenShareAudio") return "Screenshare audio";
  if (s.includes("screen_share") || s === "screenShare")
    return "Screenshare";
  if (s.includes("camera")) return "Camera";
  if (s.includes("microphone")) return "Microphone";
  return pub.kind === "audio" ? "Audio" : "Video";
}
function isScreen(pub) {
  return sourceLabel(pub).startsWith("Screenshare")
    && pub.kind === "video";
}
function tileFor(conn, participant) {
  const key = conn + "|" + participant.identity;
  let t = tiles.get(key);
  if (t) return t;
  const el = document.createElement("div");
  el.className = "tile";
  const name = document.createElement("div");
  name.className = "name";
  name.textContent = names[participant.identity]
    || participant.identity;
  name.title = participant.identity;
  const videos = document.createElement("div");
  const vols = document.createElement("div");
  el.append(name, videos, vols);
  document.getElementById("grid").appendChild(el);
  t = { el, videos, vols, key };
  tiles.set(key, t);
  return t;
}
function dropTile(conn, identity) {
  const key = conn + "|" + identity;
  const t = tiles.get(key);
  if (t) { t.el.remove(); tiles.delete(key); }
}
function addTrack(conn, track, pub, participant) {
  const t = tileFor(conn, participant);
  const label = sourceLabel(pub);
  if (pub.kind === "video") {
    if (isScreen(pub)) t.el.classList.add("screen");
    const wrap = document.createElement("div");
    const cap = document.createElement("div");
    cap.className = "src"; cap.textContent = label;
    const el = track.attach();
    el.autoplay = true; el.playsInline = true; el.muted = true;
    wrap.append(cap, el);
    wrap.dataset.sid = pub.trackSid;
    t.videos.appendChild(wrap);
    el.play().catch(() => {});
  } else if (pub.kind === "audio") {
    const el = track.attach();
    el.autoplay = true;
    el.style.display = "none";
    document.body.appendChild(el);
    const row = document.createElement("div");
    row.className = "vol";
    row.dataset.sid = pub.trackSid;
    const cap = document.createElement("span");
    cap.textContent = label;
    const slider = document.createElement("input");
    slider.type = "range"; slider.min = "0"; slider.max = "100";
    const volKey = participant.identity + "|" + label;
    const initial = Math.min(1, Math.max(0,
      savedVol[volKey] ?? 1));
    slider.value = String(Math.round(initial * 100));
    const pct = document.createElement("span");
    pct.textContent = slider.value + "%";
    // RemoteAudioTrack.setVolume: gain/element volume for this
    // track only, 0..1. Applied on subscribe and on slide.
    track.setVolume(initial);
    slider.addEventListener("input", () => {
      const v = Number(slider.value) / 100;
      track.setVolume(v);
      pct.textContent = slider.value + "%";
      savedVol[volKey] = v;
      try { localStorage.setItem("elephano-vol",
        JSON.stringify(savedVol)); } catch (e) {}
    });
    row.append(cap, slider, pct);
    t.vols.appendChild(row);
    el.play().catch(() => showSound());
  }
  post({ kind: "tracks", count: tiles.size });
}
function removeTrack(conn, track, pub, participant) {
  track.detach().forEach(el => el.remove());
  const t = tiles.get(conn + "|" + participant.identity);
  if (!t) return;
  t.videos.querySelectorAll("[data-sid]").forEach(w => {
    if (w.dataset.sid === pub.trackSid) w.remove();
  });
  t.vols.querySelectorAll("[data-sid]").forEach(w => {
    if (w.dataset.sid === pub.trackSid) w.remove();
  });
}
function showSound() {
  document.getElementById("sound").style.display = "block";
}
document.getElementById("sound").addEventListener("click",
  async () => {
    for (const r of rooms) { try { await r.startAudio(); }
      catch (e) {} }
    document.querySelectorAll("audio").forEach(a =>
      a.play().catch(() => {}));
    document.getElementById("sound").style.display = "none";
  });
window.elephanoJoin = async (cfg) => {
  names = cfg.names || {};
  setStatus("Connecting to " + cfg.connections.length
    + " SFU(s), subscribe-only…");
  let connected = 0;
  for (let i = 0; i < cfg.connections.length; i++) {
    const c = cfg.connections[i];
    const room = new LK.Room({ adaptiveStream: true });
    rooms.push(room);
    room.on(LK.RoomEvent.TrackSubscribed,
      (track, pub, participant) =>
        addTrack(i, track, pub, participant));
    room.on(LK.RoomEvent.TrackUnsubscribed,
      (track, pub, participant) =>
        removeTrack(i, track, pub, participant));
    room.on(LK.RoomEvent.ParticipantDisconnected,
      (participant) => dropTile(i, participant.identity));
    room.on(LK.RoomEvent.ActiveSpeakersChanged, (speakers) => {
      const speaking = new Set(speakers.map(s => s.identity));
      tiles.forEach((t, key) => {
        if (!key.startsWith(i + "|")) return;
        t.el.classList.toggle("speaking",
          speaking.has(key.slice(key.indexOf("|") + 1)));
      });
    });
    room.on(LK.RoomEvent.AudioPlaybackStatusChanged, () => {
      if (!room.canPlaybackAudio) showSound();
    });
    room.on(LK.RoomEvent.Disconnected, (reason) =>
      setStatus("SFU disconnected"
        + (reason ? ": " + reason : "")));
    try {
      await room.connect(c.url, c.jwt,
        { autoSubscribe: true });
      connected++;
      // Belt and braces: assert nothing local is published.
      const local = room.localParticipant;
      const published = local
        ? local.trackPublications.size : 0;
      post({ kind: "connected", sfu: c.label,
        participants: room.remoteParticipants.size,
        localPublished: published });
      room.remoteParticipants.forEach(p =>
        tileFor(i, p));
      if (!room.canPlaybackAudio) showSound();
    } catch (e) {
      post({ kind: "error",
        text: "SFU connect failed (" + c.label + "): "
          + (e && e.message ? e.message : e) });
    }
  }
  setStatus(connected > 0
    ? "Listening (subscribe-only) on " + connected + " SFU(s)."
    : "Could not connect to any SFU.");
  return connected;
};
window.elephanoLeave = async () => {
  for (const r of rooms) { try { await r.disconnect(); }
    catch (e) {} }
  rooms.length = 0;
  tiles.forEach(t => t.el.remove());
  tiles.clear();
  setStatus("Left the call.");
};
post({ kind: "ready" });
</script></body></html>
""";
}
