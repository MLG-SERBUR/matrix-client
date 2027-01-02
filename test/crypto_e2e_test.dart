import 'dart:convert';
import 'dart:typed_data';

import 'package:eleflant/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

// End-to-end crypto plumbing against a fake homeserver, with three
// devices of one user. Skipped when the native vodozemac library
// cannot load (CI test job); run locally with the Linux prebuilt
// libvodozemac_bindings_dart.so beside pubspec.yaml to exercise it.

const userId = '@me:example.org';
const roomId = '!room:example.org';

class FakeServer {
  final deviceKeys = <String, Map<String, dynamic>>{};
  final oneTimeKeys = <String, Map<String, dynamic>>{};
  final engines = <String, CryptoEngine>{};
  final accountData = <String, Map<String, dynamic>>{};
  final backupSessions = <String, Map<String, dynamic>>{}; // sessionId -> data
  String? masterKey;
  String? selfSigningKey;
  String? backupPublicKey;

  CryptoEngine makeEngine(String deviceId) {
    late CryptoEngine engine;
    engine = CryptoEngine(
      store: MemoryCryptoStore(),
      request: (method, uri, {json}) =>
          handle(deviceId, method, uri, json as Map<String, dynamic>?),
      accountData: (type) async => accountData[type],
      onChanged: () {},
    );
    engines[deviceId] = engine;
    return engine;
  }

  Future<dynamic> handle(String fromDevice, String method, Uri uri,
      Map<String, dynamic>? json) async {
    final path = uri.path;
    if (path.endsWith('/keys/upload')) {
      if (json?['device_keys'] is Map) {
        deviceKeys[fromDevice] =
            (json!['device_keys'] as Map).cast<String, dynamic>();
      }
      final otks = oneTimeKeys.putIfAbsent(fromDevice, () => {});
      otks.addAll(
          ((json?['one_time_keys'] as Map?) ?? {}).cast<String, dynamic>());
      return {
        'one_time_key_counts': {'signed_curve25519': otks.length},
      };
    }
    if (path.endsWith('/keys/query')) {
      final wanted = ((json?['device_keys'] as Map?)?[userId] as List?) ?? [];
      return {
        'device_keys': {
          userId: {
            for (final e in deviceKeys.entries)
              if (wanted.isEmpty || wanted.contains(e.key)) e.key: e.value,
          },
        },
        if (masterKey != null)
          'master_keys': {
            userId: {
              'user_id': userId,
              'usage': ['master'],
              'keys': {'ed25519:$masterKey': masterKey},
            },
          },
        if (selfSigningKey != null)
          'self_signing_keys': {
            userId: {
              'user_id': userId,
              'usage': ['self_signing'],
              'keys': {'ed25519:$selfSigningKey': selfSigningKey},
            },
          },
      };
    }
    if (path.endsWith('/keys/claim')) {
      final wanted = ((json?['one_time_keys'] as Map?)?[userId] as Map?) ?? {};
      final claimed = <String, dynamic>{};
      for (final deviceId in wanted.keys) {
        final otks = oneTimeKeys[deviceId] ?? {};
        if (otks.isNotEmpty) {
          final keyId = otks.keys.first;
          claimed[deviceId] = {keyId: otks.remove(keyId)};
        }
      }
      return {
        'one_time_keys': {userId: claimed},
        'failures': {},
      };
    }
    if (path.endsWith('/keys/signatures/upload')) {
      final uploads = ((json?[userId] as Map?) ?? {}).cast<String, dynamic>();
      for (final e in uploads.entries) {
        if (deviceKeys.containsKey(e.key)) {
          deviceKeys[e.key] = (e.value as Map).cast<String, dynamic>();
        }
      }
      return {'failures': {}};
    }
    if (path.contains('/sendToDevice/')) {
      final type =
          Uri.decodeComponent(path.split('/sendToDevice/')[1].split('/')[0]);
      final messages = ((json?['messages'] as Map?)?[userId] as Map?) ?? {};
      for (final e in messages.entries) {
        final target = engines[e.key];
        if (target != null) {
          await target.handleToDeviceEvent(
              userId, type, (e.value as Map).cast<String, dynamic>());
        }
      }
      return {};
    }
    if (path.endsWith('/devices')) {
      return {
        'devices': [
          for (final id in engines.keys)
            {'device_id': id, 'display_name': 'Device $id'},
        ],
      };
    }
    if (path.endsWith('/room_keys/version')) {
      if (backupPublicKey == null) throw Exception('HTTP 404: M_NOT_FOUND');
      return {
        'version': '1',
        'algorithm': backupAlgorithm,
        'auth_data': {'public_key': backupPublicKey},
      };
    }
    if (path.endsWith('/room_keys/keys') && method == 'GET') {
      return {
        'rooms': {
          roomId: {'sessions': backupSessions},
        },
      };
    }
    if (path.contains('/room_keys/keys/') && method == 'PUT') {
      final sessionId = Uri.decodeComponent(path.split('/').last);
      backupSessions[sessionId] = json!;
      return {'count': backupSessions.length, 'etag': 'etag'};
    }
    throw Exception('fake server: unhandled $method $path');
  }
}

Future<void> waitFor(bool Function() condition, String what) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('timed out waiting for $what');
}

