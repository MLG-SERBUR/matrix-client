using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Elephano;

// Pure-C# Matrix crypto plumbing that does not need vodozemac:
// canonical JSON (signing), unpadded base64, SSSS
// (m.secret_storage.v1.aes-hmac-sha2), recovery keys, encrypted
// media (AES-256-CTR + SHA-256), fingerprints. Olm/Megolm/SAS/
// PkEncryption live in the Rust vodozemac FFI (CryptoNative below);
// nothing here hand-rolls a ratchet.
public static class MatrixCrypto
{
    public static string B64(byte[] bytes) =>
        Convert.ToBase64String(bytes).TrimEnd('=');

    public static byte[] B64Decode(string s)
    {
        s = s.Trim().Replace('-', '+').Replace('_', '/').TrimEnd('=');
        s = s.PadRight((s.Length + 3) / 4 * 4, '=');
        return Convert.FromBase64String(s);
    }

    public static bool TryB64Decode(string? s, out byte[] bytes)
    {
        bytes = Array.Empty<byte>();
        if (string.IsNullOrEmpty(s)) return false;
        try { bytes = B64Decode(s); return true; }
        catch { return false; }
    }

    // Canonical JSON per Matrix spec (signing): keys sorted,
    // minimal string escaping, integers only. Used for device-key
    // / one-time-key / cross-signing signatures and the SAS
    // commitment hash; must byte-match other clients.
    public static string CanonicalJson(JsonElement el)
    {
        var sb = new StringBuilder();
        WriteCanonical(el, sb, topLevel: false);
        return sb.ToString();
    }

    // The object as signed: top-level "signatures" and "unsigned"
    // removed, then canonicalized.
    public static string SignableJson(JsonElement el)
    {
        var sb = new StringBuilder();
        WriteCanonical(el, sb, topLevel: true);
        return sb.ToString();
    }

    private static void WriteCanonical(JsonElement el, StringBuilder sb,
        bool topLevel)
    {
        switch (el.ValueKind)
        {
            case JsonValueKind.Object:
                sb.Append('{');
                bool first = true;
                foreach (var prop in el.EnumerateObject()
                    .Where(p => !topLevel
                        || p.Name is not ("signatures" or "unsigned"))
                    .OrderBy(p => p.Name, CodePointComparer.Instance))
                {
                    if (!first) sb.Append(',');
                    first = false;
                    WriteCanonicalString(prop.Name, sb);
                    sb.Append(':');
                    WriteCanonical(prop.Value, sb, topLevel: false);
                }
                sb.Append('}');
                break;
            case JsonValueKind.Array:
                sb.Append('[');
                bool firstItem = true;
                foreach (var item in el.EnumerateArray())
                {
                    if (!firstItem) sb.Append(',');
                    firstItem = false;
                    WriteCanonical(item, sb, topLevel: false);
                }
                sb.Append(']');
                break;
            case JsonValueKind.String:
                WriteCanonicalString(el.GetString()!, sb);
                break;
            case JsonValueKind.Number:
                // Spec: integers within ±(2^53-1). Anything else is
                // not signable; emit raw so verification fails
                // closed instead of silently rounding.
                if (el.TryGetInt64(out var n)
                    && Math.Abs(n) <= 9007199254740991L)
                    sb.Append(n.ToString(
                        System.Globalization.CultureInfo.InvariantCulture));
                else sb.Append(el.GetRawText());
                break;
            case JsonValueKind.True: sb.Append("true"); break;
            case JsonValueKind.False: sb.Append("false"); break;
            default: sb.Append("null"); break;
        }
    }

    private static void WriteCanonicalString(string s, StringBuilder sb)
    {
        sb.Append('"');
        foreach (var c in s)
        {
            switch (c)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 0x20)
                        sb.Append("\\u").Append(((int)c).ToString("x4",
                            System.Globalization.CultureInfo.InvariantCulture));
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
    }

