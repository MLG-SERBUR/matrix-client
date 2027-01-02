using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Elephano;

// End-to-end encryption state + protocol plumbing on top of the
// vodozemac FFI (CryptoNative). Sending room messages stays
// disabled; everything here is key upload, to-device crypto
// plumbing (key requests/sharing, secret sharing, SAS
// verification), decryption, and key backup/SSSS restore.
//
// At rest: the whole store JSON is AES-256-GCM encrypted. The
// store key lives in Windows Credential Locker on Windows; on
// Android it is wrapped by an Android Keystore AES key when
// available, else an app-private file (sandbox-only protection,
// stated honestly in Settings); desktop Linux uses a 0600 file.
// Vodozemac pickles inside the store are additionally encrypted
// with a per-store pickle key.
public sealed partial class E2ee
{
    private readonly MatrixClient _client;
    private readonly object _gate = new();
    private Store _store = new();
    private bool _loaded;
    private bool _processingQueue;
    private int? _serverOtkCount;
    private bool _fallbackUnused = true;

    public string Status { get; private set; } = "not initialized";
    public string LastError { get; private set; } = "";
    public string StoreProtection { get; private set; } = "";
    public event Action? Changed;
    // Verification UI hooks (MainPage renders the panel).
    public event Action<VerificationState>? VerificationChanged;

    internal E2ee(MatrixClient client) => _client = client;

    public bool Ready => _loaded && CryptoNative.Available;
    public string Ed25519 => _store.Ed25519;
    public string Curve25519 => _store.Curve25519;
    public string Fingerprint => MatrixCrypto.Fingerprint(_store.Ed25519);
    public int MegolmSessionCount { get { lock (_gate) return _store.Megolm.Count; } }
    public bool HasBackupSecret { get { lock (_gate) return _store.Secrets.ContainsKey("m.megolm_backup.v1"); } }
    public bool HasCrossSigningSecrets
    {
        get
        {
            lock (_gate) return _store.Secrets.ContainsKey("m.cross_signing.self_signing")
                && _store.Secrets.ContainsKey("m.cross_signing.master");
        }
    }

    private sealed class MegolmEntry
    {
        public string Pickle { get; set; } = "";
        public string RoomId { get; set; } = "";
        public string SenderKey { get; set; } = "";
        public string SenderUser { get; set; } = "";
        public uint FirstKnownIndex { get; set; }
        public bool Forwarded { get; set; }
    }

    private sealed class Store
    {
        public string UserId { get; set; } = "";
        public string DeviceId { get; set; } = "";
        public string PickleKey { get; set; } = "";
        public string AccountPickle { get; set; } = "";
        public string Ed25519 { get; set; } = "";
        public string Curve25519 { get; set; } = "";
        public bool DeviceKeysUploaded { get; set; }
        // sender curve25519 -> olm session pickles
        public Dictionary<string, List<string>> OlmSessions { get; set; } = new();
        // "user|device" -> olm session pickle (outbound-capable)
        public Dictionary<string, string> OlmByDevice { get; set; } = new();
        public Dictionary<string, string> DeviceCurveKeys { get; set; } = new();
        public Dictionary<string, MegolmEntry> Megolm { get; set; } = new();
        // SSSS secret name -> base64 secret (cross-signing seeds,
        // megolm backup curve25519 secret)
        public Dictionary<string, string> Secrets { get; set; } = new();
        public Dictionary<string, string> CrossSigningPublic { get; set; } = new();
        public string BackupVersion { get; set; } = "";
        public string BackupPublicKey { get; set; } = "";
        public List<string> PendingToDevice { get; set; } = new();
        public Dictionary<string, long> RequestedKeys { get; set; } = new();
        public Dictionary<string, string> Withheld { get; set; } = new();
        public HashSet<string> VerifiedDevices { get; set; } = new();
        public Dictionary<string, string> SecretRequests { get; set; } = new();
        public HashSet<string> BackupUploaded { get; set; } = new();
    }

    private static string StoreDir => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Elephano");
    private static string StorePath => Path.Combine(StoreDir, "crypto-store.enc");
    private static string StoreKeyPath => Path.Combine(StoreDir, "crypto-store.key");

    // Synchronous load/create so to-device events can be queued
    // durably before the first sync advances the pos. Key upload
    // and queue processing run async afterwards (StartAsync).
    public void Init()
    {
        lock (_gate)
        {
            if (_loaded) return;
            var session = _client.Session;
            if (string.IsNullOrEmpty(session.UserId)
                || string.IsNullOrEmpty(session.DeviceId))
            {
                Status = "no device id yet";
                return;
            }
            if (!CryptoNative.Available)
            {
                Status = "crypto library (elephano_crypto) missing from this build";
                return;
            }
            try
            {
                var existing = TryLoadStore();
                if (existing != null
                    && existing.UserId == session.UserId
                    && existing.DeviceId == session.DeviceId
                    && existing.AccountPickle.Length > 0)
                {
                    _store = existing;
                    // Validate the pickle still opens; a corrupt
                    // store must surface, not silently re-key
                    // (re-keying orphans every shared session).
                    var keys = CryptoNative.Call(new
                    {
                        op = "account_keys",
                        pickle_key = _store.PickleKey,
                        account_pickle = _store.AccountPickle,
                    });
                    _store.Ed25519 = keys.GetProperty("ed25519").GetString()!;
                    _store.Curve25519 = keys.GetProperty("curve25519").GetString()!;
                }
                else
                {
                    if (existing != null && existing.AccountPickle.Length > 0)
                    {
                        // Different user/device: keep the old store
                        // aside instead of destroying its keys.
                        try
                        {
                            File.Copy(StorePath, StorePath + ".bak", overwrite: true);
                        }
                        catch { }
                    }
                    var pickleKey = MatrixCrypto.B64(
                        RandomNumberGenerator.GetBytes(32));
                    var account = CryptoNative.Call(new
                    {
                        op = "account_new",
                        pickle_key = pickleKey,
                    });
                    _store = new Store
                    {
                        UserId = session.UserId,
                        DeviceId = session.DeviceId,
                        PickleKey = pickleKey,
                        AccountPickle = account.GetProperty("account_pickle").GetString()!,
                        Ed25519 = account.GetProperty("ed25519").GetString()!,
                        Curve25519 = account.GetProperty("curve25519").GetString()!,
                    };
                    SaveLocked();
                }
                _loaded = true;
                Status = $"identity ready · {_store.Megolm.Count} megolm sessions";
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Status = "crypto store failed to open";
            }
        }
        Changed?.Invoke();
    }

