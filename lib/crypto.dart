import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as flutter_vod;
import 'package:pointycastle/export.dart' as pc;
import 'package:vodozemac/vodozemac.dart' as vod;

// E2EE layer beside the sliding-sync core (matrix.dart). Olm/Megolm/
// SAS/public-key crypto is vodozemac only; AES-CTR for encrypted
// media + secret storage uses pointycastle's AES, hashes/HMAC use
// package:crypto. Sending room messages stays disabled: this layer
// only does key upload, to-device key plumbing, decryption, secret
// sharing with own verified devices, backup restore/upload, and
// verification. Keys/plaintext are never logged.

const olmAlgorithm = 'm.olm.v1.curve25519-aes-sha2';
const megolmAlgorithm = 'm.megolm.v1.aes-sha2';
const backupAlgorithm = 'm.megolm_backup.v1.curve25519-aes-sha2';
const ssssAlgorithm = 'm.secret_storage.v1.aes-hmac-sha2';
const secretNames = [
  'm.megolm_backup.v1',
  'm.cross_signing.master',
  'm.cross_signing.self_signing',
  'm.cross_signing.user_signing',
];

// ---------------------------------------------------------------------------
// Pure helpers (unit-tested without the native library)
// ---------------------------------------------------------------------------

/// Matrix canonical JSON: sorted keys, no whitespace, integers only.
String canonicalJson(Object? value) {
  if (value == null) return 'null';
  if (value is bool) return value ? 'true' : 'false';
  if (value is int) return '$value';
  if (value is num) {
    if (value == value.truncateToDouble() && value.abs() < 9007199254740992) {
      return '${value.toInt()}';
    }
    throw ArgumentError('canonical JSON: non-integer number $value');
  }
  if (value is String) return jsonEncode(value);
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  if (value is Map) {
    final keys = value.keys.map((k) => '$k').toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(value[k])}').join(',')}}';
  }
  throw ArgumentError('canonical JSON: unsupported ${value.runtimeType}');
}

/// Copy of [obj] without `signatures`/`unsigned`, for signing.
Map<String, dynamic> unsignedCopy(Map<String, dynamic> obj) => {
      for (final e in obj.entries)
        if (e.key != 'signatures' && e.key != 'unsigned') e.key: e.value,
    };

Uint8List b64Decode(String s) {
  var t = s.trim().replaceAll('-', '+').replaceAll('_', '/');
  while (t.length % 4 != 0) {
    t += '=';
  }
  return base64Decode(t);
}

String b64Encode(List<int> bytes) => base64Encode(bytes).replaceAll('=', '');

