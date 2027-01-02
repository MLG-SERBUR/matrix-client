using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Elephano;

// Key backup (m.megolm_backup.v1.curve25519-aes-sha2) + SSSS
// (m.secret_storage.v1.aes-hmac-sha2) + cross-signing secret
// import and own-device signing. Restore paths never block
// unencrypted rooms: failures land in Status/LastError with the
// exact step that failed.
public sealed partial class E2ee
{
    public sealed record BackupInfo(string? Version, string? Algorithm,
        string? PublicKey, string? DefaultKeyId, bool HasPassphrase,
        string Summary);

    private async Task<JsonElement?> AccountDataAsync(string type,
        CancellationToken ct)
    {
        try
        {
            return await _client.SendJsonAsync(HttpMethod.Get,
                $"/_matrix/client/v3/user/{Uri.EscapeDataString(_client.Session.UserId)}"
                + $"/account_data/{Uri.EscapeDataString(type)}",
                null, ct);
        }
        catch { return null; }
    }

    public async Task<BackupInfo> GetBackupInfoAsync(
        CancellationToken ct = default)
    {
        string? version = null, algorithm = null, publicKey = null;
        try
        {
            var info = await _client.SendJsonAsync(HttpMethod.Get,
                "/_matrix/client/v3/room_keys/version", null, ct);
            version = info.TryGetProperty("version", out var v)
                ? v.GetString() : null;
            algorithm = info.TryGetProperty("algorithm", out var a)
                ? a.GetString() : null;
            if (info.TryGetProperty("auth_data", out var auth)
                && auth.TryGetProperty("public_key", out var pk))
                publicKey = pk.GetString();
            lock (_gate)
            {
                if (version != null) _store.BackupVersion = version;
                if (publicKey != null) _store.BackupPublicKey = publicKey;
                SaveLocked();
            }
        }
        catch { /* no backup on server */ }
        var defaultKey = await AccountDataAsync(
            "m.secret_storage.default_key", ct);
        var keyId = defaultKey?.TryGetProperty("key", out var k) == true
            ? k.GetString() : null;
        bool hasPassphrase = false;
        if (keyId != null)
        {
            var description = await AccountDataAsync(
                $"m.secret_storage.key.{keyId}", ct);
            hasPassphrase = description?.TryGetProperty(
                "passphrase", out _) == true;
        }
        var summary = version == null
            ? "no key backup on the server"
            : $"backup v{version} ({algorithm})"
              + (HasBackupSecret ? " · backup key held" : " · backup key not held")
              + (keyId == null ? " · no SSSS default key"
                 : hasPassphrase ? " · recovery key or passphrase"
                 : " · recovery key");
        return new BackupInfo(version, algorithm, publicKey, keyId,
            hasPassphrase, summary);
    }

    // Recovery key / passphrase -> SSSS -> secrets -> cross-sign
    // own device + restore megolm backup. Progress strings are
    // counts and steps only, never key material or plaintext.
    public async Task RestoreWithRecoveryKeyAsync(string recoveryKey,
        Action<string> progress, CancellationToken ct = default)
    {
        var storageKey = MatrixCrypto.DecodeRecoveryKey(recoveryKey);
        await RestoreWithStorageKeyAsync(storageKey, progress, ct);
    }

    public async Task RestoreWithPassphraseAsync(string passphrase,
        Action<string> progress, CancellationToken ct = default)
    {
        var defaultKey = await AccountDataAsync(
            "m.secret_storage.default_key", ct)
            ?? throw new InvalidOperationException(
                "no SSSS default key in account data");
        var keyId = defaultKey.GetProperty("key").GetString()!;
        var description = await AccountDataAsync(
            $"m.secret_storage.key.{keyId}", ct)
            ?? throw new InvalidOperationException(
                "SSSS key description missing");
        if (!description.TryGetProperty("passphrase", out var pp))
            throw new InvalidOperationException(
                "this SSSS key has no passphrase; use the recovery key");
        progress("deriving key from passphrase…");
        var storageKey = MatrixCrypto.PassphraseKey(passphrase,
            pp.GetProperty("salt").GetString()!,
            pp.GetProperty("iterations").GetInt32(),
            pp.TryGetProperty("bits", out var bits) ? bits.GetInt32() : 256);
        await RestoreWithStorageKeyAsync(storageKey, progress, ct);
    }