    public async Task StartAsync(CancellationToken ct = default)
    {
        Init();
        if (!Ready) return;
        try
        {
            await EnsureKeysUploadedAsync(ct);
            await ProcessPendingToDeviceAsync(ct);
            await AutoRequestMissingKeysAsync(ct);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            LastError = ex.Message;
            Changed?.Invoke();
        }
    }

    // Logout: drop in-memory state. The encrypted store stays on
    // disk bound to user+device; deleting it would orphan keys if
    // the same device signs back in.
    public void Reset()
    {
        lock (_gate)
        {
            _loaded = false;
            _store = new Store();
            _serverOtkCount = null;
            Status = "not initialized";
        }
    }

    // ---- store persistence ----

    private byte[] StoreKey()
    {
#if WINDOWS
        StoreProtection = "Windows Credential Locker";
        var vault = new Windows.Security.Credentials.PasswordVault();
        try
        {
            var c = vault.Retrieve("Elephano", "crypto-store-key");
            c.RetrievePassword();
            return MatrixCrypto.B64Decode(c.Password);
        }
        catch
        {
            var key = RandomNumberGenerator.GetBytes(32);
            vault.Add(new Windows.Security.Credentials.PasswordCredential(
                "Elephano", "crypto-store-key", MatrixCrypto.B64(key)));
            return key;
        }
#else
        Directory.CreateDirectory(StoreDir);
        if (File.Exists(StoreKeyPath))
        {
            var raw = File.ReadAllBytes(StoreKeyPath);
#if __ANDROID__
            var unwrapped = AndroidKeystore.TryUnwrap(raw);
            if (unwrapped != null)
            {
                StoreProtection = "Android Keystore-wrapped key, app-private store";
                return unwrapped;
            }
            if (raw.Length == 32)
            {
                StoreProtection = "app-private key file (sandbox only)";
                return raw;
            }
            throw new InvalidOperationException(
                "crypto store key cannot be unwrapped");
#else
            StoreProtection = "app-private key file (0600)";
            return raw;
#endif
        }
        var fresh = RandomNumberGenerator.GetBytes(32);
#if __ANDROID__
        var wrapped = AndroidKeystore.TryWrap(fresh);
        if (wrapped != null)
        {
            File.WriteAllBytes(StoreKeyPath, wrapped);
            StoreProtection = "Android Keystore-wrapped key, app-private store";
            return fresh;
        }
        StoreProtection = "app-private key file (sandbox only)";
#else
        StoreProtection = "app-private key file (0600)";
#endif
        File.WriteAllBytes(StoreKeyPath, fresh);
        try { File.SetUnixFileMode(StoreKeyPath, UnixFileMode.UserRead | UnixFileMode.UserWrite); } catch { }
        return fresh;
#endif
    }

    private Store? TryLoadStore()
    {
        if (!File.Exists(StorePath)) return null;
        var blob = File.ReadAllBytes(StorePath);
        if (blob.Length < 12 + 16) return null;
        var key = StoreKey();
        var nonce = blob[..12];
        var tag = blob[^16..];
        var cipher = blob[12..^16];
        var plain = new byte[cipher.Length];
        using var gcm = new AesGcm(key, 16);
        gcm.Decrypt(nonce, cipher, tag, plain);
        return JsonSerializer.Deserialize<Store>(plain);
    }

    private void SaveLocked()
    {
        Directory.CreateDirectory(StoreDir);
        var key = StoreKey();
        var plain = JsonSerializer.SerializeToUtf8Bytes(_store);
        var nonce = RandomNumberGenerator.GetBytes(12);
        var cipher = new byte[plain.Length];
        var tag = new byte[16];
        using var gcm = new AesGcm(key, 16);
        gcm.Encrypt(nonce, plain, cipher, tag);
        var tmp = StorePath + ".tmp";
        using (var fs = File.Create(tmp))
        {
            fs.Write(nonce);
            fs.Write(cipher);
            fs.Write(tag);
        }
        File.Move(tmp, StorePath, overwrite: true);
        try { File.SetUnixFileMode(StorePath, UnixFileMode.UserRead | UnixFileMode.UserWrite); } catch { }
    }

    private void Save()
    {
        lock (_gate) SaveLocked();
    }

    // ---- key upload ----

    private string SignCanonical(JsonElement obj)
    {
        var message = Encoding.UTF8.GetBytes(MatrixCrypto.SignableJson(obj));
        lock (_gate)
        {
            var result = CryptoNative.Call(new
            {
                op = "account_sign",
                pickle_key = _store.PickleKey,
                account_pickle = _store.AccountPickle,
                message = MatrixCrypto.B64(message),
            });
            return result.GetProperty("signature").GetString()!;
        }
    }

    private JsonObject SignedKeyObject(string publicKey)
    {
        var obj = new JsonObject { ["key"] = publicKey };
        var signature = SignCanonical(
            JsonDocument.Parse(obj.ToJsonString()).RootElement);
        obj["signatures"] = new JsonObject
        {
            [_store.UserId] = new JsonObject
            {
                [$"ed25519:{_store.DeviceId}"] = signature,
            },
        };
        return obj;
    }