String b64UrlEncode(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

/// Ed25519 fingerprint as clients show it: groups of 4 base64 chars.
String formatFingerprint(String key) {
  final clean = key.replaceAll('=', '');
  return [
    for (var i = 0; i < clean.length; i += 4)
      clean.substring(i, min(i + 4, clean.length)),
  ].join(' ');
}

Uint8List hkdfSha256(List<int> ikm, String info, int length,
    {List<int>? salt}) {
  final effectiveSalt = salt ?? List<int>.filled(32, 0);
  final prk = hashes.Hmac(hashes.sha256, effectiveSalt).convert(ikm).bytes;
  final out = <int>[];
  var previous = <int>[];
  var counter = 1;
  while (out.length < length) {
    previous = hashes.Hmac(hashes.sha256, prk)
        .convert([...previous, ...utf8.encode(info), counter++]).bytes;
    out.addAll(previous);
  }
  return Uint8List.fromList(out.sublist(0, length));
}

/// AES-CTR with a 64-bit counter in the low half of the IV, as
/// Matrix encrypted attachments and secret storage specify
/// (WebCrypto `length: 64`). Encrypt and decrypt are the same.
Uint8List aesCtr64(List<int> key, List<int> iv, List<int> data) {
  if (iv.length != 16) throw ArgumentError('AES-CTR IV must be 16 bytes');
  final aes = pc.AESEngine()
    ..init(true, pc.KeyParameter(Uint8List.fromList(key)));
  final counter = Uint8List.fromList(iv);
  final out = Uint8List(data.length);
  final keystream = Uint8List(16);
  for (var offset = 0; offset < data.length; offset += 16) {
    aes.processBlock(counter, 0, keystream, 0);
    final n = min(16, data.length - offset);
    for (var i = 0; i < n; i++) {
      out[offset + i] = data[offset + i] ^ keystream[i];
    }
    // Increment the low 64 bits, big-endian, no carry into the top half.
    for (var i = 15; i >= 8; i--) {
      counter[i] = (counter[i] + 1) & 0xff;
      if (counter[i] != 0) break;
    }
  }
  return out;
}

Uint8List pbkdf2Sha512(
    String passphrase, List<int> salt, int iterations, int keyBytes) {
  final derivator = pc.PBKDF2KeyDerivator(pc.HMac(pc.SHA512Digest(), 128))
    ..init(pc.Pbkdf2Parameters(Uint8List.fromList(salt), iterations, keyBytes));
  final out = Uint8List(keyBytes);
  derivator.deriveKey(Uint8List.fromList(utf8.encode(passphrase)), 0, out, 0);
  return out;
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

// --- Secret storage (SSSS) -------------------------------------------------

class SsssException implements Exception {
  SsssException(this.message);
  final String message;
  @override
  String toString() => message;
}

({Uint8List aesKey, Uint8List macKey}) _ssssSubkeys(
    List<int> storageKey, String name) {
  final derived = hkdfSha256(storageKey, name, 64);
  return (
    aesKey: Uint8List.sublistView(derived, 0, 32),
    macKey: Uint8List.sublistView(derived, 32, 64),
  );
}

/// Encrypt one secret-storage item; returns {iv, ciphertext, mac}.
Map<String, String> ssssEncrypt(
    List<int> storageKey, String name, String plaintext,
    {List<int>? iv}) {
  final keys = _ssssSubkeys(storageKey, name);
  final effectiveIv = iv == null
      ? (Uint8List.fromList(
          List.generate(16, (_) => Random.secure().nextInt(256)))
        ..[8] &= 0x7f)
      : Uint8List.fromList(iv);
  final ciphertext = aesCtr64(keys.aesKey, effectiveIv, utf8.encode(plaintext));
  final mac = hashes.Hmac(hashes.sha256, keys.macKey).convert(ciphertext);
  return {
    'iv': b64Encode(effectiveIv),
    'ciphertext': b64Encode(ciphertext),
    'mac': b64Encode(mac.bytes),
  };
}

/// Decrypt one secret-storage item. Throws [SsssException] when the
/// MAC does not verify (wrong key/passphrase or tampered data).
String ssssDecrypt(List<int> storageKey, String name,
    {required String iv, required String ciphertext, required String mac}) {
  final keys = _ssssSubkeys(storageKey, name);
  final rawCiphertext = b64Decode(ciphertext);
  final expected =
      hashes.Hmac(hashes.sha256, keys.macKey).convert(rawCiphertext).bytes;
  if (!constantTimeEquals(expected, b64Decode(mac))) {
    throw SsssException('secret storage MAC check failed for $name');
  }
  return utf8.decode(aesCtr64(keys.aesKey, b64Decode(iv), rawCiphertext));
}

/// Key check from the key description: MAC of the encryption of
/// 32 zero bytes under HKDF info ''. True = correct storage key.
bool ssssKeyCheck(List<int> storageKey, String iv, String mac) {
  final keys = _ssssSubkeys(storageKey, '');
  final ciphertext = aesCtr64(keys.aesKey, b64Decode(iv), List.filled(32, 0));
  final expected =
      hashes.Hmac(hashes.sha256, keys.macKey).convert(ciphertext).bytes;
  return constantTimeEquals(expected, b64Decode(mac));
}

const _base58Alphabet =
    '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

Uint8List? _base58Decode(String input) {
  final bytes = <int>[0];
  for (final ch in input.split('')) {
    final value = _base58Alphabet.indexOf(ch);
    if (value < 0) return null;
    var carry = value;
    for (var i = 0; i < bytes.length; i++) {
      carry += bytes[i] * 58;
      bytes[i] = carry & 0xff;
      carry >>= 8;
    }
    while (carry > 0) {
      bytes.add(carry & 0xff);
      carry >>= 8;
    }
  }
  var leadingZeros = 0;
  for (final ch in input.split('')) {
    if (ch != '1') break;
    leadingZeros++;
  }
  return Uint8List.fromList(
      [...List.filled(leadingZeros, 0), ...bytes.reversed]);
}

String _base58Encode(List<int> data) {
  var leadingZeros = 0;
  for (final b in data) {
    if (b != 0) break;
    leadingZeros++;
  }
  final digits = <int>[0];
  for (final byte in data) {
    var carry = byte;
    for (var i = 0; i < digits.length; i++) {
      carry += digits[i] << 8;
      digits[i] = carry % 58;
      carry ~/= 58;
    }
    while (carry > 0) {
      digits.add(carry % 58);
      carry ~/= 58;
    }
  }
  return '1' * leadingZeros +
      digits.reversed.map((d) => _base58Alphabet[d]).join();
}

/// Recovery key (base58, 0x8b01 prefix + XOR parity) -> 32-byte
/// storage key, or null when the input is not a valid recovery key.
Uint8List? decodeRecoveryKey(String input) {
  final cleaned = input.replaceAll(RegExp(r'\s+'), '');
  if (cleaned.isEmpty) return null;
  final raw = _base58Decode(cleaned);
  if (raw == null || raw.length != 35) return null;
  if (raw[0] != 0x8b || raw[1] != 0x01) return null;
  var parity = 0;
  for (final b in raw) {
    parity ^= b;
  }
  if (parity != 0) return null;
  return Uint8List.sublistView(raw, 2, 34);
}

String encodeRecoveryKey(List<int> key) {
  final body = [0x8b, 0x01, ...key];
  var parity = 0;
  for (final b in body) {
    parity ^= b;
  }
  return _base58Encode([...body, parity]);
}

/// Storage key from a passphrase using the key description's
/// `passphrase` block (m.pbkdf2, HMAC-SHA-512).
Uint8List storageKeyFromPassphrase(
    String passphrase, Map<String, dynamic> passphraseInfo) {
  if (passphraseInfo['algorithm'] != 'm.pbkdf2') {
    throw SsssException(
        'unsupported passphrase algorithm ${passphraseInfo['algorithm']}');
  }
  final salt = passphraseInfo['salt'] as String?;
  final iterations = (passphraseInfo['iterations'] as num?)?.toInt();
  final bits = (passphraseInfo['bits'] as num?)?.toInt() ?? 256;
  if (salt == null || iterations == null || iterations <= 0) {
    throw SsssException('passphrase info in secret storage is incomplete');
  }
  return pbkdf2Sha512(passphrase, utf8.encode(salt), iterations, bits ~/ 8);
}

// --- Encrypted media -------------------------------------------------------

/// Decrypt an encrypted attachment: verify the SHA-256 of the
/// ciphertext, then AES-256-CTR with the JWK key / IV from the
/// event's `file` (or `info.thumbnail_file`) object.
Uint8List decryptEncryptedMedia(
    Uint8List ciphertext, Map<String, dynamic> fileInfo) {
  final jwk = (fileInfo['key'] as Map?)?.cast<String, dynamic>();
  final keyB64 = jwk?['k'] as String?;
  final ivB64 = fileInfo['iv'] as String?;
  if (keyB64 == null || ivB64 == null) {
    throw const FormatException('encrypted media is missing key/iv');
  }
  final expectedHash = ((fileInfo['hashes'] as Map?)?['sha256']) as String?;
  if (expectedHash != null) {
    final actual = hashes.sha256.convert(ciphertext).bytes;
    if (!constantTimeEquals(actual, b64Decode(expectedHash))) {
      throw const FormatException(
          'encrypted media hash mismatch (corrupt download)');
    }
  }
  return aesCtr64(b64Decode(keyB64), b64Decode(ivB64), ciphertext);
}

/// Inverse of [decryptEncryptedMedia], for tests.
({Uint8List ciphertext, Map<String, dynamic> fileInfo}) encryptMediaForTest(
    List<int> plaintext, List<int> key, List<int> iv, String mxc) {
  final ciphertext = aesCtr64(key, iv, plaintext);
  return (
    ciphertext: ciphertext,
    fileInfo: {
      'url': mxc,
      'key': {
        'kty': 'oct',
        'alg': 'A256CTR',
        'k': b64UrlEncode(key),
        'ext': true
      },
      'iv': b64Encode(iv),
      'hashes': {'sha256': b64Encode(hashes.sha256.convert(ciphertext).bytes)},
      'v': 'v2',
    },
  );
}

// --- Key upload payloads ---------------------------------------------------

/// Signed device_keys object for /keys/upload. [sign] signs the
/// canonical JSON and returns unpadded base64.
Map<String, dynamic> buildDeviceKeys({
  required String userId,
  required String deviceId,
  required String curve25519Key,
  required String ed25519Key,
  required String Function(String canonical) sign,
}) {
  final obj = <String, dynamic>{
    'user_id': userId,
    'device_id': deviceId,
    'algorithms': [olmAlgorithm, megolmAlgorithm],
    'keys': {
      'curve25519:$deviceId': curve25519Key,
      'ed25519:$deviceId': ed25519Key,
    },
  };
  obj['signatures'] = {
    userId: {'ed25519:$deviceId': sign(canonicalJson(obj))},
  };
  return obj;
}

/// Signed one-time / fallback keys map for /keys/upload.
Map<String, dynamic> buildSignedKeys({
  required String userId,
  required String deviceId,
  required Map<String, String> keysById,
  required String Function(String canonical) sign,
}) {
  return {
    for (final entry in keysById.entries)
      'signed_curve25519:${entry.key}': {
        'key': entry.value,
        'signatures': {
          userId: {
            'ed25519:$deviceId': sign(canonicalJson({'key': entry.value})),
          },
        },
      },
  };
}

// --- SAS representations ---------------------------------------------------

const sasEmoji = <(String, String)>[
  ('🐶', 'Dog'),
  ('🐱', 'Cat'),
  ('🦁', 'Lion'),
  ('🐎', 'Horse'),
  ('🦄', 'Unicorn'),
  ('🐷', 'Pig'),
  ('🐘', 'Elephant'),
  ('🐰', 'Rabbit'),
  ('🐼', 'Panda'),
  ('🐓', 'Rooster'),
  ('🐧', 'Penguin'),
  ('🐢', 'Turtle'),
  ('🐟', 'Fish'),
  ('🐙', 'Octopus'),
  ('🦋', 'Butterfly'),
  ('🌷', 'Flower'),
  ('🌳', 'Tree'),
  ('🌵', 'Cactus'),
  ('🍄', 'Mushroom'),
  ('🌏', 'Globe'),
  ('🌙', 'Moon'),
  ('☁️', 'Cloud'),
  ('🔥', 'Fire'),
  ('🍌', 'Banana'),
  ('🍎', 'Apple'),
  ('🍓', 'Strawberry'),
  ('🌽', 'Corn'),
  ('🍕', 'Pizza'),
  ('🎂', 'Cake'),
  ('❤️', 'Heart'),
  ('😀', 'Smiley'),
  ('🤖', 'Robot'),
  ('🎩', 'Hat'),
  ('👓', 'Glasses'),
  ('🔧', 'Wrench'),
  ('🎅', 'Santa'),
  ('👍', 'Thumbs up'),
  ('☂️', 'Umbrella'),
  ('⌛', 'Hourglass'),
  ('⏰', 'Clock'),
  ('🎁', 'Gift'),
  ('💡', 'Light Bulb'),
  ('📕', 'Book'),
  ('✏️', 'Pencil'),
  ('📎', 'Paperclip'),
  ('✂️', 'Scissors'),
  ('🔒', 'Lock'),
  ('🔑', 'Key'),
  ('🔨', 'Hammer'),
  ('☎️', 'Telephone'),
  ('🏁', 'Flag'),
  ('🚂', 'Train'),
  ('🚲', 'Bicycle'),
  ('✈️', 'Airplane'),
  ('🚀', 'Rocket'),
  ('🏆', 'Trophy'),
  ('⚽', 'Ball'),
  ('🎸', 'Guitar'),
  ('🎺', 'Trumpet'),
  ('🔔', 'Bell'),
  ('⚓', 'Anchor'),
  ('🎧', 'Headphones'),
  ('📁', 'Folder'),
  ('📌', 'Pin'),
];

List<(String, String)> sasEmojisFromBytes(List<int> bytes) {
  final indices = [
    bytes[0] >> 2,
    ((bytes[0] & 0x3) << 4) | (bytes[1] >> 4),
    ((bytes[1] & 0xf) << 2) | (bytes[2] >> 6),
    bytes[2] & 0x3f,
    bytes[3] >> 2,
    ((bytes[3] & 0x3) << 4) | (bytes[4] >> 4),
    ((bytes[4] & 0xf) << 2) | (bytes[5] >> 6),
  ];
  return [for (final i in indices) sasEmoji[i]];
}

List<int> sasDecimalsFromBytes(List<int> bytes) {
  final bits = bytes.map((b) => b.toRadixString(2).padLeft(8, '0')).join();
  return [
    for (var i = 0; i < 3; i++)
      int.parse(bits.substring(i * 13, i * 13 + 13), radix: 2) + 1000,
  ];
}

// --- Backup session data ---------------------------------------------------

/// Parsed plaintext of one backed-up Megolm session.
class BackupSessionData {
  BackupSessionData({
    required this.sessionKey,
    required this.senderKey,
    this.senderClaimedEd25519,
    this.forwardingChain = const [],
  });
  final String sessionKey;
  final String senderKey;
  final String? senderClaimedEd25519;
  final List<String> forwardingChain;

  static BackupSessionData? tryParse(Map<String, dynamic> json) {
    final sessionKey = json['session_key'] as String?;
    if (sessionKey == null || sessionKey.isEmpty) return null;
    if (json['algorithm'] != null && json['algorithm'] != megolmAlgorithm) {
      return null;
    }
    return BackupSessionData(
      sessionKey: sessionKey,
      senderKey: json['sender_key'] as String? ?? '',
      senderClaimedEd25519:
          ((json['sender_claimed_keys'] as Map?)?['ed25519']) as String?,
      forwardingChain:
          ((json['forwarding_curve25519_key_chain'] as List?) ?? const [])
              .whereType<String>()
              .toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'algorithm': megolmAlgorithm,
        'forwarding_curve25519_key_chain': forwardingChain,
        'sender_claimed_keys': {
          if (senderClaimedEd25519 != null) 'ed25519': senderClaimedEd25519,
        },
        'sender_key': senderKey,
        'session_key': sessionKey,
      };
}

// ---------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------

typedef CryptoRequest = Future<dynamic> Function(String method, Uri uri,
    {Object? json});

/// Persistence split: small secrets (pickle/store keys) go to the
/// platform secure storage; the bulk state blob is encrypted by the
/// engine before it reaches [writeBlob] (a plain file is fine).
abstract class CryptoStore {
  Future<String?> readSecret(String key);
  Future<void> writeSecret(String key, String value);
  Future<void> deleteSecret(String key);
  Future<String?> readBlob();
  Future<void> writeBlob(String value);
  Future<void> deleteBlob();
}

class MemoryCryptoStore implements CryptoStore {
  final secrets = <String, String>{};
  String? blob;
  @override
  Future<String?> readSecret(String key) async => secrets[key];
  @override
  Future<void> writeSecret(String key, String value) async =>
      secrets[key] = value;
  @override
  Future<void> deleteSecret(String key) async => secrets.remove(key);
  @override
  Future<String?> readBlob() async => blob;
  @override
  Future<void> writeBlob(String value) async => blob = value;
  @override
  Future<void> deleteBlob() async => blob = null;
}

class CryptoDecryptException implements Exception {
  CryptoDecryptException(this.reason, {this.sessionId, this.senderKey});
  final String reason;
  final String? sessionId;
  final String? senderKey;
  @override
  String toString() => reason;
}

enum VerificationState {
  requested, // incoming request, waiting for user to accept
  waitingReady,
  waitingStart,
  waitingAccept,
  waitingKey,
  sasShown, // emojis/decimals ready for user compare
  waitingMac,
  done,
  cancelled,
}

class SasVerification {
  SasVerification({
    required this.transactionId,
    required this.peerUserId,
    required this.peerDeviceId,
    required this.initiatedByMe,
    required this.state,
  });
  final String transactionId;
  final String peerUserId;
  String peerDeviceId;
  final bool initiatedByMe;
  VerificationState state;
  List<(String, String)> emojis = const [];
  List<int> decimals = const [];
  String? error;
  bool get needsUser =>
      state == VerificationState.requested ||
      state == VerificationState.sasShown;
}

class OwnDevice {
  OwnDevice(this.deviceId, this.ed25519Key, this.curve25519Key,
      {this.displayName, this.verified = false, this.isSelf = false});
  final String deviceId;
  final String? ed25519Key;
  final String? curve25519Key;
  final String? displayName;
  final bool verified;
  final bool isSelf;
}

class _InboundMeta {
  _InboundMeta(this.session, this.roomId, this.senderKey,
      this.senderClaimedEd25519, this.forwardingChain,
      {this.backedUp = false, String? exportedKey})
      : exportedKey = exportedKey ?? session.exportAtFirstKnownIndex();
  vod.InboundGroupSession session;
  String roomId;
  String senderKey;
  String? senderClaimedEd25519;
  List<String> forwardingChain;
  bool backedUp;

  /// Session exported at import time, before any decryption
  /// advanced the ratchet. Forwarding/backup use this so the
  /// recipient can decrypt from the earliest index we hold, not
  /// merely from wherever our ratchet has reached.
  String exportedKey;
}

class CryptoEngine {
  CryptoEngine({
    required CryptoStore store,
    required CryptoRequest request,
    required Future<Map<String, dynamic>?> Function(String type) accountData,
    required void Function() onChanged,
  })  : _store = store,
        _request = request,
        _accountData = accountData,
        _onChanged = onChanged;

  final CryptoStore _store;
  final CryptoRequest _request;
  final Future<Map<String, dynamic>?> Function(String type) _accountData;
  final void Function() _onChanged;

  bool ready = false;
  String? error;
  String? statusNote;
  String baseUrl = '';
  String userId = '';
  String deviceId = '';

  vod.Account? _account;
  Uint8List? _pickleKey;
  Uint8List? _storeKey;

  final _olmSessions = <String, vod.Session>{}; // by peer curve25519 key
  final _olmMeta = <String, ({String userId, String deviceId})>{};
  final _inbound = <String, _InboundMeta>{}; // by session id
  final _withheld = <String, String>{}; // session id -> reason
  final _verifiedDevices = <String>{}; // "userId|deviceId"
  final _secrets = <String, String>{};
  final _secretRequests = <String, String>{}; // request id -> secret name
  final _keyRequestsSent = <String, String>{}; // session id -> request id
  String? _toDeviceSince;
  bool _identityUploaded = false;
  int? _serverOtkCount;
  List<String>? _unusedFallbackTypes;

  // Cross-signing public keys from /keys/query.
  String? masterKey;
  String? selfSigningKey;
  String? userSigningKey;
  bool ownDeviceCrossSigned = false;

  // Key backup.
  String? backupVersion;
  String? backupPublicKey;
  String? backupError;
  bool get hasBackupKey => _secrets.containsKey('m.megolm_backup.v1');
  bool get hasCrossSigningSecrets =>
      _secrets.containsKey('m.cross_signing.self_signing');
  Set<String> get heldSecretNames => _secrets.keys.toSet();
  int get inboundSessionCount => _inbound.length;
  String? get fingerprint => _account?.ed25519Key.toBase64();
  String? get curve25519Key => _account?.curve25519Key.toBase64();
  String? get toDeviceSince => _toDeviceSince;

  SasVerification? verification;
  vod.Sas? _sas;
  vod.EstablishedSas? _establishedSas;
  String _sasMacMethod = 'hkdf-hmac-sha256.v2';
  String? _sasCommitment;
  Map<String, dynamic>? _sasStartContent;
  bool _sasConfirmedByMe = false;
  bool _sasMacVerified = false;

  final _deviceKeysCache = <String, Map<String, dynamic>>{};
  bool _initializing = false;
  bool _saveQueued = false;
  bool _saveDirty = false;
  bool _uploadingKeys = false;
  List<OwnDevice>? _otherDevicesCache;

  String _txn() =>
      'eleflant-${DateTime.now().millisecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}';

  Uri _uri(String path) => Uri.parse('$baseUrl$path');

  // --- lifecycle -----------------------------------------------------------

  Future<void> init({
    required String baseUrl,
    required String userId,
    required String deviceId,
  }) async {
    if (_initializing) return;
    if (ready && this.userId == userId && this.deviceId == deviceId) return;
    _initializing = true;
    this.baseUrl = baseUrl;
    this.userId = userId;
    this.deviceId = deviceId;
    try {
      if (!vod.isInitialized()) await flutter_vod.init();
    } catch (e) {
      error = 'Encryption library failed to load: $e';
      _initializing = false;
      _onChanged();
      return;
    }
    try {
      await _loadOrCreate();
      ready = true;
      error = null;
    } catch (e) {
      error = 'Encryption setup failed: $e';
      _initializing = false;
      _onChanged();
      return;
    }
    _initializing = false;
    _onChanged();
    // Network plumbing must not block sync/unencrypted rooms.
    unawaited(_bootstrapNetwork());
  }

  Future<void> _bootstrapNetwork() async {
    try {
      await refreshCrossSigningAndDevices();
    } catch (_) {/* status surfaces via settings */}
    try {
      await ensureKeysUploaded();
    } catch (e) {
      statusNote = 'Key upload failed: $e';
    }
    try {
      await refreshBackupInfo();
    } catch (_) {}
    if (hasCrossSigningSecrets) {
      try {
        await signOwnDeviceIfPossible();
      } catch (_) {}
    }
    if (!hasBackupKey || !hasCrossSigningSecrets) {
      try {
        await requestSecretsFromOwnDevices();
      } catch (_) {}
    }
    _onChanged();
  }

  Future<Uint8List> _secretKey(String name) async {
    final existing = await _store.readSecret(name);
    if (existing != null) {
      try {
        final bytes = b64Decode(existing);
        if (bytes.length == 32) return bytes;
      } catch (_) {}
    }
    final fresh = Uint8List.fromList(
        List.generate(32, (_) => Random.secure().nextInt(256)));
    await _store.writeSecret(name, b64Encode(fresh));
    return fresh;
  }

  Future<void> _loadOrCreate() async {
    _pickleKey = await _secretKey('eleflant_crypto_pickle_key');
    _storeKey = await _secretKey('eleflant_crypto_store_key');
    final blob = await _store.readBlob();
    if (blob != null) {
      try {
        final state = _decryptBlob(blob);
        if (state['userId'] == userId && state['deviceId'] == deviceId) {
          _restoreState(state);
          return;
        }
        statusNote =
            'Crypto identity was for a different device; created a new one.';
      } catch (_) {
        statusNote =
            'Saved crypto state could not be read; created a new identity.';
      }
    }
    _account = vod.Account();
    _identityUploaded = false;
    await _save();
  }

  Map<String, dynamic> _decryptBlob(String blob) {
    final outer = jsonDecode(blob) as Map<String, dynamic>;
    final keys = _ssssSubkeys(_storeKey!, 'eleflant-crypto-store');
    final ciphertext = b64Decode(outer['ciphertext'] as String);
    final expected =
        hashes.Hmac(hashes.sha256, keys.macKey).convert(ciphertext).bytes;
    if (!constantTimeEquals(expected, b64Decode(outer['mac'] as String))) {
      throw const FormatException('crypto store MAC mismatch');
    }
    final plain =
        aesCtr64(keys.aesKey, b64Decode(outer['iv'] as String), ciphertext);
    return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
  }

  void _restoreState(Map<String, dynamic> state) {
    _account = vod.Account.fromPickleEncrypted(
        pickle: state['account'] as String, pickleKey: _pickleKey!);
    _identityUploaded = state['identityUploaded'] == true;
    _toDeviceSince = state['toDeviceSince'] as String?;
    for (final entry in ((state['olm'] as Map?) ?? {}).entries) {
      final v = (entry.value as Map).cast<String, dynamic>();
      try {
        _olmSessions[entry.key as String] = vod.Session.fromPickleEncrypted(
            pickle: v['pickle'] as String, pickleKey: _pickleKey!);
        _olmMeta[entry.key as String] = (
          userId: v['userId'] as String? ?? '',
          deviceId: v['deviceId'] as String? ?? '',
        );
      } catch (_) {/* drop corrupt session */}
    }
    for (final entry in ((state['inbound'] as Map?) ?? {}).entries) {
      final v = (entry.value as Map).cast<String, dynamic>();
      try {
        _inbound[entry.key as String] = _InboundMeta(
          vod.InboundGroupSession.fromPickleEncrypted(
              pickle: v['pickle'] as String, pickleKey: _pickleKey!),
          v['roomId'] as String? ?? '',
          v['senderKey'] as String? ?? '',
          v['senderClaimedEd25519'] as String?,
          ((v['forwardingChain'] as List?) ?? const [])
              .whereType<String>()
              .toList(),
          backedUp: v['backedUp'] == true,
          exportedKey: v['exportedKey'] as String?,
        );
      } catch (_) {}
    }
    _withheld.addAll(((state['withheld'] as Map?) ?? {})
        .map((k, v) => MapEntry('$k', '$v')));
    _verifiedDevices.addAll(
        ((state['verifiedDevices'] as List?) ?? []).whereType<String>());
    _secrets.addAll(
        ((state['secrets'] as Map?) ?? {}).map((k, v) => MapEntry('$k', '$v')));
    backupVersion = state['backupVersion'] as String?;
  }

  Future<void> _save() async {
    if (_account == null || _pickleKey == null || _storeKey == null) return;
    if (_saveQueued) {
      _saveDirty = true;
      return;
    }
    _saveQueued = true;
    try {
      // Let a burst of mutations coalesce into one write.
      await Future<void>.delayed(Duration.zero);
      final state = {
        'userId': userId,
        'deviceId': deviceId,
        'account': _account!.toPickleEncrypted(_pickleKey!),
        'identityUploaded': _identityUploaded,
        'toDeviceSince': _toDeviceSince,
        'backupVersion': backupVersion,
        'olm': {
          for (final e in _olmSessions.entries)
            e.key: {
              'pickle': e.value.toPickleEncrypted(_pickleKey!),
              'userId': _olmMeta[e.key]?.userId ?? '',
              'deviceId': _olmMeta[e.key]?.deviceId ?? '',
            },
        },
        'inbound': {
          for (final e in _inbound.entries)
            e.key: {
              'pickle': e.value.session.toPickleEncrypted(_pickleKey!),
              'roomId': e.value.roomId,
              'senderKey': e.value.senderKey,
              'senderClaimedEd25519': e.value.senderClaimedEd25519,
              'forwardingChain': e.value.forwardingChain,
              'backedUp': e.value.backedUp,
              'exportedKey': e.value.exportedKey,
            },
        },
        'withheld': _withheld,
        'verifiedDevices': _verifiedDevices.toList(),
        'secrets': _secrets,
      };
      final keys = _ssssSubkeys(_storeKey!, 'eleflant-crypto-store');
      final iv = Uint8List.fromList(
          List.generate(16, (_) => Random.secure().nextInt(256)))
        ..[8] &= 0x7f;
      final ciphertext =
          aesCtr64(keys.aesKey, iv, utf8.encode(jsonEncode(state)));
      final mac =
          hashes.Hmac(hashes.sha256, keys.macKey).convert(ciphertext).bytes;
      await _store.writeBlob(jsonEncode({
        'v': 1,
        'iv': b64Encode(iv),
        'mac': b64Encode(mac),
        'ciphertext': b64Encode(ciphertext),
      }));
    } finally {
      _saveQueued = false;
      if (_saveDirty) {
        _saveDirty = false;
        await _save();
      }
    }
  }

  void _queueSave() => unawaited(_save());

  Future<void> wipe() async {
    ready = false;
    _account = null;
    _olmSessions.clear();
    _olmMeta.clear();
    _inbound.clear();
    _secrets.clear();
    _verifiedDevices.clear();
    verification = null;
    await _store.deleteBlob();
    await _store.deleteSecret('eleflant_crypto_pickle_key');
    await _store.deleteSecret('eleflant_crypto_store_key');
  }

  // --- key upload ----------------------------------------------------------

  String _sign(String canonical) =>
      _account!.sign(canonical).toBase64().replaceAll('=', '');

  Map<String, dynamic> ownDeviceKeysObject() => buildDeviceKeys(
        userId: userId,
        deviceId: deviceId,
        curve25519Key: curve25519Key!,
        ed25519Key: fingerprint!,
        sign: _sign,
      );

  /// Upload device keys (once, unless the server copy differs),
  /// replenish one-time keys to ~50, keep an unused fallback key.
  /// Counts come from the upload response and the e2ee sync
  /// extension; unknown counts on first run upload a full batch.
  Future<void> ensureKeysUploaded() async {
    if (!ready || _account == null || _uploadingKeys) return;
    _uploadingKeys = true;
    try {
      await _ensureKeysUploaded();
    } finally {
      _uploadingKeys = false;
    }
  }

  Future<void> _ensureKeysUploaded() async {
    final account = _account!;
    final payload = <String, dynamic>{};

    if (!_identityUploaded) {
      payload['device_keys'] = ownDeviceKeysObject();
    }

    final freshIdentity = payload.containsKey('device_keys');
    final serverCount = _serverOtkCount;
    final unpublished = account.oneTimeKeys;
    var toGenerate = 0;
    if (freshIdentity) {
      // Server one-time keys from a previous identity are useless
      // under new device keys; always upload a fresh batch.
      if (unpublished.isEmpty) toGenerate = 50;
    } else if (serverCount == null) {
      if (unpublished.isEmpty && !_identityUploaded) toGenerate = 50;
    } else if (serverCount + unpublished.length < 25) {
      toGenerate = 50 - serverCount - unpublished.length;
    }
    final maxKeys = account.maxNumberOfOneTimeKeys;
    if (toGenerate > 0) {
      account.generateOneTimeKeys(min(toGenerate, maxKeys));
    }
    final otks = account.oneTimeKeys;
    if (otks.isNotEmpty) {
      payload['one_time_keys'] = buildSignedKeys(
        userId: userId,
        deviceId: deviceId,
        keysById: {for (final e in otks.entries) e.key: e.value.toBase64()},
        sign: _sign,
      );
    }

    final unusedFallback = _unusedFallbackTypes;
    var fallback = account.fallbackKey;
    if (fallback.isEmpty &&
        (freshIdentity ||
            (unusedFallback == null
                ? !_identityUploaded
                : !unusedFallback.contains('signed_curve25519')))) {
      account.generateFallbackKey();
      fallback = account.fallbackKey;
    }
    if (fallback.isNotEmpty) {
      payload['fallback_keys'] = buildSignedKeys(
        userId: userId,
        deviceId: deviceId,
        keysById: {for (final e in fallback.entries) e.key: e.value.toBase64()},
        sign: _sign,
      );
    }

    if (payload.isEmpty) return;
    final response = await _request(
            'POST', _uri('/_matrix/client/v3/keys/upload'), json: payload)
        as Map<String, dynamic>?;
    account.markKeysAsPublished();
    if (payload.containsKey('device_keys')) _identityUploaded = true;
    final counts = response?['one_time_key_counts'] as Map?;
    if (counts != null) {
      _serverOtkCount =
          (counts['signed_curve25519'] as num?)?.toInt() ?? _serverOtkCount;
    }
    await _save();
  }

  // --- device / cross-signing key queries ----------------------------------

  Future<Map<String, dynamic>> queryKeys(
      Map<String, List<String>> deviceKeys) async {
    final response = await _request(
        'POST', _uri('/_matrix/client/v3/keys/query'),
        json: {'device_keys': deviceKeys}) as Map<String, dynamic>;
    final all = (response['device_keys'] as Map?) ?? {};
    all.forEach((uid, devices) {
      if (devices is Map) {
        devices.forEach((did, keys) {
          if (keys is Map) {
            _deviceKeysCache['$uid|$did'] = keys.cast<String, dynamic>();
          }
        });
      }
    });
    return response;
  }

  String? _crossSigningPub(Map<String, dynamic> response, String field) {
    final entry =
        ((response[field] as Map?)?[userId] as Map?)?.cast<String, dynamic>();
    final keys = (entry?['keys'] as Map?) ?? {};
    for (final e in keys.entries) {
      if ('${e.key}'.startsWith('ed25519:')) return e.value as String?;
    }
    return null;
  }

  Future<void> refreshCrossSigningAndDevices() async {
    final response = await queryKeys({userId: []});
    masterKey = _crossSigningPub(response, 'master_keys');
    selfSigningKey = _crossSigningPub(response, 'self_signing_keys');
    userSigningKey = _crossSigningPub(response, 'user_signing_keys');
    ownDeviceCrossSigned = _isSignedBySelfSigning(userId, deviceId);
    // If the server already holds this exact identity, don't
    // re-upload device keys on every start.
    final mine = _deviceKeysCache['$userId|$deviceId'];
    final serverEd = ((mine?['keys'] as Map?)?['ed25519:$deviceId']);
    if (serverEd != null && serverEd == fingerprint) {
      _identityUploaded = true;
    }
  }

  bool _verifySignature(Map<String, dynamic> obj, String signerUserId,
      String keyId, String signerPubKey) {
    final sig = (((obj['signatures'] as Map?)?[signerUserId] as Map?)?[keyId])
        as String?;
    if (sig == null) return false;
    try {
      vod.Ed25519PublicKey.fromBase64(signerPubKey).verify(
        message: canonicalJson(unsignedCopy(obj)),
        signature: vod.Ed25519Signature.fromBase64(sig),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _isSignedBySelfSigning(String uid, String did) {
    if (uid != userId || selfSigningKey == null) return false;
    final keys = _deviceKeysCache['$uid|$did'];
    if (keys == null) return false;
    return _verifySignature(
        keys, userId, 'ed25519:$selfSigningKey', selfSigningKey!);
  }

  bool isDeviceVerified(String uid, String did) =>
      _verifiedDevices.contains('$uid|$did') ||
      _isSignedBySelfSigning(uid, did);

  Future<List<OwnDevice>> ownDevices() async {
    await refreshCrossSigningAndDevices();
    final names = <String, String>{};
    try {
      final devices = await _request('GET', _uri('/_matrix/client/v3/devices'))
          as Map<String, dynamic>;
      for (final d in (devices['devices'] as List?) ?? []) {
        if (d is Map && d['device_id'] is String) {
          names[d['device_id'] as String] = d['display_name'] as String? ?? '';
        }
      }
    } catch (_) {}
    final out = <OwnDevice>[];
    for (final entry in _deviceKeysCache.entries) {
      final parts = entry.key.split('|');
      if (parts.first != userId) continue;
      final did = parts.sublist(1).join('|');
      final keys = (entry.value['keys'] as Map?) ?? {};
      out.add(OwnDevice(
        did,
        keys['ed25519:$did'] as String?,
        keys['curve25519:$did'] as String?,
        displayName: names[did],
        verified: isDeviceVerified(userId, did),
        isSelf: did == deviceId,
      ));
    }
    out.sort((a, b) => a.deviceId.compareTo(b.deviceId));
    return out;
  }

  // --- to-device sending ---------------------------------------------------

  Future<void> sendToDevice(String type, String toUserId, String toDeviceId,
      Map<String, dynamic> content) async {
    await _request(
      'PUT',
      _uri('/_matrix/client/v3/sendToDevice/'
          '${Uri.encodeComponent(type)}/${Uri.encodeComponent(_txn())}'),
      json: {
        'messages': {
          toUserId: {toDeviceId: content},
        },
      },
    );
  }

  Future<vod.Session> _outboundSession(
      String toUserId, String toDeviceId) async {
    var deviceKeys = _deviceKeysCache['$toUserId|$toDeviceId'];
    if (deviceKeys == null) {
      await queryKeys({
        toUserId: [toDeviceId]
      });
      deviceKeys = _deviceKeysCache['$toUserId|$toDeviceId'];
    }
    final keys = (deviceKeys?['keys'] as Map?) ?? {};
    final theirCurve = keys['curve25519:$toDeviceId'] as String?;
    final theirEd = keys['ed25519:$toDeviceId'] as String?;
    if (theirCurve == null || theirEd == null) {
      throw Exception('no device keys for $toDeviceId');
    }
    final existing = _olmSessions[theirCurve];
    if (existing != null) return existing;
    final claim =
        await _request('POST', _uri('/_matrix/client/v3/keys/claim'), json: {
      'one_time_keys': {
        toUserId: {toDeviceId: 'signed_curve25519'},
      },
    }) as Map<String, dynamic>;
    final claimed = (((claim['one_time_keys'] as Map?)?[toUserId]
        as Map?)?[toDeviceId] as Map?);
    if (claimed == null || claimed.isEmpty) {
      throw Exception('no one-time key available for $toDeviceId');
    }
    final otkObj = (claimed.values.first as Map).cast<String, dynamic>();
    if (!_verifySignature(otkObj, toUserId, 'ed25519:$toDeviceId', theirEd)) {
      throw Exception('one-time key signature check failed for $toDeviceId');
    }
    final session = _account!.createOutboundSession(
      identityKey: vod.Curve25519PublicKey.fromBase64(theirCurve),
      oneTimeKey: vod.Curve25519PublicKey.fromBase64(otkObj['key'] as String),
    );
    _olmSessions[theirCurve] = session;
    _olmMeta[theirCurve] = (userId: toUserId, deviceId: toDeviceId);
    await _save();
    return session;
  }

  Future<void> sendOlmToDevice(String toUserId, String toDeviceId, String type,
      Map<String, dynamic> content) async {
    final session = await _outboundSession(toUserId, toDeviceId);
    final deviceKeys = _deviceKeysCache['$toUserId|$toDeviceId']!;
    final theirCurve =
        ((deviceKeys['keys'] as Map)['curve25519:$toDeviceId']) as String;
    final theirEd =
        ((deviceKeys['keys'] as Map)['ed25519:$toDeviceId']) as String;
    final plaintext = jsonEncode({
      'type': type,
      'content': content,
      'sender': userId,
      'sender_device': deviceId,
      'keys': {'ed25519': fingerprint},
      'recipient': toUserId,
      'recipient_keys': {'ed25519': theirEd},
    });
    final encrypted = session.encrypt(plaintext);
    await _save();
    await sendToDevice('m.room.encrypted', toUserId, toDeviceId, {
      'algorithm': olmAlgorithm,
      'sender_key': curve25519Key,
      'ciphertext': {
        theirCurve: {
          'type': encrypted.messageType,
          'body': encrypted.ciphertext,
        },
      },
    });
  }

  // --- sync extensions -----------------------------------------------------

  /// Process MSC4186 `to_device` + `e2ee` extension results.
  /// Returns true when new keys arrived (caller re-decrypts).
  Future<bool> handleSyncExtensions(Map<String, dynamic> extensions) async {
    var keysChanged = false;
    final e2ee = extensions['e2ee'] as Map?;
    if (e2ee != null) {
      final counts = e2ee['device_one_time_keys_count'] as Map?;
      if (counts != null) {
        _serverOtkCount =
            (counts['signed_curve25519'] as num?)?.toInt() ?? _serverOtkCount;
      }
      final unused = e2ee['device_unused_fallback_key_types'] as List?;
      if (unused != null) {
        _unusedFallbackTypes = unused.whereType<String>().toList();
      }
      final changed =
          ((e2ee['device_lists'] as Map?)?['changed'] as List?) ?? [];
      if (changed.isNotEmpty) {
        // Refresh cached device keys for changed users (own devices
        // matter for verification/secret sharing).
        unawaited(queryKeys({
          for (final u in changed.whereType<String>()) u: <String>[],
        }).then((_) => _onChanged()).catchError((_) {}));
      }
      unawaited(ensureKeysUploaded().catchError((_) {}));
    }
    final toDevice = extensions['to_device'] as Map?;
    if (toDevice != null) {
      for (final raw in (toDevice['events'] as List?) ?? []) {
        if (raw is! Map) continue;
        final event = raw.cast<String, dynamic>();
        try {
          if (await handleToDeviceEvent(
            event['sender'] as String? ?? '',
            event['type'] as String? ?? '',
            (event['content'] as Map?)?.cast<String, dynamic>() ?? {},
          )) {
            keysChanged = true;
          }
        } catch (_) {
          // One bad to-device message must not stall sync or lose
          // the rest of the batch.
        }
      }
      final nextBatch = toDevice['next_batch'] as String?;
      if (nextBatch != null && nextBatch.isNotEmpty) {
        _toDeviceSince = nextBatch;
        await _save();
      }
    }
    if (keysChanged) _onChanged();
    return keysChanged;
  }

  // --- to-device receiving -------------------------------------------------

  /// Dispatch one to-device event. Returns true if a room key or
  /// secret arrived. Also the unit-test entry point.
  Future<bool> handleToDeviceEvent(
      String sender, String type, Map<String, dynamic> content) async {
    switch (type) {
      case 'm.room.encrypted':
        return _handleOlm(sender, content);
      case 'm.room_key':
      case 'm.forwarded_room_key':
        // Unencrypted room keys only ever arrive inside Olm; a
        // plaintext copy is not trusted.
        return false;
      case 'm.room_key.withheld':
        final sessionId = content['session_id'] as String?;
        if (sessionId != null) {
          _withheld[sessionId] =
              '${content['code'] ?? 'withheld'}: ${content['reason'] ?? 'key withheld by sender device'}';
          _queueSave();
          _onChanged();
        }
        return false;
      case 'm.room_key_request':
        await _handleRoomKeyRequest(sender, content);
        return false;
      case 'm.secret.request':
        await _handleSecretRequest(sender, content);
        return false;
      case 'm.secret.send':
        return false; // only trusted inside Olm
      case 'm.dummy':
        return false;
      default:
        if (type.startsWith('m.key.verification.')) {
          await _handleVerification(sender, type, content);
        }
        return false;
    }
  }

  Future<bool> _handleOlm(String sender, Map<String, dynamic> content) async {
    if (!ready || _account == null) return false;
    if (content['algorithm'] != olmAlgorithm) return false;
    final senderKey = content['sender_key'] as String?;
    final ciphertexts = (content['ciphertext'] as Map?) ?? {};
    final mine = ciphertexts[curve25519Key] as Map?;
    if (senderKey == null || mine == null) return false;
    final messageType = (mine['type'] as num?)?.toInt();
    final body = mine['body'] as String?;
    if (messageType == null || body == null) return false;

    String plaintext;
    if (messageType == 0) {
      // A sender who has not heard back from us sends every
      // message as pre-key on the same session; the first one
      // consumed the one-time key, so later ones must decrypt
      // on the existing session instead of creating a new one.
      final existing = _olmSessions[senderKey];
      String? decrypted;
      if (existing != null) {
        try {
          decrypted =
              existing.decrypt(messageType: messageType, ciphertext: body);
        } catch (_) {}
      }
      if (decrypted != null) {
        plaintext = decrypted;
      } else {
        final created = _account!.createInboundSession(
          theirIdentityKey: vod.Curve25519PublicKey.fromBase64(senderKey),
          preKeyMessageBase64: body,
        );
        _olmSessions[senderKey] = created.session;
        plaintext = created.plaintext;
      }
    } else {
      final session = _olmSessions[senderKey];
      if (session == null) return false;
      plaintext = session.decrypt(messageType: messageType, ciphertext: body);
    }
    await _save();

    final inner = jsonDecode(plaintext) as Map<String, dynamic>;
    if (inner['sender'] != sender) return false;
    final recipientEd =
        ((inner['recipient_keys'] as Map?)?['ed25519']) as String?;
    if (recipientEd != null && recipientEd != fingerprint) return false;
    final senderDevice = inner['sender_device'] as String? ?? '';
    _olmMeta[senderKey] = (userId: sender, deviceId: senderDevice);
    final innerType = inner['type'] as String? ?? '';
    final innerContent =
        (inner['content'] as Map?)?.cast<String, dynamic>() ?? {};
    final claimedEd = ((inner['keys'] as Map?)?['ed25519']) as String?;

    switch (innerType) {
      case 'm.room_key':
        return _importRoomKey(innerContent,
            senderKey: senderKey,
            senderClaimedEd25519: claimedEd,
            forwardingChain: const [],
            exported: false);
      case 'm.forwarded_room_key':
        return _importRoomKey(innerContent,
            senderKey: innerContent['sender_key'] as String? ?? senderKey,
            senderClaimedEd25519:
                innerContent['sender_claimed_ed25519_key'] as String? ??
                    claimedEd,
            forwardingChain:
                ((innerContent['forwarding_curve25519_key_chain'] as List?) ??
                        const [])
                    .whereType<String>()
                    .toList(),
            exported: true);
      case 'm.secret.send':
        return _handleSecretSend(sender, innerContent);
      default:
        return false;
    }
  }

  bool _importRoomKey(Map<String, dynamic> content,
      {required String senderKey,
      required String? senderClaimedEd25519,
      required List<String> forwardingChain,
      required bool exported,
      bool fromBackup = false}) {
    if (content['algorithm'] != null &&
        content['algorithm'] != megolmAlgorithm) {
      return false;
    }
    final roomId = content['room_id'] as String? ?? '';
    final sessionKey = content['session_key'] as String?;
    if (sessionKey == null || sessionKey.isEmpty) return false;
    vod.InboundGroupSession session;
    try {
      session = exported
          ? vod.InboundGroupSession.import(sessionKey)
          : vod.InboundGroupSession(sessionKey);
    } catch (_) {
      // Backup keys are exported; some clients store the raw key.
      try {
        session = exported
            ? vod.InboundGroupSession(sessionKey)
            : vod.InboundGroupSession.import(sessionKey);
      } catch (_) {
        return false;
      }
    }
    final sessionId = session.sessionId;
    final existing = _inbound[sessionId];
    if (existing != null &&
        existing.session.firstKnownIndex <= session.firstKnownIndex) {
      if (existing.roomId.isEmpty && roomId.isNotEmpty) {
        existing.roomId = roomId;
        _queueSave();
      }
      return false;
    }
    _inbound[sessionId] = _InboundMeta(
      session,
      roomId,
      senderKey,
      senderClaimedEd25519,
      forwardingChain,
      backedUp: fromBackup || (existing?.backedUp ?? false),
    );
    _withheld.remove(sessionId);
    _queueSave();
    final requestId = _keyRequestsSent.remove(sessionId);
    if (requestId != null) {
      unawaited(_cancelKeyRequest(requestId, roomId, sessionId, senderKey)
          .catchError((_) {}));
    }
    if (!fromBackup) {
      unawaited(_backupSession(sessionId).catchError((_) {}));
    }
    return true;
  }

  // --- room event decryption -------------------------------------------------

  bool hasSession(String? sessionId) =>
      sessionId != null && _inbound.containsKey(sessionId);

  String? withheldReason(String? sessionId) => _withheld[sessionId];

  /// Decrypt one m.room.encrypted content. Throws
  /// [CryptoDecryptException] with an honest reason when the key
  /// is missing or decryption fails.
  ({String type, Map<String, dynamic> content}) decryptRoomEvent(
      String roomId, Map<String, dynamic> content) {
    if (!ready) {
      throw CryptoDecryptException(error ?? 'encryption is still starting');
    }
    if (content['algorithm'] != megolmAlgorithm) {
      throw CryptoDecryptException(
          'unsupported encryption algorithm ${content['algorithm']}');
    }
    final sessionId = content['session_id'] as String?;
    final senderKey = content['sender_key'] as String?;
    final meta = sessionId == null ? null : _inbound[sessionId];
    if (meta == null) {
      final withheld = withheldReason(sessionId);
      throw CryptoDecryptException(
        withheld != null
            ? 'key withheld ($withheld)'
            : 'missing room key for this session',
        sessionId: sessionId,
        senderKey: senderKey,
      );
    }
    final ciphertext = content['ciphertext'] as String?;
    if (ciphertext == null) {
      throw CryptoDecryptException('encrypted event has no ciphertext',
          sessionId: sessionId, senderKey: senderKey);
    }
    final cacheKey =
        '$sessionId|${hashes.sha256.convert(utf8.encode(ciphertext))}';
    final String plaintext;
    try {
      plaintext =
          _decryptCache[cacheKey] ?? meta.session.decrypt(ciphertext).plaintext;
      if (_decryptCache.length > 1000) _decryptCache.clear();
      _decryptCache[cacheKey] = plaintext;
    } catch (_) {
      throw CryptoDecryptException(
          'could not decrypt with the key held for this session '
          '(earliest index ${meta.session.firstKnownIndex})',
          sessionId: sessionId,
          senderKey: senderKey);
    }
    // Megolm ratchet state advanced; persist it.
    _queueSave();
    final inner = jsonDecode(plaintext) as Map<String, dynamic>;
    final innerRoom = inner['room_id'] as String?;
    if (innerRoom != null && innerRoom.isNotEmpty && innerRoom != roomId) {
      throw CryptoDecryptException('decrypted event is for a different room',
          sessionId: sessionId, senderKey: senderKey);
    }
    return (
      type: inner['type'] as String? ?? 'm.room.message',
      content: (inner['content'] as Map?)?.cast<String, dynamic>() ?? {},
    );
  }

  // --- key requests ----------------------------------------------------------

  final _autoRequested = <String>{};
  final _decryptCache = <String, String>{};

  /// Ask own other devices for a missing session key. Automatic
  /// requests are once per session per run; the UI button forces.
  Future<void> requestKeys(String roomId, String? sessionId, String? senderKey,
      {bool force = false}) async {
    if (!ready || sessionId == null) return;
    if (!force && !_autoRequested.add(sessionId)) return;
    _otherDevicesCache ??=
        (await ownDevices()).where((d) => !d.isSelf).toList();
    final others = _otherDevicesCache!;
    if (others.isEmpty) {
      if (force) {
        throw Exception('no other devices to request keys from');
      }
      return;
    }
    final requestId = _txn();
    _keyRequestsSent[sessionId] = requestId;
    for (final device in others) {
      await sendToDevice('m.room_key_request', userId, device.deviceId, {
        'action': 'request',
        'body': {
          'algorithm': megolmAlgorithm,
          'room_id': roomId,
          'session_id': sessionId,
          'sender_key': senderKey ?? '',
        },
        'request_id': requestId,
        'requesting_device_id': deviceId,
      });
    }
  }

  Future<void> _cancelKeyRequest(String requestId, String roomId,
      String sessionId, String senderKey) async {
    _otherDevicesCache ??=
        (await ownDevices()).where((d) => !d.isSelf).toList();
    for (final device in _otherDevicesCache!) {
      await sendToDevice('m.room_key_request', userId, device.deviceId, {
        'action': 'cancel',
        'body': {
          'algorithm': megolmAlgorithm,
          'room_id': roomId,
          'session_id': sessionId,
          'sender_key': senderKey,
        },
        'request_id': requestId,
        'requesting_device_id': deviceId,
      });
    }
  }

  Future<void> _handleRoomKeyRequest(
      String sender, Map<String, dynamic> content) async {
    // Only own other devices get keys from us. (Other users'
    // devices asking is exactly what key withholding is for.)
    if (sender != userId) return;
    if (content['action'] != 'request') return;
    final requestingDevice = content['requesting_device_id'] as String?;
    final body = (content['body'] as Map?)?.cast<String, dynamic>() ?? {};
    final sessionId = body['session_id'] as String?;
    if (requestingDevice == null || sessionId == null) return;
    final meta = _inbound[sessionId];
    if (meta == null) return;
    await refreshCrossSigningAndDevices();
    if (!isDeviceVerified(userId, requestingDevice)) {
      // Unverified own device: withhold, like other clients. The
      // user verifies (SAS / recovery key) to unlock sharing.
      await sendToDevice('m.room_key.withheld', userId, requestingDevice, {
        'algorithm': megolmAlgorithm,
        'room_id': body['room_id'] ?? meta.roomId,
        'session_id': sessionId,
        'sender_key': meta.senderKey,
        'code': 'm.unverified',
        'reason': 'requesting device is not verified',
      });
      return;
    }
    await sendOlmToDevice(userId, requestingDevice, 'm.forwarded_room_key', {
      'algorithm': megolmAlgorithm,
      'room_id': body['room_id'] ?? meta.roomId,
      'session_id': sessionId,
      'session_key': meta.exportedKey,
      'sender_key': meta.senderKey,
      'sender_claimed_ed25519_key': meta.senderClaimedEd25519 ?? '',
      'forwarding_curve25519_key_chain': meta.forwardingChain,
    });
  }

  // --- secret sharing --------------------------------------------------------

  Future<void> requestSecretsFromOwnDevices() async {
    final missing = secretNames.where((n) => !_secrets.containsKey(n));
    if (missing.isEmpty) return;
    final devices = await ownDevices();
    final others = devices.where((d) => !d.isSelf).toList();
    if (others.isEmpty) return;
    for (final name in missing) {
      final requestId = _txn();
      _secretRequests[requestId] = name;
      for (final device in others) {
        await sendToDevice('m.secret.request', userId, device.deviceId, {
          'action': 'request',
          'name': name,
          'request_id': requestId,
          'requesting_device_id': deviceId,
        });
      }
    }
  }

  Future<void> _handleSecretRequest(
      String sender, Map<String, dynamic> content) async {
    if (sender != userId || content['action'] != 'request') return;
    final name = content['name'] as String?;
    final requestId = content['request_id'] as String?;
    final requestingDevice = content['requesting_device_id'] as String?;
    if (name == null || requestId == null || requestingDevice == null) {
      return;
    }
    final secret = _secrets[name];
    if (secret == null) return;
    await refreshCrossSigningAndDevices();
    if (!isDeviceVerified(userId, requestingDevice)) return;
    await sendOlmToDevice(userId, requestingDevice, 'm.secret.send', {
      'request_id': requestId,
      'secret': secret,
    });
  }

  bool _handleSecretSend(String sender, Map<String, dynamic> content) {
    if (sender != userId) return false;
    final requestId = content['request_id'] as String?;
    final secret = content['secret'] as String?;
    final name = requestId == null ? null : _secretRequests.remove(requestId);
    if (name == null || secret == null || secret.isEmpty) return false;
    _secrets[name] = secret;
    _queueSave();
    statusNote = 'Received $name from another device.';
    unawaited(_afterSecretsArrived().catchError((_) {}));
    return true;
  }

  Future<void> _afterSecretsArrived() async {
    if (hasCrossSigningSecrets) await signOwnDeviceIfPossible();
    if (hasBackupKey) {
      await refreshBackupInfo();
      // Restoring the whole backup on secret arrival is what a
      // verified new device does; progress shows in Settings.
      await restoreBackup();
    }
    _onChanged();
  }

  // --- cross-signing ---------------------------------------------------------

  vod.PkSigning? _signingFromSecret(String name) {
    final secret = _secrets[name];
    if (secret == null) return null;
    try {
      return vod.PkSigning.fromSecretKey(secret);
    } catch (_) {
      return null;
    }
  }

  /// With the self-signing secret (from SSSS / secret sharing),
  /// sign this device so other clients treat it as verified, and
  /// sign the master key with this device. No-op without secrets.
  Future<bool> signOwnDeviceIfPossible() async {
    final selfSigning = _signingFromSecret('m.cross_signing.self_signing');
    if (selfSigning == null) return false;
    await refreshCrossSigningAndDevices();
    if (selfSigningKey == null ||
        selfSigning.publicKey.toBase64().replaceAll('=', '') !=
            selfSigningKey!.replaceAll('=', '')) {
      statusNote = 'Self-signing secret does not match the published key.';
      return false;
    }
    final uploads = <String, dynamic>{};
    if (!ownDeviceCrossSigned) {
      final deviceObj = ownDeviceKeysObject();
      final canonical = canonicalJson(unsignedCopy(deviceObj));
      final signatures =
          (deviceObj['signatures'] as Map).cast<String, dynamic>();
      (signatures[userId] as Map)['ed25519:$selfSigningKey'] =
          selfSigning.sign(canonical).toBase64().replaceAll('=', '');
      uploads[deviceId] = deviceObj;
    }
    // Sign the master key with this device (marks master trusted
    // by this device for other clients' verification UI).
    if (masterKey != null) {
      final masterObj = <String, dynamic>{
        'user_id': userId,
        'usage': ['master'],
        'keys': {'ed25519:$masterKey': masterKey},
      };
      masterObj['signatures'] = {
        userId: {
          'ed25519:$deviceId': _sign(canonicalJson(unsignedCopy(masterObj))),
        },
      };
      uploads[masterKey!] = masterObj;
    }
    if (uploads.isEmpty) return ownDeviceCrossSigned;
    await _request('POST', _uri('/_matrix/client/v3/keys/signatures/upload'),
        json: {userId: uploads});
    await refreshCrossSigningAndDevices();
    statusNote = ownDeviceCrossSigned
        ? 'This device is signed by your self-signing key (verified).'
        : 'Signed this device; server copy not yet confirmed.';
    _onChanged();
    return ownDeviceCrossSigned;
  }

  Future<void> _signPeerDevice(String peerUserId, String peerDeviceId) async {
    if (peerUserId != userId) return;
    final selfSigning = _signingFromSecret('m.cross_signing.self_signing');
    if (selfSigning == null || selfSigningKey == null) return;
    await queryKeys({
      peerUserId: [peerDeviceId]
    });
    final obj = _deviceKeysCache['$peerUserId|$peerDeviceId'];
    if (obj == null) return;
    final copy = jsonDecode(jsonEncode(obj)) as Map<String, dynamic>;
    final canonical = canonicalJson(unsignedCopy(copy));
    final signatures =
        ((copy['signatures'] as Map?) ?? {}).cast<String, dynamic>();
    final mine = ((signatures[userId] as Map?) ?? {}).cast<String, dynamic>();
    mine['ed25519:$selfSigningKey'] =
        selfSigning.sign(canonical).toBase64().replaceAll('=', '');
    signatures[userId] = mine;
    copy['signatures'] = signatures;
    await _request('POST', _uri('/_matrix/client/v3/keys/signatures/upload'),
        json: {
          userId: {peerDeviceId: copy}
        });
  }

  // --- key backup ------------------------------------------------------------

  Future<void> refreshBackupInfo() async {
    try {
      final info =
          await _request('GET', _uri('/_matrix/client/v3/room_keys/version'))
              as Map<String, dynamic>;
      if (info['algorithm'] != backupAlgorithm) {
        backupError = 'unsupported backup algorithm ${info['algorithm']}';
        backupVersion = null;
        return;
      }
      backupVersion = info['version'] as String?;
      backupPublicKey = ((info['auth_data'] as Map?)?['public_key']) as String?;
      backupError = null;
      _queueSave();
    } catch (e) {
      if ('$e'.contains('404') || '$e'.contains('M_NOT_FOUND')) {
        backupVersion = null;
        backupPublicKey = null;
        backupError = 'no key backup on the server';
      } else {
        backupError = 'could not read key backup: $e';
      }
    }
  }

  vod.PkDecryption? _backupDecryption() {
    final secret = _secrets['m.megolm_backup.v1'];
    if (secret == null) return null;
    try {
      return vod.PkDecryption.fromSecretKey(
          vod.Curve25519PublicKey.fromBase64(secret));
    } catch (_) {
      return null;
    }
  }

  bool get backupKeyMatches {
    final decryption = _backupDecryption();
    return decryption != null &&
        backupPublicKey != null &&
        decryption.publicKey.replaceAll('=', '') ==
            backupPublicKey!.replaceAll('=', '');
  }

  /// Download and import every backed-up session. Returns
  /// (imported, failed). Progress via [onProgress] (done, total).
  Future<(int, int)> restoreBackup(
      {void Function(int done, int total)? onProgress}) async {
    await refreshBackupInfo();
    if (backupVersion == null) {
      throw Exception(backupError ?? 'no key backup');
    }
    final decryption = _backupDecryption();
    if (decryption == null) {
      throw Exception(
          'no backup key yet — enter your recovery key/passphrase or '
          'verify with another device');
    }
    if (!backupKeyMatches) {
      throw Exception('backup key does not match the backup on the server '
          '(version $backupVersion)');
    }
    final data = await _request(
            'GET',
            _uri('/_matrix/client/v3/room_keys/keys')
                .replace(queryParameters: {'version': backupVersion!}))
        as Map<String, dynamic>;
    final rooms = (data['rooms'] as Map?) ?? {};
    var total = 0;
    for (final room in rooms.values) {
      total += (((room as Map)['sessions'] as Map?) ?? {}).length;
    }
    var done = 0, imported = 0, failed = 0;
    for (final roomEntry in rooms.entries) {
      final roomId = roomEntry.key as String;
      final sessions = ((roomEntry.value as Map)['sessions'] as Map?) ?? {};
      for (final sessionEntry in sessions.entries) {
        done++;
        onProgress?.call(done, total);
        try {
          final sessionData =
              ((sessionEntry.value as Map)['session_data'] as Map)
                  .cast<String, dynamic>();
          final plaintext = decryption.decrypt(vod.PkMessage.fromBase64(
            ciphertext: sessionData['ciphertext'] as String,
            mac: sessionData['mac'] as String,
            ephemeralKey: sessionData['ephemeral'] as String,
          ));
          final parsed = BackupSessionData.tryParse(
              jsonDecode(plaintext) as Map<String, dynamic>);
          if (parsed == null) {
            failed++;
            continue;
          }
          final ok = _importRoomKey(
            {
              'algorithm': megolmAlgorithm,
              'room_id': roomId,
              'session_id': sessionEntry.key,
              'session_key': parsed.sessionKey,
            },
            senderKey: parsed.senderKey,
            senderClaimedEd25519: parsed.senderClaimedEd25519,
            forwardingChain: parsed.forwardingChain,
            exported: true,
            fromBackup: true,
          );
          if (ok || _inbound.containsKey(sessionEntry.key)) {
            imported++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
    }
    await _save();
    statusNote =
        'Key backup restored: $imported sessions imported, $failed failed.';
    _onChanged();
    return (imported, failed);
  }

  Future<void> _backupSession(String sessionId) async {
    final meta = _inbound[sessionId];
    if (meta == null || meta.backedUp || meta.roomId.isEmpty) return;
    if (backupVersion == null) await refreshBackupInfo();
    if (backupVersion == null || backupPublicKey == null) return;
    if (!hasBackupKey || !backupKeyMatches) return;
    final encryption = vod.PkEncryption.fromPublicKey(
        vod.Curve25519PublicKey.fromBase64(backupPublicKey!));
    final plaintext = jsonEncode(BackupSessionData(
      sessionKey: meta.exportedKey,
      senderKey: meta.senderKey,
      senderClaimedEd25519: meta.senderClaimedEd25519,
      forwardingChain: meta.forwardingChain,
    ).toJson());
    final message = encryption.encrypt(plaintext);
    final (ciphertext, mac, ephemeral) = message.toBase64();
    await _request(
      'PUT',
      _uri('/_matrix/client/v3/room_keys/keys/'
              '${Uri.encodeComponent(meta.roomId)}/'
              '${Uri.encodeComponent(sessionId)}')
          .replace(queryParameters: {'version': backupVersion!}),
      json: {
        'first_message_index': meta.session.firstKnownIndex,
        'forwarded_count': meta.forwardingChain.length,
        'is_verified': false,
        'session_data': {
          'ephemeral': ephemeral,
          'ciphertext': ciphertext,
          'mac': mac,
        },
      },
    );
    meta.backedUp = true;
    _queueSave();
  }

  /// Upload every held session that is not in the backup yet.
  Future<int> backupAllSessions() async {
    var uploaded = 0;
    for (final sessionId in _inbound.keys.toList()) {
      if (_inbound[sessionId]?.backedUp == true) continue;
      try {
        await _backupSession(sessionId);
        if (_inbound[sessionId]?.backedUp == true) uploaded++;
      } catch (_) {}
    }
    return uploaded;
  }

  // --- secret storage unlock ---------------------------------------------------

  /// Unlock SSSS with a recovery key or passphrase, import the
  /// secrets, sign this device, and restore the key backup.
  /// Returns a human summary. Wrong input throws and changes
  /// nothing; unencrypted rooms are never blocked by this.
  Future<String> unlockSecretStorage(String input,
      {void Function(int done, int total)? onProgress}) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) {
      throw Exception('Enter your recovery key or passphrase');
    }
    final defaultKey = await _accountData('m.secret_storage.default_key');
    var keyId = defaultKey?['key'] as String?;
    Map<String, dynamic>? keyDesc;
    if (keyId != null) {
      keyDesc = await _accountData('m.secret_storage.key.$keyId');
    }
    if (keyDesc == null) {
      throw Exception('no secret storage key found in account data '
          '(set up secure backup in another client first)');
    }
    if (keyDesc['algorithm'] != ssssAlgorithm) {
      throw Exception(
          'unsupported secret storage algorithm ${keyDesc['algorithm']}');
    }

    Uint8List? storageKey = decodeRecoveryKey(trimmed);
    var viaPassphrase = false;
    if (storageKey == null) {
      final passphraseInfo =
          (keyDesc['passphrase'] as Map?)?.cast<String, dynamic>();
      if (passphraseInfo == null) {
        throw Exception('that is not a valid recovery key, and this secret '
            'storage has no passphrase');
      }
      storageKey = storageKeyFromPassphrase(trimmed, passphraseInfo);
      viaPassphrase = true;
    }
    final checkIv = keyDesc['iv'] as String?;
    final checkMac = keyDesc['mac'] as String?;
    if (checkIv != null && checkMac != null) {
      if (!ssssKeyCheck(storageKey, checkIv, checkMac)) {
        throw Exception(viaPassphrase
            ? 'wrong passphrase'
            : 'recovery key does not match this account');
      }
    }

    final found = <String>[];
    for (final name in secretNames) {
      final data = await _accountData(name);
      final encrypted = ((data?['encrypted'] as Map?)?[keyId] as Map?)
          ?.cast<String, dynamic>();
      if (encrypted == null) continue;
      final secret = ssssDecrypt(
        storageKey,
        name,
        iv: encrypted['iv'] as String,
        ciphertext: encrypted['ciphertext'] as String,
        mac: encrypted['mac'] as String,
      );
      _secrets[name] = secret.trim();
      found.add(name);
    }
    if (found.isEmpty) {
      throw Exception('key accepted but no secrets are stored under it');
    }
    await _save();
    final parts = <String>[
      'Unlocked secret storage (${found.length} secrets).',
    ];
    if (hasCrossSigningSecrets) {
      try {
        if (await signOwnDeviceIfPossible()) {
          parts.add('This device is now verified (cross-signed).');
        }
      } catch (e) {
        parts.add('Cross-signing this device failed: $e');
      }
    }
    if (hasBackupKey) {
      try {
        final (imported, failed) = await restoreBackup(onProgress: onProgress);
        parts.add('Restored $imported backed-up room keys ($failed failed).');
      } catch (e) {
        parts.add('Key backup restore failed: $e');
      }
    }
    statusNote = parts.join(' ');
    _onChanged();
    return statusNote!;
  }

  // --- SAS verification ------------------------------------------------------

  static const _sasStartFields = {
    'method': 'm.sas.v1',
    'key_agreement_protocols': ['curve25519-hkdf-sha256'],
    'hashes': ['sha256'],
    'message_authentication_codes': [
      'hkdf-hmac-sha256.v2',
      'hkdf-hmac-sha256',
    ],
    'short_authentication_string': ['emoji', 'decimal'],
  };

  Future<void> startVerification(String peerDeviceId) async {
    if (!ready) throw Exception(error ?? 'encryption not ready');
    final txn = _txn();
    verification = SasVerification(
      transactionId: txn,
      peerUserId: userId,
      peerDeviceId: peerDeviceId,
      initiatedByMe: true,
      state: VerificationState.waitingReady,
    );
    _sas = null;
    _establishedSas = null;
    _sasConfirmedByMe = false;
    _sasMacVerified = false;
    await sendToDevice('m.key.verification.request', userId, peerDeviceId, {
      'from_device': deviceId,
      'methods': ['m.sas.v1'],
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'transaction_id': txn,
    });
    _onChanged();
  }

  /// User accepted an incoming request: send ready, wait for start.
  Future<void> acceptVerificationRequest() async {
    final v = verification;
    if (v == null || v.state != VerificationState.requested) return;
    v.state = VerificationState.waitingStart;
    await sendToDevice(
        'm.key.verification.ready', v.peerUserId, v.peerDeviceId, {
      'from_device': deviceId,
      'methods': ['m.sas.v1'],
      'transaction_id': v.transactionId,
    });
    _onChanged();
  }

  Future<void> cancelVerification([String code = 'm.user']) async {
    final v = verification;
    if (v == null) return;
    v.state = VerificationState.cancelled;
    try {
      await sendToDevice(
          'm.key.verification.cancel', v.peerUserId, v.peerDeviceId, {
        'code': code,
        'reason': code == 'm.mismatched_sas'
            ? 'Short authentication string mismatch'
            : 'Cancelled by user',
        'transaction_id': v.transactionId,
      });
    } catch (_) {}
    _onChanged();
  }

  /// User compared the SAS: match sends our MAC; mismatch cancels.
  Future<void> confirmSas(bool matches) async {
    final v = verification;
    if (v == null || v.state != VerificationState.sasShown) return;
    if (!matches) {
      await cancelVerification('m.mismatched_sas');
      return;
    }
    _sasConfirmedByMe = true;
    v.state = VerificationState.waitingMac;
    await _sendMac();
    await _maybeFinishVerification();
    _onChanged();
  }

  Map<String, String> _macKeysToSend() => {
        deviceId: fingerprint!,
        if (masterKey != null) masterKey!: masterKey!,
      };

  String _macInfo(String senderUser, String senderDevice, String recipientUser,
          String recipientDevice, String keyId) =>
      'MATRIX_KEY_VERIFICATION_MAC$senderUser$senderDevice'
      '$recipientUser$recipientDevice${verification!.transactionId}$keyId';

  String _calculateMac(String input, String info) {
    final sas = _establishedSas!;
    final mac = _sasMacMethod == 'hkdf-hmac-sha256'
        ? sas.calculateMacDeprecated(input, info)
        : sas.calculateMac(input, info);
    return mac.replaceAll('=', '');
  }

  Future<void> _sendMac() async {
    final v = verification!;
    final keys = _macKeysToSend();
    final macs = <String, String>{
      for (final e in keys.entries)
        e.key: _calculateMac(e.value,
            _macInfo(userId, deviceId, v.peerUserId, v.peerDeviceId, e.key)),
    };
    macs['keys'] = _calculateMac(
      keys.keys.join(','),
      _macInfo(userId, deviceId, v.peerUserId, v.peerDeviceId, 'KEY_IDS'),
    );
    await sendToDevice('m.key.verification.mac', v.peerUserId, v.peerDeviceId, {
      'mac': macs,
      'keys': keys.keys.join(','),
      'transaction_id': v.transactionId,
    });
  }

  Future<void> _maybeFinishVerification() async {
    final v = verification;
    if (v == null || !_sasConfirmedByMe || !_sasMacVerified) return;
    v.state = VerificationState.done;
    _verifiedDevices.add('${v.peerUserId}|${v.peerDeviceId}');
    _queueSave();
    try {
      await sendToDevice(
          'm.key.verification.done', v.peerUserId, v.peerDeviceId, {
        'transaction_id': v.transactionId,
      });
    } catch (_) {}
    statusNote =
        'Verified device ${v.peerDeviceId}. Requesting secrets and keys.';
    unawaited(_signPeerDevice(v.peerUserId, v.peerDeviceId).catchError((_) {}));
    unawaited(requestSecretsFromOwnDevices().catchError((_) {}));
    _onChanged();
  }

  Future<void> _handleVerification(
      String sender, String type, Map<String, dynamic> content) async {
    final txn = content['transaction_id'] as String?;
    if (txn == null) return;
    final v = verification;
    switch (type) {
      case 'm.key.verification.request':
        if (v != null &&
            v.state != VerificationState.done &&
            v.state != VerificationState.cancelled) {
          return; // one at a time
        }
        final methods =
            ((content['methods'] as List?) ?? []).whereType<String>().toList();
        if (!methods.contains('m.sas.v1')) return;
        verification = SasVerification(
          transactionId: txn,
          peerUserId: sender,
          peerDeviceId: content['from_device'] as String? ?? '',
          initiatedByMe: false,
          state: VerificationState.requested,
        );
        _sas = null;
        _establishedSas = null;
        _sasConfirmedByMe = false;
        _sasMacVerified = false;
        _onChanged();
      case 'm.key.verification.ready':
        if (v == null || v.transactionId != txn || !v.initiatedByMe) return;
        v.peerDeviceId = content['from_device'] as String? ?? v.peerDeviceId;
        _sas = vod.Sas();
        _sasStartContent = {
          'from_device': deviceId,
          ..._sasStartFields,
          'transaction_id': txn,
        };
        v.state = VerificationState.waitingAccept;
        await sendToDevice('m.key.verification.start', v.peerUserId,
            v.peerDeviceId, _sasStartContent!);
        _onChanged();
      case 'm.key.verification.start':
        if (content['method'] != 'm.sas.v1') return;
        if (v == null || v.transactionId != txn) {
          // Legacy start without a request: treat as incoming.
          verification = SasVerification(
            transactionId: txn,
            peerUserId: sender,
            peerDeviceId: content['from_device'] as String? ?? '',
            initiatedByMe: false,
            state: VerificationState.waitingKey,
          );
          _sasConfirmedByMe = false;
          _sasMacVerified = false;
        }
        final current = verification!;
        if (current.initiatedByMe) return; // we are the starter
        current.peerDeviceId =
            content['from_device'] as String? ?? current.peerDeviceId;
        final macMethods =
            ((content['message_authentication_codes'] as List?) ?? [])
                .whereType<String>()
                .toList();
        _sasMacMethod = macMethods.contains('hkdf-hmac-sha256.v2')
            ? 'hkdf-hmac-sha256.v2'
            : 'hkdf-hmac-sha256';
        _sas = vod.Sas();
        _sasStartContent = content;
        // Capture now: handling the peer's key (below) disposes _sas.
        final ourSasKey = _sas!.publicKey;
        final commitment = b64Encode(hashes.sha256
            .convert(utf8.encode(ourSasKey + canonicalJson(content)))
            .bytes);
        current.state = VerificationState.waitingKey;
        await sendToDevice('m.key.verification.accept', current.peerUserId,
            current.peerDeviceId, {
          'key_agreement_protocol': 'curve25519-hkdf-sha256',
          'hash': 'sha256',
          'message_authentication_code': _sasMacMethod,
          'short_authentication_string': ['emoji', 'decimal'],
          'commitment': commitment,
          'transaction_id': txn,
        });
        await sendToDevice('m.key.verification.key', current.peerUserId,
            current.peerDeviceId, {
          'key': ourSasKey,
          'transaction_id': txn,
        });
        _onChanged();
      case 'm.key.verification.accept':
        if (v == null || v.transactionId != txn || !v.initiatedByMe) return;
        _sasMacMethod =
            content['message_authentication_code'] as String? ?? _sasMacMethod;
        _sasCommitment = content['commitment'] as String?;
        v.state = VerificationState.waitingKey;
        await sendToDevice(
            'm.key.verification.key', v.peerUserId, v.peerDeviceId, {
          'key': _sas!.publicKey,
          'transaction_id': txn,
        });
        _onChanged();
      case 'm.key.verification.key':
        if (v == null || v.transactionId != txn || _sas == null) return;
        final theirKey = content['key'] as String?;
        if (theirKey == null) return;
        if (v.initiatedByMe && _sasCommitment != null) {
          final expected = b64Encode(hashes.sha256
              .convert(
                  utf8.encode(theirKey + canonicalJson(_sasStartContent ?? {})))
              .bytes);
          if (expected.replaceAll('=', '') !=
              _sasCommitment!.replaceAll('=', '')) {
            v.error = 'commitment mismatch';
            await cancelVerification('m.mismatched_commitment');
            return;
          }
        }
        final ourKey = _sas!.publicKey;
        _establishedSas = _sas!.establishSasSecret(theirKey);
        _sas = null;
        final starter = v.initiatedByMe
            ? '$userId|$deviceId|$ourKey'
            : '${v.peerUserId}|${v.peerDeviceId}|$theirKey';
        final accepter = v.initiatedByMe
            ? '${v.peerUserId}|${v.peerDeviceId}|$theirKey'
            : '$userId|$deviceId|$ourKey';
        final info = 'MATRIX_KEY_VERIFICATION_SAS|$starter|$accepter|$txn';
        final bytes = _establishedSas!.generateBytes(info, 6);
        v.emojis = sasEmojisFromBytes(bytes);
        v.decimals = sasDecimalsFromBytes(bytes);
        v.state = VerificationState.sasShown;
        _onChanged();
      case 'm.key.verification.mac':
        if (v == null || v.transactionId != txn || _establishedSas == null) {
          return;
        }
        final macs = ((content['mac'] as Map?) ?? {}).cast<String, dynamic>();
        final keyIds = (content['keys'] as String? ?? '')
            .split(',')
            .where((k) => k.isNotEmpty)
            .toList();
        // Expected values: peer device fingerprint, and the master
        // key when the peer MACs it too.
        await queryKeys({
          v.peerUserId: [v.peerDeviceId]
        });
        final peerKeys = _deviceKeysCache['${v.peerUserId}|${v.peerDeviceId}'];
        final peerEd = ((peerKeys?['keys']
            as Map?)?['ed25519:${v.peerDeviceId}']) as String?;
        final expectedValues = <String, String>{
          if (peerEd != null) v.peerDeviceId: peerEd,
          if (masterKey != null) masterKey!: masterKey!,
        };
        var ok = peerEd != null && keyIds.contains(v.peerDeviceId);
        try {
          final keysMac = macs['keys'] as String?;
          if (keysMac == null) {
            ok = false;
          } else {
            _verifyMac(
              keyIds.join(','),
              _macInfo(
                  v.peerUserId, v.peerDeviceId, userId, deviceId, 'KEY_IDS'),
              keysMac,
            );
          }
          for (final keyId in keyIds) {
            final value = expectedValues[keyId];
            final mac = macs[keyId] as String?;
            if (value == null || mac == null) {
              if (keyId == v.peerDeviceId) ok = false;
              continue;
            }
            _verifyMac(
              value,
              _macInfo(v.peerUserId, v.peerDeviceId, userId, deviceId, keyId),
              mac,
            );
          }
        } catch (_) {
          ok = false;
        }
        if (!ok) {
          v.error = 'MAC verification failed';
          await cancelVerification('m.key_mismatch');
          return;
        }
        _sasMacVerified = true;
        await _maybeFinishVerification();
        _onChanged();
      case 'm.key.verification.done':
        if (v == null || v.transactionId != txn) return;
        if (v.state != VerificationState.done) {
          v.state = VerificationState.done;
          _verifiedDevices.add('${v.peerUserId}|${v.peerDeviceId}');
          _queueSave();
        }
        _onChanged();
      case 'm.key.verification.cancel':
        if (v == null || v.transactionId != txn) return;
        v.state = VerificationState.cancelled;
        v.error =
            '${content['code'] ?? 'cancelled'}: ${content['reason'] ?? ''}';
        _onChanged();
    }
  }

  void _verifyMac(String input, String info, String mac) {
    final sas = _establishedSas!;
    if (_sasMacMethod == 'hkdf-hmac-sha256') {
      // Deprecated method has no verify in the bindings; compare.
      final expected = sas.calculateMacDeprecated(input, info);
      if (expected.replaceAll('=', '') != mac.replaceAll('=', '')) {
        throw Exception('MAC mismatch');
      }
    } else {
      sas.verifyMac(input, info, mac);
    }
  }
}