    private async Task RestoreWithStorageKeyAsync(byte[] storageKey,
        Action<string> progress, CancellationToken ct)
    {
        var defaultKey = await AccountDataAsync(
            "m.secret_storage.default_key", ct);
        var keyId = defaultKey?.TryGetProperty("key", out var k) == true
            ? k.GetString() : null;
        if (keyId != null)
        {
            var description = await AccountDataAsync(
                $"m.secret_storage.key.{keyId}", ct);
            if (description?.TryGetProperty("iv", out var iv) == true
                && description.Value.TryGetProperty("mac", out var mac)
                && iv.GetString() is { } ivB64
                && mac.GetString() is { } macB64
                && !MatrixCrypto.SsssCheckKey(storageKey, ivB64, macB64))
                progress("key check value mismatch — trying secrets anyway");
        }
        int recovered = 0;
        foreach (var name in SecretNames)
        {
            var data = await AccountDataAsync(name, ct);
            if (data?.TryGetProperty("encrypted", out var encrypted) != true)
                continue;
            // Prefer the default key's entry; fall back to any.
            JsonElement entry = default;
            bool found = false;
            if (keyId != null
                && encrypted.TryGetProperty(keyId, out entry))
                found = true;
            else
                foreach (var candidate in encrypted.EnumerateObject())
                {
                    entry = candidate.Value;
                    found = true;
                    break;
                }
            if (!found) continue;
            try
            {
                var secret = MatrixCrypto.SsssDecrypt(storageKey, name,
                    entry.GetProperty("iv").GetString()!,
                    entry.GetProperty("ciphertext").GetString()!,
                    entry.GetProperty("mac").GetString()!);
                lock (_gate)
                {
                    _store.Secrets[name] = secret;
                    SaveLocked();
                }
                recovered++;
                progress($"recovered {name}");
            }
            catch (Exception ex)
            {
                progress($"could not decrypt {name}: {ex.Message}");
            }
        }
        if (recovered == 0)
            throw new InvalidOperationException(
                "no secrets decrypted — wrong recovery key/passphrase?");
        await SignOwnDeviceAsync(ct);
        if (HasBackupSecret)
            await RestoreBackupAsync(progress, ct);
        Status = $"SSSS restore complete · {recovered} secrets";
        Changed?.Invoke();
    }

    // Import every session in the server key backup. Each
    // session_data is PkEncryption to the backup key; plaintext
    // carries the exported session key.
    public async Task RestoreBackupAsync(Action<string> progress,
        CancellationToken ct = default)
    {
        string? secret;
        lock (_gate)
            secret = _store.Secrets.GetValueOrDefault("m.megolm_backup.v1");
        if (secret == null)
            throw new InvalidOperationException(
                "megolm backup key not held (restore SSSS or verify "
                + "with another device first)");
        var info = await GetBackupInfoAsync(ct);
        if (info.Version == null)
            throw new InvalidOperationException(
                "no key backup on the server");
        // The backup secret must match the backup public key, or
        // every session would fail MAC checks one by one.
        var secretBytes = MatrixCrypto.B64Decode(secret);
        var derivedPublic = CryptoNative.Call(new
        {
            op = "pk_public",
            secret_key = MatrixCrypto.B64(secretBytes),
        }).GetProperty("public_key").GetString();
        if (info.PublicKey != null && derivedPublic != info.PublicKey)
            throw new InvalidOperationException(
                "held backup key does not match the server backup "
                + $"v{info.Version} public key");
        progress($"downloading backup v{info.Version}…");
        var backup = await _client.SendJsonAsync(HttpMethod.Get,
            $"/_matrix/client/v3/room_keys/keys?version={Uri.EscapeDataString(info.Version)}",
            null, ct);
        int imported = 0, failed = 0, total = 0;
        if (backup.TryGetProperty("rooms", out var rooms))
            foreach (var room in rooms.EnumerateObject())
            {
                if (!room.Value.TryGetProperty("sessions", out var sessions))
                    continue;
                foreach (var session in sessions.EnumerateObject())
                {
                    total++;
                    try
                    {
                        var data = session.Value.GetProperty("session_data");
                        var decrypted = CryptoNative.Call(new
                        {
                            op = "pk_decrypt",
                            secret_key = MatrixCrypto.B64(secretBytes),
                            ciphertext = data.GetProperty("ciphertext").GetString(),
                            mac = data.GetProperty("mac").GetString(),
                            ephemeral = data.GetProperty("ephemeral").GetString(),
                        });
                        var plain = Encoding.UTF8.GetString(
                            MatrixCrypto.B64Decode(decrypted
                                .GetProperty("plaintext").GetString()!));
                        using var doc = JsonDocument.Parse(plain);
                        var content = doc.RootElement;
                        // Reuse the forwarded-key import path:
                        // session_key is exported form in backups.
                        var normalized = new JsonObject
                        {
                            ["room_id"] = content.TryGetProperty(
                                "room_id", out var rid)
                                ? rid.GetString() : room.Name,
                            ["session_id"] = session.Name,
                            ["session_key"] = content
                                .GetProperty("session_key").GetString(),
                        };
                        using var normalizedDoc = JsonDocument.Parse(
                            normalized.ToJsonString());
                        ImportMegolm(normalizedDoc.RootElement,
                            _client.Session.UserId, "",
                            exported: true, forwarded: true);
                        imported++;
                    }
                    catch { failed++; }
                    if (total % 100 == 0)
                        progress($"backup: {imported} imported, "
                            + $"{failed} failed…");
                    ct.ThrowIfCancellationRequested();
                }
            }
        progress($"backup restore done: {imported} sessions imported, "
            + $"{failed} failed, {total} total");
        Status = $"backup v{info.Version}: {imported} sessions restored";
        _client.RedecryptAll();
        Changed?.Invoke();
    }