    private JsonObject DeviceKeysObject()
    {
        var obj = new JsonObject
        {
            ["user_id"] = _store.UserId,
            ["device_id"] = _store.DeviceId,
            ["algorithms"] = new JsonArray(
                "m.olm.v1.curve25519-aes-sha2",
                "m.megolm.v1.aes-sha2"),
            ["keys"] = new JsonObject
            {
                [$"curve25519:{_store.DeviceId}"] = _store.Curve25519,
                [$"ed25519:{_store.DeviceId}"] = _store.Ed25519,
            },
        };
        var signature = SignCanonical(
            JsonDocument.Parse(obj.ToJsonString()).RootElement);
        obj["signatures"] = new JsonObject
        {
            [_store.UserId] = new JsonObject
            {
                [$"ed25519:{_store.DeviceId}"] = signature,
            },
        };
        return obj;
    }

    // Upload device keys (first time) and top one-time keys up to
    // 50 on the server, plus a fallback key when the server says
    // none is unused. Counts arrive from /keys/upload responses
    // and the sliding-sync e2ee extension (NoteOtkCount).
    public async Task EnsureKeysUploadedAsync(CancellationToken ct = default)
    {
        if (!Ready) return;
        bool needDeviceKeys;
        lock (_gate) needDeviceKeys = !_store.DeviceKeysUploaded;
        if (_serverOtkCount == null && !needDeviceKeys)
        {
            // Empty upload returns current counts without changes.
            var counts = await _client.SendJsonAsync(HttpMethod.Post,
                "/_matrix/client/v3/keys/upload", "{}", ct);
            NoteUploadCounts(counts);
        }
        int serverCount = _serverOtkCount ?? 0;
        int generate = Math.Max(0, 50 - serverCount);
        bool needFallback = !_fallbackUnused;
        if (!needDeviceKeys && generate == 0 && !needFallback) return;

        JsonObject oneTime = new(), fallback = new();
        if (generate > 0 || needFallback || needDeviceKeys)
        {
            JsonElement generated;
            lock (_gate)
            {
                generated = CryptoNative.Call(new
                {
                    op = "account_generate_keys",
                    pickle_key = _store.PickleKey,
                    account_pickle = _store.AccountPickle,
                    one_time_count = needDeviceKeys
                        ? Math.Max(generate, 50) : generate,
                    fallback = needFallback || needDeviceKeys,
                });
                _store.AccountPickle =
                    generated.GetProperty("account_pickle").GetString()!;
                // Persist BEFORE upload: uploaded keys whose
                // private halves were lost to a crash are worse
                // than unpublished ones.
                SaveLocked();
            }
            foreach (var kv in generated.GetProperty("one_time_keys")
                         .EnumerateObject())
                oneTime[$"signed_curve25519:{kv.Name}"] =
                    SignedKeyObject(kv.Value.GetString()!);
            foreach (var kv in generated.GetProperty("fallback_keys")
                         .EnumerateObject())
                fallback[$"signed_curve25519:{kv.Name}"] =
                    SignedKeyObject(kv.Value.GetString()!);
        }
        var body = new JsonObject();
        if (needDeviceKeys) body["device_keys"] = DeviceKeysObject();
        if (oneTime.Count > 0) body["one_time_keys"] = oneTime;
        if (fallback.Count > 0) body["fallback_keys"] = fallback;
        if (body.Count == 0) return;
        var response = await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/upload", body.ToJsonString(), ct);
        lock (_gate)
        {
            var marked = CryptoNative.Call(new
            {
                op = "account_mark_published",
                pickle_key = _store.PickleKey,
                account_pickle = _store.AccountPickle,
            });
            _store.AccountPickle =
                marked.GetProperty("account_pickle").GetString()!;
            if (needDeviceKeys) _store.DeviceKeysUploaded = true;
            SaveLocked();
        }
        NoteUploadCounts(response);
        Status = $"keys uploaded · {_serverOtkCount ?? 0} one-time keys on server";
        Changed?.Invoke();
    }

    // Generate + persist one one-time key (tests simulate a peer
    // claiming it from /keys/claim).
    internal (string KeyId, string PublicKey) GenerateOneTimeKey()
    {
        lock (_gate)
        {
            var generated = CryptoNative.Call(new
            {
                op = "account_generate_keys",
                pickle_key = _store.PickleKey,
                account_pickle = _store.AccountPickle,
                one_time_count = 1,
                fallback = false,
            });
            _store.AccountPickle =
                generated.GetProperty("account_pickle").GetString()!;
            var first = generated.GetProperty("one_time_keys")
                .EnumerateObject().First();
            var marked = CryptoNative.Call(new
            {
                op = "account_mark_published",
                pickle_key = _store.PickleKey,
                account_pickle = _store.AccountPickle,
            });
            _store.AccountPickle =
                marked.GetProperty("account_pickle").GetString()!;
            SaveLocked();
            return (first.Name, first.Value.GetString()!);
        }
    }

    private void NoteUploadCounts(JsonElement response)
    {
        if (response.ValueKind == JsonValueKind.Object
            && response.TryGetProperty("one_time_key_counts", out var counts)
            && counts.TryGetProperty("signed_curve25519", out var n)
            && n.ValueKind == JsonValueKind.Number)
            _serverOtkCount = n.GetInt32();
    }

    // From the sliding-sync e2ee extension.
    public void NoteSyncKeyCounts(int? otkCount, bool? fallbackUnused)
    {
        if (otkCount != null) _serverOtkCount = otkCount;
        if (fallbackUnused != null) _fallbackUnused = fallbackUnused.Value;
        if (Ready && ((_serverOtkCount ?? 50) < 25 || !_fallbackUnused))
            _ = Task.Run(async () =>
            {
                try { await EnsureKeysUploadedAsync(); }
                catch (Exception ex) { LastError = ex.Message; }
            });
    }