    // Lexicographic by Unicode code point (spec), not UTF-16 unit.
    private sealed class CodePointComparer : IComparer<string>
    {
        public static readonly CodePointComparer Instance = new();
        public int Compare(string? x, string? y)
        {
            var a = (x ?? "").EnumerateRunes().GetEnumerator();
            var b = (y ?? "").EnumerateRunes().GetEnumerator();
            while (true)
            {
                bool ha = a.MoveNext(), hb = b.MoveNext();
                if (!ha || !hb) return ha == hb ? 0 : ha ? 1 : -1;
                int cmp = a.Current.Value.CompareTo(b.Current.Value);
                if (cmp != 0) return cmp;
            }
        }
    }

    // Session key / fingerprint display: hex, groups of 4 chars.
    public static string Fingerprint(string ed25519B64)
    {
        if (!TryB64Decode(ed25519B64, out var bytes) || bytes.Length == 0)
            return ed25519B64;
        var hex = Convert.ToHexString(bytes);
        var groups = new List<string>();
        for (int i = 0; i < hex.Length; i += 4)
            groups.Add(hex.Substring(i, Math.Min(4, hex.Length - i)));
        var lines = new List<string>();
        for (int i = 0; i < groups.Count; i += 4)
            lines.Add(string.Join(" ", groups.Skip(i).Take(4)));
        return string.Join("\n", lines);
    }

    // AES-256-CTR. .NET has no CTR mode; counter blocks are
    // encrypted with AES-ECB (the standard construction, FIPS
    // 197 cipher from the platform) and XORed. Counter is the
    // full 128-bit IV incremented big-endian, per Matrix media
    // and SSSS.
    public static byte[] AesCtr(byte[] key, byte[] iv, byte[] data)
    {
        if (iv.Length != 16) throw new ArgumentException("IV must be 16 bytes");
        using var aes = Aes.Create();
        aes.Key = key;
        aes.Mode = CipherMode.ECB;
        aes.Padding = PaddingMode.None;
        using var encryptor = aes.CreateEncryptor();
        var output = new byte[data.Length];
        var counter = (byte[])iv.Clone();
        var keystream = new byte[16];
        for (int offset = 0; offset < data.Length; offset += 16)
        {
            encryptor.TransformBlock(counter, 0, 16, keystream, 0);
            int block = Math.Min(16, data.Length - offset);
            for (int i = 0; i < block; i++)
                output[offset + i] = (byte)(data[offset + i] ^ keystream[i]);
            for (int i = 15; i >= 0; i--)
                if (++counter[i] != 0) break;
        }
        return output;
    }

    // Encrypted media file object (m.room.message content.file /
    // info.thumbnail_file): verify SHA-256 of the ciphertext,
    // then AES-256-CTR decrypt. Throws on hash mismatch — a
    // tampered download must never render.
    public static byte[] DecryptMedia(byte[] ciphertext, JsonElement file)
    {
        var iv = B64Decode(file.GetProperty("iv").GetString()!);
        var keyB64 = file.GetProperty("key").GetProperty("k").GetString()!;
        var key = B64Decode(keyB64);
        if (file.TryGetProperty("hashes", out var hashes)
            && hashes.TryGetProperty("sha256", out var sha)
            && sha.GetString() is { Length: > 0 } expected)
        {
            var actual = B64(SHA256.HashData(ciphertext));
            if (!CryptographicOperations.FixedTimeEquals(
                    Encoding.ASCII.GetBytes(actual),
                    Encoding.ASCII.GetBytes(expected.TrimEnd('='))))
                throw new InvalidOperationException(
                    "encrypted media SHA-256 mismatch");
        }
        // Spec: IV's most significant bit is cleared by senders so
        // the counter cannot wrap into reuse; clear defensively.
        iv[0] &= 0x7f;
        return AesCtr(key, iv, ciphertext);
    }