    // Upload one newly learned session to the backup when we hold
    // the backup key and it matches the current backup version.
    internal async Task MaybeBackupUploadAsync(string sessionId)
    {
        string? secret, version, publicKey;
        MegolmEntry? entry;
        lock (_gate)
        {
            secret = _store.Secrets.GetValueOrDefault("m.megolm_backup.v1");
            version = _store.BackupVersion;
            publicKey = _store.BackupPublicKey;
            entry = _store.Megolm.GetValueOrDefault(sessionId);
            if (secret == null || version.Length == 0
                || publicKey.Length == 0 || entry == null
                || _store.BackupUploaded.Contains(sessionId))
                return;
        }
        var derivedPublic = CryptoNative.Call(new
        {
            op = "pk_public",
            secret_key = MatrixCrypto.B64(MatrixCrypto.B64Decode(secret)),
        }).GetProperty("public_key").GetString();
        if (derivedPublic != publicKey) return;
        var exported = CryptoNative.Call(new
        {
            op = "megolm_export",
            pickle_key = _store.PickleKey,
            pickle = entry.Pickle,
        });
        var plain = new JsonObject
        {
            ["algorithm"] = "m.megolm.v1.aes-sha2",
            ["forwarding_curve25519_key_chain"] = new JsonArray(),
            ["room_id"] = entry.RoomId,
            ["sender_claimed_keys"] = new JsonObject(),
            ["session_id"] = sessionId,
            ["session_key"] =
                exported.GetProperty("exported_key").GetString(),
        };
        var encrypted = CryptoNative.Call(new
        {
            op = "pk_encrypt",
            public_key = publicKey,
            plaintext = MatrixCrypto.B64(
                Encoding.UTF8.GetBytes(plain.ToJsonString())),
        });
        var body = new JsonObject
        {
            ["first_message_index"] =
                exported.GetProperty("first_known_index").GetUInt32(),
            ["forwarded_count"] = entry.Forwarded ? 1 : 0,
            ["is_verified"] = false,
            ["session_data"] = new JsonObject
            {
                ["ciphertext"] =
                    encrypted.GetProperty("ciphertext").GetString(),
                ["mac"] = encrypted.GetProperty("mac").GetString(),
                ["ephemeral"] =
                    encrypted.GetProperty("ephemeral").GetString(),
            },
        };
        await _client.SendJsonAsync(HttpMethod.Put,
            $"/_matrix/client/v3/room_keys/keys/{Uri.EscapeDataString(entry.RoomId)}"
            + $"/{Uri.EscapeDataString(sessionId)}?version={Uri.EscapeDataString(version)}",
            body.ToJsonString(), default);
        lock (_gate)
        {
            _store.BackupUploaded.Add(sessionId);
            SaveLocked();
        }
    }