    // ---- to-device queue ----

    // Called synchronously from ApplySync: the sync pos advancing
    // deletes these server-side, so they are persisted before the
    // round returns, then processed async.
    public void QueueToDevice(IEnumerable<string> rawEvents)
    {
        var list = rawEvents.ToList();
        if (list.Count == 0) return;
        lock (_gate)
        {
            if (!_loaded) return;
            _store.PendingToDevice.AddRange(list);
            SaveLocked();
        }
        _ = Task.Run(async () =>
        {
            try { await ProcessPendingToDeviceAsync(); }
            catch (Exception ex) { LastError = ex.Message; }
        });
    }

    public async Task ProcessPendingToDeviceAsync(CancellationToken ct = default)
    {
        // Another caller (QueueToDevice's fire-and-forget) may be
        // draining already: wait for it instead of returning with
        // events still queued.
        while (true)
        {
            lock (_gate)
            {
                if (!_loaded) return;
                if (!_processingQueue)
                {
                    _processingQueue = true;
                    break;
                }
            }
            await Task.Delay(10, ct);
        }
        try
        {
            while (true)
            {
                string? raw;
                lock (_gate)
                    raw = _store.PendingToDevice.FirstOrDefault();
                if (raw == null) break;
                try
                {
                    using var doc = JsonDocument.Parse(raw);
                    await DispatchToDeviceAsync(doc.RootElement, ct);
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex)
                {
                    // One poison event must not block the queue
                    // forever; it is dropped with the reason kept.
                    LastError = ex.Message;
                }
                lock (_gate)
                {
                    _store.PendingToDevice.Remove(raw);
                    SaveLocked();
                }
            }
        }
        finally
        {
            lock (_gate) _processingQueue = false;
            Changed?.Invoke();
        }
    }

    private async Task DispatchToDeviceAsync(JsonElement ev, CancellationToken ct)
    {
        var type = ev.TryGetProperty("type", out var t) ? t.GetString() : null;
        var sender = ev.TryGetProperty("sender", out var s) ? s.GetString() ?? "" : "";
        if (type == null
            || !ev.TryGetProperty("content", out var content)
            || content.ValueKind != JsonValueKind.Object)
            return;
        switch (type)
        {
            case "m.room.encrypted":
                await HandleOlmToDeviceAsync(sender, content, ct);
                break;
            case "m.room_key_request":
                await HandleRoomKeyRequestAsync(sender, content, ct);
                break;
            case "m.secret.request":
                await HandleSecretRequestAsync(sender, content, ct);
                break;
            case "m.key.verification.request":
            case "m.key.verification.ready":
            case "m.key.verification.start":
            case "m.key.verification.accept":
            case "m.key.verification.key":
            case "m.key.verification.mac":
            case "m.key.verification.done":
            case "m.key.verification.cancel":
                await HandleVerificationAsync(sender, type, content, ct);
                break;
            case "m.dummy":
                break; // session establishment ping
            default:
                break; // unknown to-device types are not errors
        }
    }

    private async Task HandleOlmToDeviceAsync(string sender,
        JsonElement content, CancellationToken ct)
    {
        if (content.TryGetProperty("algorithm", out var alg)
            && alg.GetString() != "m.olm.v1.curve25519-aes-sha2")
            return;
        var senderKey = content.GetProperty("sender_key").GetString()!;
        if (!content.TryGetProperty("ciphertext", out var ciphertexts)
            || !ciphertexts.TryGetProperty(Curve25519, out var ours))
            return; // encrypted for another of our devices
        int messageType = ours.GetProperty("type").GetInt32();
        var body = ours.GetProperty("body").GetString()!;
        JsonElement result;
        lock (_gate)
        {
            var sessions = _store.OlmSessions.GetValueOrDefault(senderKey)
                ?? new List<string>();
            result = CryptoNative.Call(new
            {
                op = "olm_decrypt",
                pickle_key = _store.PickleKey,
                account_pickle = _store.AccountPickle,
                sender_key = senderKey,
                message_type = messageType,
                ciphertext = body,
                sessions,
            });
            _store.AccountPickle =
                result.GetProperty("account_pickle").GetString()!;
            var pickle = result.GetProperty("session_pickle").GetString()!;
            int index = result.GetProperty("session_index").GetInt32();
            if (!_store.OlmSessions.TryGetValue(senderKey, out var list))
                _store.OlmSessions[senderKey] = list = new();
            if (index >= 0 && index < list.Count) list[index] = pickle;
            else if (!list.Contains(pickle)) list.Add(pickle);
            SaveLocked();
        }
        var plaintext = Encoding.UTF8.GetString(MatrixCrypto.B64Decode(
            result.GetProperty("plaintext").GetString()!));
        using var doc = JsonDocument.Parse(plaintext);
        var inner = doc.RootElement;
        // Inner sender/recipient binding (spec): refuse payloads
        // addressed to someone else or claiming another sender.
        if (inner.TryGetProperty("recipient", out var recipient)
            && recipient.GetString() != _client.Session.UserId)
            return;
        if (inner.TryGetProperty("sender", out var innerSender)
            && innerSender.GetString() != sender)
            return;
        if (inner.TryGetProperty("recipient_keys", out var rk)
            && rk.TryGetProperty("ed25519", out var rkEd)
            && rkEd.GetString() != Ed25519)
            return;
        var innerType = inner.GetProperty("type").GetString();
        var innerContent = inner.GetProperty("content");
        switch (innerType)
        {
            case "m.room_key":
                ImportMegolm(innerContent, sender, senderKey,
                    exported: false, forwarded: false);
                break;
            case "m.forwarded_room_key":
                ImportMegolm(innerContent, sender,
                    innerContent.TryGetProperty("sender_key", out var sk)
                        ? sk.GetString() ?? senderKey : senderKey,
                    exported: true, forwarded: true);
                break;
            case "m.secret.send":
                await HandleSecretSendAsync(innerContent, ct);
                break;
            case "m.room_key.withheld":
                if (innerContent.TryGetProperty("session_id", out var sid)
                    && sid.GetString() is { } sessionId)
                {
                    lock (_gate)
                    {
                        _store.Withheld[sessionId] =
                            (innerContent.TryGetProperty("code", out var code)
                                ? code.GetString() : null)
                            ?? "withheld";
                        SaveLocked();
                    }
                    _client.RedecryptAll();
                }
                break;
            case "m.dummy":
                break;
        }
    }

