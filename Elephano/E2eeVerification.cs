using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Elephano;

// SAS verification (m.sas.v1, curve25519-hkdf-sha256, sha256,
// hkdf-hmac-sha256) over to-device messages. Both roles:
// responder to an incoming request from another session, and
// initiator from Settings (verify another of our devices).
// Only hkdf-hmac-sha256 (v1 MAC) is offered; the commitment,
// SAS bytes info, and MAC info strings follow the spec exactly.
public sealed partial class E2ee
{
    public sealed class VerificationState
    {
        public string TransactionId = "";
        public string PeerUser = "";
        public string PeerDevice = "";
        public bool Initiator;
        // requested | ready | started | accepted | sas | mac-sent
        // | done | cancelled | failed
        public string Stage = "";
        public string SasId = "";
        public string OurPublicKey = "";
        public string TheirPublicKey = "";
        public string StartCanonical = "";
        public string Commitment = "";
        public int[] EmojiIndices = Array.Empty<int>();
        public int[] Decimals = Array.Empty<int>();
        public bool UserConfirmed;
        public bool PeerMacVerified;
        public string Detail = "";
        public DateTime StartedAt = DateTime.UtcNow;
    }

    private readonly Dictionary<string, VerificationState> _verifications = new();
    public IReadOnlyCollection<VerificationState> Verifications =>
        _verifications.Values.ToList();

    private void NotifyVerification(VerificationState state) =>
        VerificationChanged?.Invoke(state);

    // SAS bytes info: initiator first, responder second,
    // regardless of which side we are.
    private string SasInfoFor(VerificationState s)
    {
        var me = _client.Session.UserId;
        return s.Initiator
            ? "MATRIX_KEY_VERIFICATION_SAS" + me + _store.DeviceId
              + s.PeerUser + s.PeerDevice + s.TransactionId
            : "MATRIX_KEY_VERIFICATION_SAS" + s.PeerUser + s.PeerDevice
              + me + _store.DeviceId + s.TransactionId;
    }

    private string MacInfoFor(string senderUser, string senderDevice,
        string recipientUser, string recipientDevice, string txn) =>
        "MATRIX_KEY_VERIFICATION_MAC" + senderUser + senderDevice
        + recipientUser + recipientDevice + txn;

    // Initiator: verify another device (Settings button).
    public async Task StartVerificationAsync(string peerUser,
        string peerDevice, CancellationToken ct = default)
    {
        var txn = MatrixCrypto.B64(RandomNumberGenerator.GetBytes(16));
        var state = new VerificationState
        {
            TransactionId = txn,
            PeerUser = peerUser,
            PeerDevice = peerDevice,
            Initiator = true,
            Stage = "requested",
            Detail = $"verification requested from {peerDevice}",
        };
        _verifications[txn] = state;
        NotifyVerification(state);
        await SendToDeviceAsync("m.key.verification.request", peerUser,
            peerDevice, new JsonObject
            {
                ["from_device"] = _store.DeviceId,
                ["transaction_id"] = txn,
                ["methods"] = new JsonArray("m.sas.v1"),
                ["timestamp"] = DateTimeOffset.UtcNow
                    .ToUnixTimeMilliseconds(),
            }, ct);
    }

    // Responder: user accepted the incoming request in the UI.
    public async Task AcceptVerificationRequestAsync(
        VerificationState state, CancellationToken ct = default)
    {
        state.Stage = "ready";
        state.Detail = "waiting for the other session to start SAS";
        NotifyVerification(state);
        await SendToDeviceAsync("m.key.verification.ready",
            state.PeerUser, state.PeerDevice, new JsonObject
            {
                ["from_device"] = _store.DeviceId,
                ["transaction_id"] = state.TransactionId,
                ["methods"] = new JsonArray("m.sas.v1"),
            }, ct);
    }

    public async Task CancelVerificationAsync(VerificationState state,
        string code = "m.user", string reason = "cancelled by user",
        CancellationToken ct = default)
    {
        state.Stage = "cancelled";
        state.Detail = reason;
        CleanupSas(state);
        NotifyVerification(state);
        try
        {
            await SendToDeviceAsync("m.key.verification.cancel",
                state.PeerUser, state.PeerDevice, new JsonObject
                {
                    ["transaction_id"] = state.TransactionId,
                    ["code"] = code,
                    ["reason"] = reason,
                }, ct);
        }
        catch { }
        _verifications.Remove(state.TransactionId);
    }