    // Cross-signing: with the self-signing secret held, sign this
    // device (so other clients trust it and share secrets) and
    // sign the master key with this device. Secrets are verified
    // against the published public keys before use.
    public async Task SignOwnDeviceAsync(CancellationToken ct = default)
    {
        string? selfSigning, master;
        lock (_gate)
        {
            selfSigning = _store.Secrets.GetValueOrDefault(
                "m.cross_signing.self_signing");
            master = _store.Secrets.GetValueOrDefault(
                "m.cross_signing.master");
        }
        if (selfSigning == null)
        {
            Status = "self-signing secret not held; device not cross-signed";
            return;
        }
        var userId = _client.Session.UserId;
        var devices = await QueryDevicesAsync(userId, ct);
        string? selfPublic, masterPublic;
        lock (_gate)
        {
            selfPublic = _store.CrossSigningPublic.GetValueOrDefault(
                "self_signing");
            masterPublic = _store.CrossSigningPublic.GetValueOrDefault(
                "master");
        }
        var seed = MatrixCrypto.B64Decode(selfSigning);
        var derivedSelf = CryptoNative.Call(new
        {
            op = "ed25519_public",
            seed = MatrixCrypto.B64(seed),
        }).GetProperty("public_key").GetString();
        if (selfPublic != null && derivedSelf != selfPublic)
            throw new InvalidOperationException(
                "held self-signing secret does not match published "
                + "self-signing key");
        if (master != null && masterPublic != null)
        {
            var derivedMaster = CryptoNative.Call(new
            {
                op = "ed25519_public",
                seed = MatrixCrypto.B64(MatrixCrypto.B64Decode(master)),
            }).GetProperty("public_key").GetString();
            if (derivedMaster != masterPublic)
                throw new InvalidOperationException(
                    "held master secret does not match published "
                    + "master key");
        }
        // Fetch the raw device/master key objects to sign.
        var query = new JsonObject
        {
            ["device_keys"] = new JsonObject
            {
                [userId] = new JsonArray(_store.DeviceId),
            },
        };
        var response = await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/query", query.ToJsonString(), ct);
        var upload = new JsonObject { [userId] = new JsonObject() };
        var mine = (JsonObject)upload[userId]!;
        if (response.TryGetProperty("device_keys", out var all)
            && all.TryGetProperty(userId, out var byDevice)
            && byDevice.TryGetProperty(_store.DeviceId, out var deviceObj))
        {
            var node = JsonNode.Parse(deviceObj.GetRawText())!.AsObject();
            AddSignature(node, userId, $"ed25519:{derivedSelf}",
                SignWithSeed(seed, deviceObj));
            mine[_store.DeviceId] = node;
        }
        if (masterPublic != null
            && response.TryGetProperty("master_keys", out var masters)
            && masters.TryGetProperty(userId, out var masterObj))
        {
            var node = JsonNode.Parse(masterObj.GetRawText())!.AsObject();
            AddSignature(node, userId, $"ed25519:{_store.DeviceId}",
                SignCanonical(masterObj));
            mine[masterPublic] = node;
        }
        if (mine.Count == 0) return;
        var result = await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/signatures/upload",
            upload.ToJsonString(), ct);
        if (result.TryGetProperty("failures", out var failures)
            && failures.ValueKind == JsonValueKind.Object
            && failures.EnumerateObject().Any())
            throw new InvalidOperationException(
                "signature upload failures: " + failures.GetRawText());
        lock (_gate)
        {
            _store.VerifiedDevices.Add($"{userId}|{_store.DeviceId}");
            SaveLocked();
        }
        Status = "this device is cross-signed";
        Changed?.Invoke();
    }

    private string SignWithSeed(byte[] seed, JsonElement obj)
    {
        var message = Encoding.UTF8.GetBytes(
            MatrixCrypto.SignableJson(obj));
        return CryptoNative.Call(new
        {
            op = "ed25519_sign",
            seed = MatrixCrypto.B64(seed),
            message = MatrixCrypto.B64(message),
        }).GetProperty("signature").GetString()!;
    }

    private static void AddSignature(JsonObject obj, string userId,
        string keyId, string signature)
    {
        if (obj["signatures"] is not JsonObject signatures)
            obj["signatures"] = signatures = new JsonObject();
        if (signatures[userId] is not JsonObject byUser)
            signatures[userId] = byUser = new JsonObject();
        byUser[keyId] = signature;
    }

    // Sign another of our devices with the self-signing secret
    // (after SAS verification with it).
    internal async Task SignDeviceAsync(string userId, string deviceId,
        CancellationToken ct)
    {
        string? selfSigning;
        lock (_gate)
            selfSigning = _store.Secrets.GetValueOrDefault(
                "m.cross_signing.self_signing");
        if (selfSigning == null) return;
        var seed = MatrixCrypto.B64Decode(selfSigning);
        var derivedSelf = CryptoNative.Call(new
        {
            op = "ed25519_public",
            seed = MatrixCrypto.B64(seed),
        }).GetProperty("public_key").GetString()!;
        var query = new JsonObject
        {
            ["device_keys"] = new JsonObject
            {
                [userId] = new JsonArray(deviceId),
            },
        };
        var response = await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/query", query.ToJsonString(), ct);
        if (!response.TryGetProperty("device_keys", out var all)
            || !all.TryGetProperty(userId, out var byDevice)
            || !byDevice.TryGetProperty(deviceId, out var deviceObj))
            return;
        var node = JsonNode.Parse(deviceObj.GetRawText())!.AsObject();
        AddSignature(node, userId, $"ed25519:{derivedSelf}",
            SignWithSeed(seed, deviceObj));
        var upload = new JsonObject
        {
            [userId] = new JsonObject { [deviceId] = node },
        };
        await _client.SendJsonAsync(HttpMethod.Post,
            "/_matrix/client/v3/keys/signatures/upload",
            upload.ToJsonString(), ct);
    }
}