    // Import (or merge into) an inbound Megolm session, then
    // re-decrypt loaded timelines and cancel any key request.
    internal void ImportMegolm(JsonElement content, string senderUser,
        string senderKey, bool exported, bool forwarded)
    {
        var sessionKey = content.GetProperty("session_key").GetString()!;
        var roomId = content.TryGetProperty("room_id", out var r)
            ? r.GetString() ?? "" : "";
        string sessionId;
        bool wasRequested = false;
        lock (_gate)
        {
            // Peek the session id via a throwaway import when the
            // content does not carry it (m.room_key does).
            sessionId = content.TryGetProperty("session_id", out var sid)
                ? sid.GetString() ?? "" : "";
            JsonElement result;
            if (sessionId.Length > 0
                && _store.Megolm.TryGetValue(sessionId, out var existing))
            {
                result = CryptoNative.Call(new
                {
                    op = "megolm_merge",
                    pickle_key = _store.PickleKey,
                    pickle = existing.Pickle,
                    session_key = sessionKey,
                    exported,
                });
            }
            else
            {
                result = CryptoNative.Call(new
                {
                    op = "megolm_import",
                    pickle_key = _store.PickleKey,
                    session_key = sessionKey,
                    exported,
                });
            }
            sessionId = result.GetProperty("session_id").GetString()!;
            _store.Megolm[sessionId] = new MegolmEntry
            {
                Pickle = result.GetProperty("pickle").GetString()!,
                RoomId = roomId,
                SenderKey = senderKey,
                SenderUser = senderUser,
                FirstKnownIndex =
                    result.GetProperty("first_known_index").GetUInt32(),
                Forwarded = forwarded,
            };
            wasRequested = _store.RequestedKeys.Remove(sessionId);
            _store.Withheld.Remove(sessionId);
            SaveLocked();
        }
        _client.RedecryptAll();
        _ = Task.Run(async () =>
        {
            try
            {
                if (wasRequested)
                    await CancelRoomKeyRequestAsync(sessionId);
                await MaybeBackupUploadAsync(sessionId);
            }
            catch { }
        });
        Changed?.Invoke();
    }

    // Decrypt one m.room.encrypted content. Returns plaintext JSON
    // or an honest reason. Called from MatrixClient.ParseEvent.
    public (string? Plaintext, string? Error) TryDecryptMegolm(
        string? sessionId, string? ciphertext, string? algorithm)
    {
        if (!CryptoNative.Available)
            return (null, "crypto library missing from this build");
        if (algorithm != null && algorithm != "m.megolm.v1.aes-sha2")
            return (null, $"unsupported algorithm {algorithm}");
        if (string.IsNullOrEmpty(sessionId) || string.IsNullOrEmpty(ciphertext))
            return (null, "malformed encrypted event");
        string? pickle;
        string? withheld;
        lock (_gate)
        {
            pickle = _store.Megolm.GetValueOrDefault(sessionId)?.Pickle;
            withheld = _store.Withheld.GetValueOrDefault(sessionId);
        }
        if (pickle == null)
            return (null, withheld != null
                ? $"sender withheld the key ({withheld})"
                : "key not shared with this device yet");
        try
        {
            var result = CryptoNative.Call(new
            {
                op = "megolm_decrypt",
                pickle_key = _store.PickleKey,
                pickle,
                ciphertext,
            });
            var plaintext = Encoding.UTF8.GetString(MatrixCrypto.B64Decode(
                result.GetProperty("plaintext").GetString()!));
            return (plaintext, null);
        }
        catch (CryptoException ex)
        {
            return (null, ex.Message.Contains("UnknownMessageIndex")
                || ex.Message.Contains("message index")
                ? "message predates the key shared with this device"
                : "decryption failed (bad MAC/signature or wrong session)");
        }
    }

    public bool HasMegolmSession(string sessionId)
    {
        lock (_gate) return _store.Megolm.ContainsKey(sessionId);
    }

    // ---- room key requests ----

    public async Task RequestRoomKeyAsync(string roomId, string sessionId,
        string senderKey, bool force = false, CancellationToken ct = default)
    {
        if (!Ready || HasMegolmSession(sessionId)) return;
        lock (_gate)
        {
            long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            if (!force && _store.RequestedKeys.TryGetValue(sessionId, out var at)
                && now - at < 10 * 60_000)
                return;
            _store.RequestedKeys[sessionId] = now;
            SaveLocked();
        }
        var requestId = MatrixCrypto.B64(RandomNumberGenerator.GetBytes(16));
        var content = new JsonObject
        {
            ["action"] = "request",
            ["requesting_device_id"] = _store.DeviceId,
            ["request_id"] = requestId,
            ["body"] = new JsonObject
            {
                ["algorithm"] = "m.megolm.v1.aes-sha2",
                ["room_id"] = roomId,
                ["session_id"] = sessionId,
                ["sender_key"] = senderKey,
            },
        };
        await SendToDeviceAsync("m.room_key_request",
            _client.Session.UserId, "*", content, ct);
    }