    private void CleanupSas(VerificationState state)
    {
        if (state.SasId.Length == 0) return;
        try
        {
            CryptoNative.Call(new { op = "sas_drop", id = state.SasId });
        }
        catch { }
        state.SasId = "";
    }

    private async Task HandleVerificationAsync(string sender, string type,
        JsonElement content, CancellationToken ct)
    {
        var txn = content.TryGetProperty("transaction_id", out var t)
            ? t.GetString() ?? "" : "";
        if (txn.Length == 0) return;
        switch (type)
        {
            case "m.key.verification.request":
            {
                if (sender == _client.Session.UserId
                    && content.TryGetProperty("from_device", out var fd)
                    && fd.GetString() == _store.DeviceId)
                    return;
                var methods = content.TryGetProperty("methods", out var m)
                    && m.ValueKind == JsonValueKind.Array
                    ? m.EnumerateArray().Select(x => x.GetString()).ToList()
                    : new List<string?>();
                if (!methods.Contains("m.sas.v1")) return;
                var state = new VerificationState
                {
                    TransactionId = txn,
                    PeerUser = sender,
                    PeerDevice = content.GetProperty("from_device")
                        .GetString() ?? "",
                    Initiator = false,
                    Stage = "requested",
                    Detail = sender == _client.Session.UserId
                        ? "another of your sessions wants to verify"
                        : $"{sender} wants to verify",
                };
                _verifications[txn] = state;
                NotifyVerification(state);
                break;
            }
            case "m.key.verification.ready":
            {
                if (!_verifications.TryGetValue(txn, out var state)
                    || !state.Initiator) return;
                state.Stage = "started";
                var start = new JsonObject
                {
                    ["from_device"] = _store.DeviceId,
                    ["transaction_id"] = txn,
                    ["method"] = "m.sas.v1",
                    ["key_agreement_protocols"] =
                        new JsonArray("curve25519-hkdf-sha256"),
                    ["hashes"] = new JsonArray("sha256"),
                    ["message_authentication_codes"] =
                        new JsonArray("hkdf-hmac-sha256"),
                    ["short_authentication_string"] =
                        new JsonArray("emoji", "decimal"),
                };
                using var doc = JsonDocument.Parse(start.ToJsonString());
                state.StartCanonical =
                    MatrixCrypto.CanonicalJson(doc.RootElement);
                NotifyVerification(state);
                await SendToDeviceAsync("m.key.verification.start",
                    state.PeerUser, state.PeerDevice, start, ct);
                break;
            }
            case "m.key.verification.start":
            {
                if (!_verifications.TryGetValue(txn, out var state)
                    || state.Initiator)
                {
                    // Start without a prior request we accepted:
                    // some clients skip request/ready. Treat as a
                    // fresh incoming verification for the UI.
                    state = new VerificationState
                    {
                        TransactionId = txn,
                        PeerUser = sender,
                        PeerDevice = content.TryGetProperty(
                            "from_device", out var fd2)
                            ? fd2.GetString() ?? "" : "",
                        Initiator = false,
                        Stage = "requested",
                        Detail = "verification started by another session",
                    };
                    _verifications[txn] = state;
                }
                if (content.TryGetProperty("method", out var method)
                    && method.GetString() != "m.sas.v1")
                {
                    await CancelVerificationAsync(state,
                        "m.unknown_method", "only m.sas.v1 supported", ct);
                    return;
                }
                bool Offers(string field, string value) =>
                    content.TryGetProperty(field, out var arr)
                    && arr.ValueKind == JsonValueKind.Array
                    && arr.EnumerateArray()
                        .Any(x => x.GetString() == value);
                if (!Offers("key_agreement_protocols",
                        "curve25519-hkdf-sha256")
                    || !Offers("hashes", "sha256")
                    || !Offers("message_authentication_codes",
                        "hkdf-hmac-sha256"))
                {
                    await CancelVerificationAsync(state,
                        "m.unknown_method",
                        "no mutually supported SAS parameters", ct);
                    return;
                }
                var sasMethods = new JsonArray();
                if (Offers("short_authentication_string", "emoji"))
                    sasMethods.Add("emoji");
                if (Offers("short_authentication_string", "decimal"))
                    sasMethods.Add("decimal");
                if (sasMethods.Count == 0) sasMethods.Add("decimal");
                var created = CryptoNative.Call(new { op = "sas_new" });
                state.SasId = created.GetProperty("id").GetString()!;
                state.OurPublicKey =
                    created.GetProperty("public_key").GetString()!;
                state.StartCanonical = MatrixCrypto.CanonicalJson(content);
                var commitment = MatrixCrypto.B64(SHA256.HashData(
                    Encoding.UTF8.GetBytes(
                        state.OurPublicKey + state.StartCanonical)));
                state.Stage = "accepted";
                state.Detail = "SAS accepted, waiting for key";
                NotifyVerification(state);
                await SendToDeviceAsync("m.key.verification.accept",
                    state.PeerUser, state.PeerDevice, new JsonObject
                    {
                        ["transaction_id"] = txn,
                        ["method"] = "m.sas.v1",
                        ["key_agreement_protocol"] =
                            "curve25519-hkdf-sha256",
                        ["hash"] = "sha256",
                        ["message_authentication_code"] =
                            "hkdf-hmac-sha256",
                        ["short_authentication_string"] = sasMethods,
                        ["commitment"] = commitment,
                    }, ct);
                break;
            }
            case "m.key.verification.accept":
            {
                if (!_verifications.TryGetValue(txn, out var state)
                    || !state.Initiator) return;
                state.Commitment = content.TryGetProperty(
                    "commitment", out var c) ? c.GetString() ?? "" : "";
                var created = CryptoNative.Call(new { op = "sas_new" });
                state.SasId = created.GetProperty("id").GetString()!;
                state.OurPublicKey =
                    created.GetProperty("public_key").GetString()!;
                state.Stage = "accepted";
                state.Detail = "SAS accepted, sending key";
                NotifyVerification(state);
                await SendToDeviceAsync("m.key.verification.key",
                    state.PeerUser, state.PeerDevice, new JsonObject
                    {
                        ["transaction_id"] = txn,
                        ["key"] = state.OurPublicKey,
                    }, ct);
                break;
            }
            case "m.key.verification.key":
            {
                if (!_verifications.TryGetValue(txn, out var state))
                    return;
                state.TheirPublicKey =
                    content.GetProperty("key").GetString()!;
                if (state.Initiator)
                {
                    var expected = MatrixCrypto.B64(SHA256.HashData(
                        Encoding.UTF8.GetBytes(state.TheirPublicKey
                            + state.StartCanonical)));
                    if (state.Commitment.Length > 0
                        && expected != state.Commitment)
                    {
                        await CancelVerificationAsync(state,
                            "m.key_mismatch",
                            "SAS commitment mismatch", ct);
                        return;
                    }
                }
                CryptoNative.Call(new
                {
                    op = "sas_establish",
                    id = state.SasId,
                    their_public_key = state.TheirPublicKey,
                });
                var bytes = CryptoNative.Call(new
                {
                    op = "sas_bytes",
                    id = state.SasId,
                    info = SasInfoFor(state),
                });
                state.EmojiIndices = bytes.GetProperty("emoji_indices")
                    .EnumerateArray().Select(x => x.GetInt32()).ToArray();
                state.Decimals = bytes.GetProperty("decimals")
                    .EnumerateArray().Select(x => x.GetInt32()).ToArray();
                state.Stage = "sas";
                state.Detail = "compare the emoji/decimals";
                NotifyVerification(state);
                if (!state.Initiator)
                    await SendToDeviceAsync("m.key.verification.key",
                        state.PeerUser, state.PeerDevice, new JsonObject
                        {
                            ["transaction_id"] = txn,
                            ["key"] = state.OurPublicKey,
                        }, ct);
                break;
            }
            case "m.key.verification.mac":
            {
                if (!_verifications.TryGetValue(txn, out var state))
                    return;
                var devices = await QueryDevicesAsync(state.PeerUser, ct);
                var peer = devices.FirstOrDefault(
                    d => d.DeviceId == state.PeerDevice);
                if (peer == null)
                {
                    await CancelVerificationAsync(state, "m.key_mismatch",
                        "peer device keys not found", ct);
                    return;
                }
                var macInfo = MacInfoFor(state.PeerUser, state.PeerDevice,
                    _client.Session.UserId, _store.DeviceId, txn);
                bool ok = true;
                if (content.TryGetProperty("mac", out var macs))
                    foreach (var entry in macs.EnumerateObject())
                    {
                        if (entry.Name != $"ed25519:{state.PeerDevice}")
                            continue;
                        var valid = CryptoNative.Call(new
                        {
                            op = "sas_verify_mac",
                            id = state.SasId,
                            input = peer.Ed25519,
                            info = macInfo,
                            mac = entry.Value.GetString(),
                        }).GetProperty("valid").GetBoolean();
                        ok &= valid;
                    }
                if (content.TryGetProperty("keys", out var keysMac)
                    && keysMac.GetString() is { } keysMacValue)
                {
                    var valid = CryptoNative.Call(new
                    {
                        op = "sas_verify_mac",
                        id = state.SasId,
                        input = $"ed25519:{state.PeerDevice}",
                        info = macInfo + "KEY_IDS",
                        mac = keysMacValue,
                    }).GetProperty("valid").GetBoolean();
                    ok &= valid;
                }
                if (!ok)
                {
                    await CancelVerificationAsync(state, "m.key_mismatch",
                        "SAS MAC verification failed", ct);
                    return;
                }
                state.PeerMacVerified = true;
                state.Detail = "peer MAC verified";
                NotifyVerification(state);
                if (state.UserConfirmed)
                    await FinishVerificationAsync(state, ct);
                break;
            }
            case "m.key.verification.done":
            {
                if (!_verifications.TryGetValue(txn, out var state))
                    return;
                if (state.PeerMacVerified && state.UserConfirmed)
                    await MarkVerifiedAsync(state, ct);
                break;
            }
            case "m.key.verification.cancel":
            {
                if (!_verifications.TryGetValue(txn, out var state))
                    return;
                state.Stage = "cancelled";
                state.Detail = content.TryGetProperty("reason", out var r)
                    ? r.GetString() ?? "cancelled by peer"
                    : "cancelled by peer";
                CleanupSas(state);
                NotifyVerification(state);
                _verifications.Remove(txn);
                break;
            }
        }
    }