void main() {
  test('three devices: keys, withheld, SAS, forwarding, SSSS, backup',
      () async {
    final server = FakeServer();

    // Cross-signing + backup secrets, stored in SSSS.
    // (Created after native init below; placeholders replaced then.)

    final a = server.makeEngine('ADEV');
    final b = server.makeEngine('BDEV');
    final c = server.makeEngine('CDEV');
    for (final (engine, id) in [(a, 'ADEV'), (b, 'BDEV'), (c, 'CDEV')]) {
      await engine.init(
          baseUrl: 'https://example.org', userId: userId, deviceId: id);
    }
    if (!a.ready) {
      markTestSkipped('native vodozemac not loadable here: ${a.error}');
      return;
    }
    await waitFor(() => server.deviceKeys.length == 3, 'device key upload');
    await waitFor(
        () => server.oneTimeKeys.values.every((otks) => otks.length >= 50),
        'one-time key upload');
    expect(a.fingerprint, isNot(b.fingerprint));

    // SSSS setup now that vodozemac is initialized.
    final master = vod.PkSigning();
    final selfSigning = vod.PkSigning();
    final backup = vod.PkDecryption();
    server.masterKey = master.publicKey.toBase64().replaceAll('=', '');
    server.selfSigningKey =
        selfSigning.publicKey.toBase64().replaceAll('=', '');
    server.backupPublicKey = backup.publicKey.replaceAll('=', '');
    final storageKey =
        Uint8List.fromList(List.generate(32, (i) => i * 5 % 256));
    final check = ssssEncrypt(storageKey, '', '\x00' * 32,
        iv: List.generate(16, (i) => i));
    server.accountData['m.secret_storage.default_key'] = {'key': 'key1'};
    server.accountData['m.secret_storage.key.key1'] = {
      'algorithm': ssssAlgorithm,
      'iv': check['iv'],
      'mac': check['mac'],
    };
    final secrets = {
      'm.megolm_backup.v1': b64Encode(backup.privateKey),
      'm.cross_signing.master': master.secretKey,
      'm.cross_signing.self_signing': selfSigning.secretKey,
    };
    for (final e in secrets.entries) {
      server.accountData[e.key] = {
        'encrypted': {
          'key1': ssssEncrypt(storageKey, e.key, e.value,
              iv: List.generate(16, (i) => i + e.key.length)),
        },
      };
    }

    // A unlocks SSSS: cross-signs itself, holds backup key.
    final summary = await a.unlockSecretStorage(encodeRecoveryKey(storageKey));
    expect(summary, contains('Unlocked secret storage'));
    expect(a.ownDeviceCrossSigned, isTrue);
    expect(a.hasBackupKey, isTrue);
    expect(a.backupKeyMatches, isTrue);

    // C creates a Megolm session, shares the room key with A only.
    final group = vod.GroupSession();
    // Share the session key as created (index 0), before encrypting.
    final sharedSessionKey = group.sessionKey;
    final eventContent = {
      'algorithm': megolmAlgorithm,
      'session_id': group.sessionId,
      'sender_key': c.curve25519Key,
      'ciphertext': group.encrypt(jsonEncode({
        'type': 'm.room.message',
        'content': {'msgtype': 'm.text', 'body': 'secret hello'},
        'room_id': roomId,
      })),
    };
    await c.sendOlmToDevice(userId, 'ADEV', 'm.room_key', {
      'algorithm': megolmAlgorithm,
      'room_id': roomId,
      'session_id': group.sessionId,
      'session_key': sharedSessionKey,
    });
    expect(a.hasSession(group.sessionId), isTrue);
    expect(a.decryptRoomEvent(roomId, eventContent).content['body'],
        'secret hello');
    // A auto-backed the session up.
    await waitFor(() => server.backupSessions.containsKey(group.sessionId),
        'backup upload');

    // B does not have the key; requesting gets it withheld
    // (B is not verified yet).
    expect(b.hasSession(group.sessionId), isFalse);
    await b.requestKeys(roomId, group.sessionId, c.curve25519Key, force: true);
    expect(b.withheldReason(group.sessionId), contains('m.unverified'));
    expect(
        () => b.decryptRoomEvent(roomId, eventContent),
        throwsA(isA<CryptoDecryptException>()
            .having((e) => e.reason, 'reason', contains('withheld'))));

    // SAS verification B <-> A.
    await b.startVerification('ADEV');
    expect(a.verification?.state, VerificationState.requested);
    await a.acceptVerificationRequest();
    await waitFor(
        () =>
            a.verification?.state == VerificationState.sasShown &&
            b.verification?.state == VerificationState.sasShown,
        'SAS shown on both');
    expect(a.verification!.emojis, b.verification!.emojis);
    expect(a.verification!.decimals, b.verification!.decimals);
    await a.confirmSas(true);
    await b.confirmSas(true);
    await waitFor(
        () =>
            a.verification?.state == VerificationState.done &&
            b.verification?.state == VerificationState.done,
        'verification done');
    expect(a.isDeviceVerified(userId, 'BDEV'), isTrue);

    // Now A forwards the key to verified B.
    await b.requestKeys(roomId, group.sessionId, c.curve25519Key, force: true);
    expect(b.hasSession(group.sessionId), isTrue);
    expect(b.decryptRoomEvent(roomId, eventContent).content['body'],
        'secret hello');

    // Secret sharing: verified B receives SSSS secrets from A,
    // cross-signs itself and restores the backup.
    await b.requestSecretsFromOwnDevices();
    await waitFor(
        () => b.hasBackupKey && b.hasCrossSigningSecrets, 'secret sharing');
    await waitFor(() => b.ownDeviceCrossSigned, 'B cross-signed');
    final (imported, failed) = await b.restoreBackup();
    expect(failed, 0);
    expect(imported, greaterThanOrEqualTo(1));
  });
}