    private async Task CancelRoomKeyRequestAsync(string sessionId)
    {
        var content = new JsonObject
        {
            ["action"] = "cancel_request",
            ["requesting_device_id"] = _store.DeviceId,
            ["request_id"] = MatrixCrypto.B64(
                RandomNumberGenerator.GetBytes(16)),
            ["body"] = new JsonObject
            {
                ["algorithm"] = "m.megolm.v1.aes-sha2",
                ["session_id"] = sessionId,
            },
        };
        await SendToDeviceAsync("m.room_key_request",
            _client.Session.UserId, "*", content, default);
    }

    // Scan loaded timelines for undecryptable sessions and ask our
    // other devices for the keys (throttled per session).
    public async Task AutoRequestMissingKeysAsync(CancellationToken ct = default)
    {
        if (!Ready) return;
        var missing = new List<(string Room, string Session, string SenderKey)>();
        foreach (var room in _client.Rooms.Values)
            foreach (var ev in room.Timeline)
                if (ev.EncryptedSessionId is { Length: > 0 } sid
                    && !ev.WasEncrypted && !HasMegolmSession(sid))
                    missing.Add((room.Id, sid, ev.EncryptedSenderKey ?? ""));
        foreach (var item in missing
                     .GroupBy(m => m.Session).Select(g => g.First())
                     .Take(20))
            await RequestRoomKeyAsync(item.Room, item.Session,
                item.SenderKey, ct: ct);
    }

    private async Task HandleRoomKeyRequestAsync(string sender,
        JsonElement content, CancellationToken ct)
    {
        // Only our own other devices get forwarded keys.
        if (sender != _client.Session.UserId) return;
        if (content.TryGetProperty("action", out var action)
            && action.GetString() != "request")
            return;
        var requestingDevice =
            content.GetProperty("requesting_device_id").GetString()!;
        if (requestingDevice == _store.DeviceId) return;
        var body = content.GetProperty("body");
        var sessionId = body.GetProperty("session_id").GetString()!;
        MegolmEntry? entry;
        lock (_gate) entry = _store.Megolm.GetValueOrDefault(sessionId);
        if (entry == null) return;
        var exported = CryptoNative.Call(new
        {
            op = "megolm_export",
            pickle_key = _store.PickleKey,
            pickle = entry.Pickle,
        });
        var forwarded = new JsonObject
        {
            ["algorithm"] = "m.megolm.v1.aes-sha2",
            ["room_id"] = entry.RoomId.Length > 0
                ? entry.RoomId
                : body.TryGetProperty("room_id", out var br)
                    ? br.GetString() : "",
            ["session_id"] = sessionId,
            ["session_key"] =
                exported.GetProperty("exported_key").GetString(),
            ["sender_key"] = entry.SenderKey,
            ["sender_claimed_ed25519_key"] = "",
            ["forwarding_curve25519_key_chain"] = new JsonArray(),
        };
        await OlmEncryptToDeviceAsync(sender, requestingDevice,
            "m.forwarded_room_key", forwarded, ct);
    }

    // ---- device keys / Olm encrypt to a device ----

    public sealed record DeviceInfo(string UserId, string DeviceId,
        string Curve25519, string Ed25519, bool SelfSigned,
        bool CrossSigned);

    public async Task<List<DeviceInfo>> QueryDevicesAsync(string userId,
        CancellationToken ct = default)
    {
        var body = new JsonObject
        {
            ["device_keys"] = new JsonObject { [userId] = new JsonArray() },
        };
        var response = await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/query", body.ToJsonString(), ct);
        var devices = new List<DeviceInfo>();
        if (!response.TryGetProperty("device_keys", out var all)
            || !all.TryGetProperty(userId, out var byDevice))
            return devices;
        string? selfSigningPublic = null;
        lock (_gate)
            selfSigningPublic =
                _store.CrossSigningPublic.GetValueOrDefault("self_signing");
        if (selfSigningPublic == null
            && response.TryGetProperty("self_signing_keys", out var ssk)
            && ssk.TryGetProperty(userId, out var sskObj))
            selfSigningPublic = CrossSigningKeyOf(sskObj);
        foreach (var entry in byDevice.EnumerateObject())
        {
            var obj = entry.Value;
            if (!obj.TryGetProperty("keys", out var keys)) continue;
            var curve = keys.TryGetProperty(
                $"curve25519:{entry.Name}", out var c) ? c.GetString() : null;
            var ed = keys.TryGetProperty(
                $"ed25519:{entry.Name}", out var e) ? e.GetString() : null;
            if (curve == null || ed == null) continue;
            bool selfSigned = VerifySignature(obj, userId,
                $"ed25519:{entry.Name}", ed);
            bool crossSigned = selfSigningPublic != null
                && VerifySignature(obj, userId,
                    $"ed25519:{CrossSigningKeyId(selfSigningPublic)}",
                    selfSigningPublic);
            devices.Add(new DeviceInfo(userId, entry.Name, curve, ed,
                selfSigned, crossSigned));
            lock (_gate)
                _store.DeviceCurveKeys[$"{userId}|{entry.Name}"] = curve;
        }
        // Remember cross-signing public keys for later checks.
        foreach (var (field, name) in new[]
                 {
                     ("master_keys", "master"),
                     ("self_signing_keys", "self_signing"),
                     ("user_signing_keys", "user_signing"),
                 })
            if (response.TryGetProperty(field, out var section)
                && section.TryGetProperty(userId, out var keyObj)
                && CrossSigningKeyOf(keyObj) is { } publicKey)
                lock (_gate) _store.CrossSigningPublic[name] = publicKey;
        Save();
        return devices;
    }

