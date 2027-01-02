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


// ---- E2EE: canonical JSON, SSSS, recovery key, media AES-CTR,
// ---- backup PkEncryption, to-device dispatch -> timeline decrypt.
{
    var canon = MatrixCrypto.CanonicalJson(JsonDocument.Parse(
        """{"b":1,"a":{"d":[true,null],"c":"x\ny"},"signatures":{"@u:s":{"ed25519:D":"sig"}}}""")
        .RootElement);
    Check(canon == """{"a":{"c":"x\ny","d":[true,null]},"b":1,"signatures":{"@u:s":{"ed25519:D":"sig"}}}""",
        "canonical JSON sorts keys, minimal escaping");
    var signable = MatrixCrypto.SignableJson(JsonDocument.Parse(
        """{"unsigned":{"age":1},"a":2,"signatures":{}}""").RootElement);
    Check(signable == """{"a":2}""",
        "signable JSON strips signatures+unsigned");

    var storageKey = MatrixCrypto.B64Decode(
        "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8");
    var (iv, ciphertext, mac) = MatrixCrypto.SsssEncrypt(
        storageKey, "m.megolm_backup.v1", "c2VjcmV0");
    Check(MatrixCrypto.SsssDecrypt(storageKey, "m.megolm_backup.v1",
            iv, ciphertext, mac) == "c2VjcmV0",
        "SSSS aes-hmac-sha2 round-trip");
    bool wrongKeyFails = false;
    try
    {
        MatrixCrypto.SsssDecrypt(new byte[32], "m.megolm_backup.v1",
            iv, ciphertext, mac);
    }
    catch { wrongKeyFails = true; }
    Check(wrongKeyFails, "SSSS wrong key fails MAC");
    // Key check value: iv/mac over 32 zero bytes, info="".
    var (checkIv, _, checkMac) = MatrixCrypto.SsssEncrypt(
        storageKey, "", new string('\0', 32));
    Check(MatrixCrypto.SsssCheckKey(storageKey, checkIv, checkMac),
        "SSSS key check value verifies");
    Check(!MatrixCrypto.SsssCheckKey(new byte[32], checkIv, checkMac),
        "SSSS key check rejects wrong key");
    var passKey = MatrixCrypto.PassphraseKey("correct horse",
        MatrixCrypto.B64(new byte[16]), 1000);
    var (pIv, pCt, pMac) = MatrixCrypto.SsssEncrypt(
        passKey, "m.cross_signing.master", "c2VlZA");
    Check(MatrixCrypto.SsssDecrypt(
            MatrixCrypto.PassphraseKey("correct horse",
                MatrixCrypto.B64(new byte[16]), 1000),
            "m.cross_signing.master", pIv, pCt, pMac) == "c2VlZA",
        "SSSS passphrase PBKDF2 round-trip");

    var recovery = MatrixCrypto.EncodeRecoveryKey(storageKey);
    Check(MatrixCrypto.DecodeRecoveryKey(recovery)
            .SequenceEqual(storageKey),
        "recovery key base58 round-trip");
    bool parityFails = false;
    try
    {
        var chars = recovery.Replace(" ", "").ToCharArray();
        chars[^1] = chars[^1] == '1' ? '2' : '1';
        MatrixCrypto.DecodeRecoveryKey(new string(chars));
    }
    catch { parityFails = true; }
    Check(parityFails, "recovery key parity check catches typo");

    // NIST SP 800-38A F.5.5 AES-256-CTR vector.
    var nistKey = Convert.FromHexString(
        "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4");
    var nistIv = Convert.FromHexString("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
    var nistPt = Convert.FromHexString("6bc1bee22e409f96e93d7e117393172a");
    var nistCt = MatrixCrypto.AesCtr(nistKey, nistIv, nistPt);
    Check(Convert.ToHexString(nistCt).ToLowerInvariant()
            == "601ec313775789a5b7a7f504bbf3d228",
        "AES-256-CTR matches NIST vector");
    // Encrypted media: hash verified before decrypt.
    var mediaPlain = System.Text.Encoding.UTF8.GetBytes("fake-jpeg-bytes");
    var mediaKey = new byte[32];
    var mediaIv = new byte[16];
    var mediaCt = MatrixCrypto.AesCtr(mediaKey, mediaIv, mediaPlain);
    var fileObj = JsonDocument.Parse($$"""
        {"url":"mxc://example.org/enc","iv":"{{MatrixCrypto.B64(mediaIv)}}",
         "hashes":{"sha256":"{{MatrixCrypto.B64(
            System.Security.Cryptography.SHA256.HashData(mediaCt))}}"},
         "key":{"kty":"oct","alg":"A256CTR","ext":true,
                "k":"{{MatrixCrypto.B64(mediaKey).Replace('+', '-').Replace('/', '_')}}"},
         "v":"v2"}
        """).RootElement;
    Check(MatrixCrypto.DecryptMedia(mediaCt, fileObj)
            .SequenceEqual(mediaPlain),
        "encrypted media decrypts with hash check");
    bool hashFails = false;
    try
    {
        var tampered = (byte[])mediaCt.Clone();
        tampered[0] ^= 1;
        MatrixCrypto.DecryptMedia(tampered, fileObj);
    }
    catch { hashFails = true; }
    Check(hashFails, "encrypted media tamper fails SHA-256");

    bool nativeExpected = Environment.GetEnvironmentVariable(
        "ELEPHANO_CRYPTO_LIB") != null;
    Check(CryptoNative.Available || !nativeExpected,
        "crypto native available when ELEPHANO_CRYPTO_LIB set");
    if (CryptoNative.Available)
    {
        // Backup session_data PkEncryption round-trip (the shape
        // /room_keys returns), then megolm import of the payload.
        var pk = CryptoNative.Call(new { op = "pk_new" });
        var backupPlain = """{"algorithm":"m.megolm.v1.aes-sha2","room_id":"!r:s","session_id":"sid","session_key":"x"}""";
        var pkEnc = CryptoNative.Call(new
        {
            op = "pk_encrypt",
            public_key = pk.GetProperty("public_key").GetString(),
            plaintext = MatrixCrypto.B64(
                System.Text.Encoding.UTF8.GetBytes(backupPlain)),
        });
        var pkDec = CryptoNative.Call(new
        {
            op = "pk_decrypt",
            secret_key = pk.GetProperty("secret_key").GetString(),
            ciphertext = pkEnc.GetProperty("ciphertext").GetString(),
            mac = pkEnc.GetProperty("mac").GetString(),
            ephemeral = pkEnc.GetProperty("ephemeral").GetString(),
        });
        Check(System.Text.Encoding.UTF8.GetString(MatrixCrypto.B64Decode(
                pkDec.GetProperty("plaintext").GetString()!)) == backupPlain,
            "backup PkEncryption session_data round-trip");

        // Full dispatch: Alice Olm-encrypts an m.room_key to this
        // device; the to-device queue imports the megolm session;
        // a sync timeline m.room.encrypted then decrypts.
        var e2eeClient = new MatrixClient();
        typeof(MatrixClient).GetProperty("Session")!
            .GetSetMethod(true)!.Invoke(e2eeClient, new object[]
            {
                new MatrixSession
                {
                    Homeserver = "https://example.org",
                    UserId = "@bob:example.org",
                    DeviceId = "BOBDEVICE",
                    AccessToken = "test",
                },
            });
        e2eeClient.Crypto.Init();
        Check(e2eeClient.Crypto.Ready, "crypto identity initializes");
        var pickleKey = MatrixCrypto.B64(new byte[32]);
        var aliceAcct = CryptoNative.Call(new
        {
            op = "account_new", pickle_key = pickleKey,
        });
        var megolm = CryptoNative.Call(new
        {
            op = "megolm_create", pickle_key = pickleKey,
        });
        var roomKeyPlain = new System.Text.Json.Nodes.JsonObject
        {
            ["type"] = "m.room_key",
            ["content"] = new System.Text.Json.Nodes.JsonObject
            {
                ["algorithm"] = "m.megolm.v1.aes-sha2",
                ["room_id"] = "!enc:example.org",
                ["session_id"] = megolm.GetProperty("session_id").GetString(),
                ["session_key"] = megolm.GetProperty("session_key").GetString(),
            },
            ["sender"] = "@alice:example.org",
            ["recipient"] = "@bob:example.org",
            ["keys"] = new System.Text.Json.Nodes.JsonObject
            {
                ["ed25519"] = aliceAcct.GetProperty("ed25519").GetString(),
            },
            ["recipient_keys"] = new System.Text.Json.Nodes.JsonObject
            {
                ["ed25519"] = e2eeClient.Crypto.Ed25519,
            },
        }.ToJsonString();
        var encryptedEvent = CryptoNative.Call(new
        {
            op = "megolm_encrypt",
            pickle_key = pickleKey,
            pickle = megolm.GetProperty("pickle").GetString(),
            plaintext = MatrixCrypto.B64(System.Text.Encoding.UTF8
                .GetBytes("""{"type":"m.room.message","content":{"msgtype":"m.text","body":"secret hello"},"room_id":"!enc:example.org"}""")),
        });
        var syncJson = new System.Text.Json.Nodes.JsonObject
        {
            ["pos"] = "p1",
            ["rooms"] = new System.Text.Json.Nodes.JsonObject
            {
                ["!enc:example.org"] = new System.Text.Json.Nodes.JsonObject
                {
                    ["name"] = "Enc",
                    ["timeline"] = new System.Text.Json.Nodes.JsonArray
                    {
                        new System.Text.Json.Nodes.JsonObject
                        {
                            ["event_id"] = "$enc1",
                            ["sender"] = "@alice:example.org",
                            ["type"] = "m.room.encrypted",
                            ["origin_server_ts"] = 1700000000000L,
                            ["content"] = new System.Text.Json.Nodes.JsonObject
                            {
                                ["algorithm"] = "m.megolm.v1.aes-sha2",
                                ["session_id"] = megolm.GetProperty("session_id").GetString(),
                                ["sender_key"] = aliceAcct.GetProperty("curve25519").GetString(),
                                ["ciphertext"] = encryptedEvent.GetProperty("ciphertext").GetString(),
                            },
                        },
                    },
                },
            },
        }.ToJsonString();
        e2eeClient.ApplySync(JsonDocument.Parse(syncJson).RootElement);
        var undecrypted = e2eeClient.Rooms["!enc:example.org"].Timeline[0];
        Check(undecrypted.DecryptError != null
                && undecrypted.Body.Contains("Unable to decrypt"),
            "undecryptable event shows honest reason");
        // Alice claims Bob's one-time key and Olm-encrypts the
        // m.room_key; dispatch imports it and re-decrypts.
        var (_, bobOtk) = e2eeClient.Crypto.GenerateOneTimeKey();
        var olmSent = CryptoNative.Call(new
        {
            op = "olm_encrypt",
            pickle_key = pickleKey,
            account_pickle = aliceAcct.GetProperty("account_pickle").GetString(),
            recipient_key = e2eeClient.Crypto.Curve25519,
            one_time_key = bobOtk,
            plaintext = MatrixCrypto.B64(
                System.Text.Encoding.UTF8.GetBytes(roomKeyPlain)),
        });
        var toDevice = new System.Text.Json.Nodes.JsonObject
        {
            ["sender"] = "@alice:example.org",
            ["type"] = "m.room.encrypted",
            ["content"] = new System.Text.Json.Nodes.JsonObject
            {
                ["algorithm"] = "m.olm.v1.curve25519-aes-sha2",
                ["sender_key"] = aliceAcct.GetProperty("curve25519").GetString(),
                ["ciphertext"] = new System.Text.Json.Nodes.JsonObject
                {
                    [e2eeClient.Crypto.Curve25519] =
                        new System.Text.Json.Nodes.JsonObject
                        {
                            ["type"] = olmSent.GetProperty("message_type").GetInt32(),
                            ["body"] = olmSent.GetProperty("ciphertext").GetString(),
                        },
                },
            },
        }.ToJsonString();
        e2eeClient.Crypto.QueueToDevice(new[] { toDevice });
        await e2eeClient.Crypto.ProcessPendingToDeviceAsync();
        Check(e2eeClient.Crypto.HasMegolmSession(
                megolm.GetProperty("session_id").GetString()!),
            "to-device m.room_key dispatch imports megolm session");
        var decryptedEvent =
            e2eeClient.Rooms["!enc:example.org"].Timeline[0];
        Check(decryptedEvent.WasEncrypted
                && decryptedEvent.Type == "m.room.message"
                && decryptedEvent.Body == "secret hello",
            "megolm import re-decrypts timeline in place");

        // To-device dispatch: verification request is queued,
        // persisted, and surfaces as a pending verification.
        E2ee.VerificationState? seen = null;
        e2eeClient.Crypto.VerificationChanged += s => seen = s;
        e2eeClient.Crypto.QueueToDevice(new[]
        {
            """{"sender":"@bob:example.org","type":"m.key.verification.request","content":{"from_device":"OTHERDEVICE","transaction_id":"txn-test","methods":["m.sas.v1"],"timestamp":1700000000000}}""",
        });
        await e2eeClient.Crypto.ProcessPendingToDeviceAsync();
        Check(seen?.Stage == "requested"
                && seen.PeerDevice == "OTHERDEVICE",
            "to-device verification request dispatch");
    }
}

// ---- Search: unscoped Home "lamp" (blank panel, no
// "Searching…" until retype, then >30s server leg) ----
// Local hits are synchronous, so the panel can show them with
// the indicator on open/type before the server answers.
var localLamp = client.LocalSearch("lamp");
Check(localLamp.Count == 1
        && MatrixClient.CanonicalEventId(localLamp[0].Event)
            == "$markdown",
    "unscoped local search finds lamp once (edit deduped)");
Check(client.LocalSearch("LAMP",
        new[] { "!room:example.org" }).Count == 1
        && client.LocalSearch("lamp",
            new[] { "!elsewhere:example.org" }).Count == 0,
    "local search scoped + case-insensitive");
Check(MatrixClient.MergeSearchHits(localLamp, localLamp).Count == 1,
    "server+local merge dedupes the same message");
Check(MatrixClient.SearchTimeout == TimeSpan.FromSeconds(8),
    "server search bounded at 8s (was the 40s HTTP timeout)");

// Hanging homeserver search: bounded, surfaces as
// TimeoutException (UI keeps the local hits), not a >30s wait.
var hang = new MatrixClient(new StubHandler(async (_, ct) =>
{
    await Task.Delay(Timeout.Infinite, ct);
    throw new InvalidOperationException("unreachable");
}));
hang.Session.Homeserver = "https://example.org";
hang.Session.AccessToken = "tok";
var sw = System.Diagnostics.Stopwatch.StartNew();
string? timeoutError = null;
try
{
    await hang.SearchAsync("lamp",
        timeout: TimeSpan.FromMilliseconds(150));
}
catch (TimeoutException ex) { timeoutError = ex.Message; }
Check(timeoutError != null && sw.Elapsed < TimeSpan.FromSeconds(5),
    "hanging server search times out at the bound");

// Caller cancellation (newer term typed) stays cancellation,
// never misreported as a timeout.
using var callerCts = new CancellationTokenSource(
    TimeSpan.FromMilliseconds(100));
bool callerCancelled = false;
try
{
    await hang.SearchAsync("lamp", ct: callerCts.Token,
        timeout: TimeSpan.FromSeconds(30));
}
catch (OperationCanceledException) { callerCancelled = true; }
catch (TimeoutException) { }
Check(callerCancelled,
    "superseded search cancels as cancellation, not timeout");

// Unscoped request carries no rooms filter; scoped does.
// Response hits parse into the known room.
string? sentBody = null;
var searcher = new MatrixClient(new StubHandler(async (req, ct) =>
{
    sentBody = await req.Content!.ReadAsStringAsync(ct);
    return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
    {
        Content = new StringContent(
            """{"search_categories":{"room_events":{"results":[{"result":{"type":"m.room.message","event_id":"$srv","sender":"@alice:example.org","room_id":"!room:example.org","origin_server_ts":5000,"content":{"msgtype":"m.text","body":"server lamp"}}}]}}}"""),
    };
}));
searcher.Session.Homeserver = "https://example.org";
searcher.Session.AccessToken = "tok";
searcher.Rooms["!room:example.org"] = room;
var serverLamp = await searcher.SearchAsync("lamp");
Check(serverLamp.Count == 1 && serverLamp[0].Event.Id == "$srv"
        && sentBody != null && sentBody.Contains("\"lamp\"")
        && !sentBody.Contains("\"rooms\""),
    "unscoped Home search: no rooms filter, hit parsed");
await searcher.SearchAsync("lamp", new[] { "!room:example.org" });
Check(sentBody != null && sentBody.Contains("\"rooms\"")
        && sentBody.Contains("!room:example.org"),
    "scoped search still sends the rooms filter");

Console.WriteLine(failures == 0 ? "all fixture checks passed"
    : $"{failures} fixture check(s) failed");
return failures == 0 ? 0 : 1;

// Search fixture transport: hanging or canned homeserver.
sealed class StubHandler(
    Func<HttpRequestMessage, CancellationToken,
        Task<HttpResponseMessage>> respond) : HttpMessageHandler
{
    protected override Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request, CancellationToken ct) =>
        respond(request, ct);
}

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