    // ---- SSSS: m.secret_storage.v1.aes-hmac-sha2 ----
    // HKDF-SHA256(secret storage key, info = secret name) -> 64
    // bytes: AES key || HMAC key. MAC is HMAC-SHA256 over the
    // ciphertext. IV most significant bit cleared.
    private static (byte[] AesKey, byte[] MacKey) SsssKeys(
        byte[] storageKey, string name)
    {
        var derived = HKDF.DeriveKey(HashAlgorithmName.SHA256,
            storageKey, 64, salt: null,
            info: Encoding.UTF8.GetBytes(name));
        return (derived[..32], derived[32..]);
    }

    public static string SsssDecrypt(byte[] storageKey, string name,
        string ivB64, string ciphertextB64, string macB64)
    {
        var (aesKey, macKey) = SsssKeys(storageKey, name);
        var ciphertext = B64Decode(ciphertextB64);
        var expectedMac = B64Decode(macB64);
        using var hmac = new HMACSHA256(macKey);
        var actualMac = hmac.ComputeHash(ciphertext);
        if (!CryptographicOperations.FixedTimeEquals(actualMac, expectedMac))
            throw new InvalidOperationException(
                "secret storage MAC mismatch (wrong key or passphrase?)");
        var iv = B64Decode(ivB64);
        iv[0] &= 0x7f;
        return Encoding.UTF8.GetString(AesCtr(aesKey, iv, ciphertext));
    }

    // Key check value in the key description: 32 zero bytes
    // encrypted with info = "" (empty secret name).
    public static bool SsssCheckKey(byte[] storageKey, string ivB64,
        string macB64)
    {
        try
        {
            var (aesKey, macKey) = SsssKeys(storageKey, "");
            var iv = B64Decode(ivB64);
            iv[0] &= 0x7f;
            var ciphertext = AesCtr(aesKey, iv, new byte[32]);
            using var hmac = new HMACSHA256(macKey);
            return CryptographicOperations.FixedTimeEquals(
                hmac.ComputeHash(ciphertext), B64Decode(macB64));
        }
        catch { return false; }
    }

    public static (string Iv, string Ciphertext, string Mac) SsssEncrypt(
        byte[] storageKey, string name, string plaintext)
    {
        var (aesKey, macKey) = SsssKeys(storageKey, name);
        var iv = RandomNumberGenerator.GetBytes(16);
        iv[0] &= 0x7f;
        var ciphertext = AesCtr(aesKey, iv, Encoding.UTF8.GetBytes(plaintext));
        using var hmac = new HMACSHA256(macKey);
        return (B64(iv), B64(ciphertext), B64(hmac.ComputeHash(ciphertext)));
    }

    // Passphrase -> secret storage key (m.pbkdf2 in the key
    // description): PBKDF2-HMAC-SHA512.
    public static byte[] PassphraseKey(string passphrase, string saltB64,
        int iterations, int bits = 256) =>
        Rfc2898DeriveBytes.Pbkdf2(Encoding.UTF8.GetBytes(passphrase),
            B64Decode(saltB64), iterations, HashAlgorithmName.SHA512,
            bits / 8);

    // Recovery key: base58(0x8B 0x01 || 32-byte key || parity),
    // parity = XOR of all preceding bytes. Displayed in groups
    // of 4. Decoding validates prefix + parity.
    private const string Base58Alphabet =
        "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

    public static string EncodeRecoveryKey(byte[] key)
    {
        if (key.Length != 32) throw new ArgumentException("key must be 32 bytes");
        var payload = new byte[35];
        payload[0] = 0x8b; payload[1] = 0x01;
        key.CopyTo(payload, 2);
        byte parity = 0;
        for (int i = 0; i < 34; i++) parity ^= payload[i];
        payload[34] = parity;
        var encoded = Base58Encode(payload);
        var groups = new List<string>();
        for (int i = 0; i < encoded.Length; i += 4)
            groups.Add(encoded.Substring(i, Math.Min(4, encoded.Length - i)));
        return string.Join(" ", groups);
    }