    private static string? CrossSigningKeyOf(JsonElement obj)
    {
        if (!obj.TryGetProperty("keys", out var keys)) return null;
        foreach (var kv in keys.EnumerateObject())
            if (kv.Name.StartsWith("ed25519:"))
                return kv.Value.GetString();
        return null;
    }

    // Cross-signing key ids are the base64 public key itself.
    private static string CrossSigningKeyId(string publicKey) => publicKey;

    internal bool VerifySignature(JsonElement obj, string userId,
        string keyId, string publicKey)
    {
        try
        {
            if (!obj.TryGetProperty("signatures", out var signatures)
                || !signatures.TryGetProperty(userId, out var byUser)
                || !byUser.TryGetProperty(keyId, out var sig)
                || sig.GetString() is not { } signature)
                return false;
            var message = Encoding.UTF8.GetBytes(
                MatrixCrypto.SignableJson(obj));
            var result = CryptoNative.Call(new
            {
                op = "ed25519_verify",
                public_key = publicKey,
                message = MatrixCrypto.B64(message),
                signature,
            });
            return result.GetProperty("valid").GetBoolean();
        }
        catch { return false; }
    }

    // Olm-encrypt an inner to-device event for one device,
    // claiming a one-time key when no session exists yet. The
    // claimed key's signature and the device key's self-signature
    // are verified before use.
    public async Task OlmEncryptToDeviceAsync(string userId, string deviceId,
        string innerType, JsonObject innerContent, CancellationToken ct = default)
    {
        var devices = await QueryDevicesAsync(userId, ct);
        var device = devices.FirstOrDefault(d => d.DeviceId == deviceId)
            ?? throw new InvalidOperationException(
                $"device {deviceId} has no published keys");
        if (!device.SelfSigned)
            throw new InvalidOperationException(
                $"device {deviceId} keys fail self-signature check");
        string? sessionPickle;
        lock (_gate)
            sessionPickle = _store.OlmByDevice.GetValueOrDefault(
                $"{userId}|{deviceId}");
        string? oneTimeKey = null;
        if (sessionPickle == null)
        {
            var claim = new JsonObject
            {
                ["one_time_keys"] = new JsonObject
                {
                    [userId] = new JsonObject
                    {
                        [deviceId] = "signed_curve25519",
                    },
                },
            };
            var response = await _client.SendJsonAsync(HttpMethod.Post,
                "/_matrix/client/v3/keys/claim", claim.ToJsonString(), ct);
            if (!response.TryGetProperty("one_time_keys", out var otks)
                || !otks.TryGetProperty(userId, out var byUser)
                || !byUser.TryGetProperty(deviceId, out var byDevice))
                throw new InvalidOperationException(
                    $"no one-time key available for device {deviceId}");
            foreach (var kv in byDevice.EnumerateObject())
            {
                if (!kv.Name.StartsWith("signed_curve25519:")) continue;
                var keyObj = kv.Value;
                if (!VerifySignature(keyObj, userId,
                        $"ed25519:{deviceId}", device.Ed25519))
                    throw new InvalidOperationException(
                        "claimed one-time key signature invalid");
                oneTimeKey = keyObj.GetProperty("key").GetString();
            }
            if (oneTimeKey == null)
                throw new InvalidOperationException(
                    $"no signed one-time key for device {deviceId}");
        }
        var inner = new JsonObject
        {
            ["type"] = innerType,
            ["content"] = innerContent,
            ["sender"] = _client.Session.UserId,
            ["recipient"] = userId,
            ["keys"] = new JsonObject { ["ed25519"] = Ed25519 },
            ["recipient_keys"] = new JsonObject
            {
                ["ed25519"] = device.Ed25519,
            },
        };
        JsonElement encrypted;
        lock (_gate)
        {
            encrypted = CryptoNative.Call(new Dictionary<string, object?>
            {
                ["op"] = "olm_encrypt",
                ["pickle_key"] = _store.PickleKey,
                ["account_pickle"] = _store.AccountPickle,
                ["session_pickle"] = sessionPickle,
                ["recipient_key"] = device.Curve25519,
                ["one_time_key"] = oneTimeKey,
                ["plaintext"] = MatrixCrypto.B64(
                    Encoding.UTF8.GetBytes(inner.ToJsonString())),
            });
            var pickle = encrypted.GetProperty("session_pickle").GetString()!;
            _store.OlmByDevice[$"{userId}|{deviceId}"] = pickle;
            if (!_store.OlmSessions.TryGetValue(device.Curve25519,
                    out var list))
                _store.OlmSessions[device.Curve25519] = list = new();
            if (!list.Contains(pickle)) list.Add(pickle);
            SaveLocked();
        }
        var content = new JsonObject
        {
            ["algorithm"] = "m.olm.v1.curve25519-aes-sha2",
            ["sender_key"] = Curve25519,
            ["ciphertext"] = new JsonObject
            {
                [device.Curve25519] = new JsonObject
                {
                    ["type"] = encrypted.GetProperty("message_type").GetInt32(),
                    ["body"] = encrypted.GetProperty("ciphertext").GetString(),
                },
            },
        };
        await SendToDeviceAsync("m.room.encrypted", userId, deviceId,
            content, ct);
    }

    internal async Task SendToDeviceAsync(string type, string userId,
        string deviceId, JsonObject content, CancellationToken ct)
    {
        var txn = MatrixCrypto.B64(RandomNumberGenerator.GetBytes(12))
            .Replace('+', '-').Replace('/', '_');
        var body = new JsonObject
        {
            ["messages"] = new JsonObject
            {
                [userId] = new JsonObject { [deviceId] = content },
            },
        };
        await _client.SendJsonAsync(HttpMethod.Put,
            $"/_matrix/client/v3/sendToDevice/{Uri.EscapeDataString(type)}/{txn}",
            body.ToJsonString(), ct);
    }

    // ---- secret sharing ----