    // User tapped "they match": send our MAC; finish when the
    // peer's MAC is verified too.
    public async Task ConfirmSasMatchAsync(VerificationState state,
        CancellationToken ct = default)
    {
        state.UserConfirmed = true;
        var macInfo = MacInfoFor(_client.Session.UserId, _store.DeviceId,
            state.PeerUser, state.PeerDevice, state.TransactionId);
        var mac = CryptoNative.Call(new
        {
            op = "sas_mac",
            id = state.SasId,
            input = Ed25519,
            info = macInfo,
        }).GetProperty("mac").GetString();
        var keysMac = CryptoNative.Call(new
        {
            op = "sas_mac",
            id = state.SasId,
            input = $"ed25519:{_store.DeviceId}",
            info = macInfo + "KEY_IDS",
        }).GetProperty("mac").GetString();
        state.Stage = "mac-sent";
        state.Detail = "waiting for the other session to confirm";
        NotifyVerification(state);
        await SendToDeviceAsync("m.key.verification.mac",
            state.PeerUser, state.PeerDevice, new JsonObject
            {
                ["transaction_id"] = state.TransactionId,
                ["mac"] = new JsonObject
                {
                    [$"ed25519:{_store.DeviceId}"] = mac,
                },
                ["keys"] = keysMac,
            }, ct);
        if (state.PeerMacVerified)
            await FinishVerificationAsync(state, ct);
    }

    private async Task FinishVerificationAsync(VerificationState state,
        CancellationToken ct)
    {
        await SendToDeviceAsync("m.key.verification.done",
            state.PeerUser, state.PeerDevice, new JsonObject
            {
                ["transaction_id"] = state.TransactionId,
            }, ct);
        await MarkVerifiedAsync(state, ct);
    }

    private async Task MarkVerifiedAsync(VerificationState state,
        CancellationToken ct)
    {
        lock (_gate)
        {
            _store.VerifiedDevices.Add(
                $"{state.PeerUser}|{state.PeerDevice}");
            SaveLocked();
        }
        state.Stage = "done";
        state.Detail = $"verified {state.PeerDevice}";
        CleanupSas(state);
        NotifyVerification(state);
        _verifications.Remove(state.TransactionId);
        Status = state.Detail;
        Changed?.Invoke();
        if (state.PeerUser == _client.Session.UserId)
        {
            // A verified own device: cross-sign it if we can, and
            // ask it for the secrets we are missing.
            try { await SignDeviceAsync(state.PeerUser, state.PeerDevice, ct); }
            catch { }
            try { await RequestSecretsAsync(ct); }
            catch { }
        }
    }
}