    public static byte[] DecodeRecoveryKey(string text)
    {
        var compact = string.Concat(text.Where(c => !char.IsWhiteSpace(c)));
        var payload = Base58Decode(compact);
        if (payload.Length != 35 || payload[0] != 0x8b || payload[1] != 0x01)
            throw new InvalidOperationException("not a Matrix recovery key");
        byte parity = 0;
        for (int i = 0; i < 34; i++) parity ^= payload[i];
        if (parity != payload[34])
            throw new InvalidOperationException(
                "recovery key parity check failed (typo?)");
        return payload[2..34];
    }

    private static string Base58Encode(byte[] data)
    {
        int zeros = data.TakeWhile(b => b == 0).Count();
        var digits = new List<int> { 0 };
        foreach (var b in data)
        {
            int carry = b;
            for (int i = 0; i < digits.Count; i++)
            {
                carry += digits[i] << 8;
                digits[i] = carry % 58;
                carry /= 58;
            }
            while (carry > 0) { digits.Add(carry % 58); carry /= 58; }
        }
        var sb = new StringBuilder();
        sb.Append('1', zeros);
        for (int i = digits.Count - 1; i >= 0; i--)
            if (!(zeros == data.Length && i == 0))
                sb.Append(Base58Alphabet[digits[i]]);
        return sb.ToString();
    }

    private static byte[] Base58Decode(string s)
    {
        int zeros = s.TakeWhile(c => c == '1').Count();
        var bytes = new List<int> { 0 };
        foreach (var c in s)
        {
            int value = Base58Alphabet.IndexOf(c);
            if (value < 0)
                throw new InvalidOperationException(
                    $"invalid recovery key character '{c}'");
            int carry = value;
            for (int i = 0; i < bytes.Count; i++)
            {
                carry += bytes[i] * 58;
                bytes[i] = carry & 0xff;
                carry >>= 8;
            }
            while (carry > 0) { bytes.Add(carry & 0xff); carry >>= 8; }
        }
        var result = new byte[zeros + bytes.Count];
        for (int i = 0; i < bytes.Count; i++)
            result[zeros + i] = (byte)bytes[bytes.Count - 1 - i];
        return zeros == s.Length ? new byte[zeros] : result;
    }

    // SAS emoji table (spec order, index = 6-bit value).
    public static readonly (string Emoji, string Name)[] SasEmoji =
    {
        ("🐶", "Dog"), ("🐱", "Cat"), ("🦁", "Lion"), ("🐎", "Horse"),
        ("🦄", "Unicorn"), ("🐷", "Pig"), ("🐘", "Elephant"),
        ("🐰", "Rabbit"), ("🐼", "Panda"), ("🐓", "Rooster"),
        ("🐧", "Penguin"), ("🐢", "Turtle"), ("🐟", "Fish"),
        ("🐙", "Octopus"), ("🦋", "Butterfly"), ("🌷", "Flower"),
        ("🌳", "Tree"), ("🌵", "Cactus"), ("🍄", "Mushroom"),
        ("🌏", "Globe"), ("🌙", "Moon"), ("☁️", "Cloud"),
        ("🔥", "Fire"), ("🍌", "Banana"), ("🍎", "Apple"),
        ("🍓", "Strawberry"), ("🌽", "Corn"), ("🍕", "Pizza"),
        ("🎂", "Cake"), ("❤️", "Heart"), ("🙂", "Smiley"),
        ("🤖", "Robot"), ("🎩", "Hat"), ("👓", "Glasses"),
        ("🔧", "Spanner"), ("🎅", "Santa"), ("👍", "Thumbs Up"),
        ("☂️", "Umbrella"), ("⌛", "Hourglass"), ("⏰", "Clock"),
        ("🎁", "Gift"), ("💡", "Light Bulb"), ("📕", "Book"),
        ("✏️", "Pencil"), ("📎", "Paperclip"), ("✂️", "Scissors"),
        ("🔒", "Lock"), ("🔑", "Key"), ("🔨", "Hammer"),
        ("☎️", "Telephone"), ("🏁", "Flag"), ("🚂", "Train"),
        ("🚲", "Bicycle"), ("✈️", "Aeroplane"), ("🚀", "Rocket"),
        ("🏆", "Trophy"), ("⚽", "Ball"), ("🎸", "Guitar"),
        ("🎺", "Trumpet"), ("🔔", "Bell"), ("⚓", "Anchor"),
        ("🎧", "Headphones"), ("📁", "Folder"), ("📌", "Pin"),
    };
}