    private static readonly string[] SecretNames =
    {
        "m.cross_signing.master", "m.cross_signing.self_signing",
        "m.cross_signing.user_signing", "m.megolm_backup.v1",
    };

    public async Task RequestSecretsAsync(CancellationToken ct = default)
    {
        foreach (var name in SecretNames)
        {
            lock (_gate)
                if (_store.Secrets.ContainsKey(name)) continue;
            var requestId = MatrixCrypto.B64(
                RandomNumberGenerator.GetBytes(16));
            lock (_gate)
            {
                _store.SecretRequests[requestId] = name;
                SaveLocked();
            }
            var content = new JsonObject
            {
                ["action"] = "request",
                ["name"] = name,
                ["requesting_device_id"] = _store.DeviceId,
                ["request_id"] = requestId,
            };
            await SendToDeviceAsync("m.secret.request",
                _client.Session.UserId, "*", content, ct);
        }
        Status = "secret requests sent to your other devices";
        Changed?.Invoke();
    }

    private async Task HandleSecretRequestAsync(string sender,
        JsonElement content, CancellationToken ct)
    {
        if (sender != _client.Session.UserId) return;
        if (content.TryGetProperty("action", out var action)
            && action.GetString() != "request")
            return;
        var name = content.GetProperty("name").GetString()!;
        var requestingDevice =
            content.GetProperty("requesting_device_id").GetString()!;
        if (requestingDevice == _store.DeviceId) return;
        string? secret;
        bool verified;
        lock (_gate)
        {
            secret = _store.Secrets.GetValueOrDefault(name);
            verified = _store.VerifiedDevices.Contains(
                $"{sender}|{requestingDevice}");
        }
        if (secret == null) return;
        if (!verified)
        {
            // Cross-signed devices count as verified for secret
            // sharing (that is the point of cross-signing).
            var devices = await QueryDevicesAsync(sender, ct);
            verified = devices.Any(d => d.DeviceId == requestingDevice
                && d.CrossSigned);
        }
        if (!verified)
        {
            Status = $"secret request from unverified device {requestingDevice} ignored";
            Changed?.Invoke();
            return;
        }
        var send = new JsonObject
        {
            ["request_id"] = content.GetProperty("request_id").GetString(),
            ["secret"] = secret,
        };
        await OlmEncryptToDeviceAsync(sender, requestingDevice,
            "m.secret.send", send, ct);
    }

    private async Task HandleSecretSendAsync(JsonElement content,
        CancellationToken ct)
    {
        var requestId = content.GetProperty("request_id").GetString()!;
        var secret = content.GetProperty("secret").GetString()!;
        string? name;
        lock (_gate)
        {
            name = _store.SecretRequests.GetValueOrDefault(requestId);
            if (name == null) return;
            _store.SecretRequests.Remove(requestId);
            _store.Secrets[name] = secret;
            SaveLocked();
        }
        Status = $"received secret {name} from another device";
        Changed?.Invoke();
        if (name.StartsWith("m.cross_signing."))
            await SignOwnDeviceAsync(ct);
        if (name == "m.megolm_backup.v1")
            await RestoreBackupAsync(_ => { }, ct);
    }
}

#if __ANDROID__
// Android Keystore wrap for the store key: AES-256-GCM key that
// never leaves the keystore encrypts the random store key.
// Blob format: iv(12) || ciphertext+tag. Any failure returns
// null and the caller falls back to an app-private key file.
internal static class AndroidKeystore
{
    private const string Alias = "elephano-crypto-store";

    private static Javax.Crypto.ISecretKey? Key(bool create)
    {
        var keyStore = Java.Security.KeyStore.GetInstance("AndroidKeyStore");
        keyStore!.Load(null);
        if (!keyStore.ContainsAlias(Alias))
        {
            if (!create) return null;
            var spec = new Android.Security.Keystore
                .KeyGenParameterSpec.Builder(Alias,
                    Android.Security.Keystore.KeyStorePurpose.Encrypt
                    | Android.Security.Keystore.KeyStorePurpose.Decrypt)
                .SetBlockModes(Android.Security.Keystore
                    .KeyProperties.BlockModeGcm)
                .SetEncryptionPaddings(Android.Security.Keystore
                    .KeyProperties.EncryptionPaddingNone)
                .Build();
            var generator = Javax.Crypto.KeyGenerator.GetInstance(
                Android.Security.Keystore.KeyProperties.KeyAlgorithmAes,
                "AndroidKeyStore");
            generator!.Init(spec);
            generator.GenerateKey();
        }
        var entry = (Java.Security.KeyStore.SecretKeyEntry?)
            keyStore.GetEntry(Alias, null);
        return entry?.SecretKey;
    }

    public static byte[]? TryWrap(byte[] storeKey)
    {
        try
        {
            var key = Key(create: true);
            if (key == null) return null;
            var cipher = Javax.Crypto.Cipher.GetInstance("AES/GCM/NoPadding");
            cipher!.Init(Javax.Crypto.CipherMode.EncryptMode, key);
            var iv = cipher.GetIV();
            var wrapped = cipher.DoFinal(storeKey);
            if (iv == null || wrapped == null) return null;
            return iv.Concat(wrapped).ToArray();
        }
        catch { return null; }
    }

    public static byte[]? TryUnwrap(byte[] blob)
    {
        try
        {
            if (blob.Length <= 12) return null;
            var key = Key(create: false);
            if (key == null) return null;
            var cipher = Javax.Crypto.Cipher.GetInstance("AES/GCM/NoPadding");
            cipher!.Init(Javax.Crypto.CipherMode.DecryptMode, key,
                new Javax.Crypto.Spec.GCMParameterSpec(128, blob[..12]));
            return cipher.DoFinal(blob[12..]);
        }
        catch { return null; }
    }
}
#endif