public sealed class CryptoException(string message) : Exception(message);

// P/Invoke wrapper for elephano_crypto (Rust vodozemac FFI).
// Graceful absence: if the native library is missing (e.g. a
// build without the native step), Available=false and unencrypted
// rooms keep working; encrypted ones show an honest reason.
public static class CryptoNative
{
    private static readonly object Gate = new();
    private static bool? _available;
    private static string _version = "";

    [DllImport("elephano_crypto", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr elephano_crypto_call(byte[] request);

    [DllImport("elephano_crypto", CallingConvention = CallingConvention.Cdecl)]
    private static extern void elephano_crypto_free(IntPtr ptr);

    static CryptoNative()
    {
        NativeLibrary.SetDllImportResolver(typeof(CryptoNative).Assembly,
            (name, assembly, path) =>
            {
                if (name != "elephano_crypto") return IntPtr.Zero;
                foreach (var candidate in Candidates())
                    if (NativeLibrary.TryLoad(candidate, out var handle))
                        return handle;
                return IntPtr.Zero;
            });
    }

    private static IEnumerable<string> Candidates()
    {
        var env = Environment.GetEnvironmentVariable("ELEPHANO_CRYPTO_LIB");
        if (!string.IsNullOrEmpty(env)) yield return env;
        var file = OperatingSystem.IsWindows() ? "elephano_crypto.dll"
            : OperatingSystem.IsMacOS() ? "libelephano_crypto.dylib"
            : "libelephano_crypto.so";
        var baseDir = AppContext.BaseDirectory;
        yield return Path.Combine(baseDir, file);
        yield return file;
        // .NET runtime pack layout (Android/Windows publish may
        // place natives under runtimes/<rid>/native/).
        var runtimes = Path.Combine(baseDir, "runtimes");
        if (Directory.Exists(runtimes))
            foreach (var found in Directory.EnumerateFiles(
                runtimes, file, SearchOption.AllDirectories))
                yield return found;
    }

    public static bool Available
    {
        get
        {
            lock (Gate)
            {
                if (_available == null)
                {
                    try
                    {
                        var result = CallRaw("{\"op\":\"version\"}");
                        _version = result.GetProperty("vodozemac")
                            .GetString() ?? "";
                        _available = true;
                    }
                    catch { _available = false; }
                }
                return _available.Value;
            }
        }
    }

    public static string Version => Available ? _version : "";

    // One FFI call: request object -> result object. Throws
    // CryptoException with the FFI's category error (never key
    // material or plaintext).
    public static JsonElement Call(object request)
    {
        if (!Available)
            throw new CryptoException("crypto library unavailable");
        return CallRaw(JsonSerializer.Serialize(request));
    }

    private static JsonElement CallRaw(string requestJson)
    {
        var bytes = Encoding.UTF8.GetBytes(requestJson + "\0");
        var ptr = elephano_crypto_call(bytes);
        if (ptr == IntPtr.Zero)
            throw new CryptoException("crypto library returned null");
        try
        {
            var text = Marshal.PtrToStringUTF8(ptr)
                ?? throw new CryptoException("crypto library returned empty");
            using var doc = JsonDocument.Parse(text);
            var root = doc.RootElement;
            if (root.TryGetProperty("ok", out var ok)
                && ok.ValueKind == JsonValueKind.True)
                return root.GetProperty("result").Clone();
            throw new CryptoException(
                root.TryGetProperty("error", out var err)
                    ? err.GetString() ?? "crypto error"
                    : "crypto error");
        }
        finally { elephano_crypto_free(ptr); }
    }
}
