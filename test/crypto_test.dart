import 'dart:convert';
import 'dart:typed_data';

import 'package:eleflant/crypto.dart';
import 'package:eleflant/matrix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as flutter_vod;
import 'package:vodozemac/vodozemac.dart' as vod;

void main() {
  group('canonical JSON', () {
    test('sorts keys, no whitespace, nested', () {
      expect(
        canonicalJson({
          'b': 1,
          'a': {
            'd': [true, null, 'x'],
            'c': 2,
          },
        }),
        '{"a":{"c":2,"d":[true,null,"x"]},"b":1}',
      );
    });
    test('integral doubles become integers, fractions rejected', () {
      expect(canonicalJson({'n': 3.0}), '{"n":3}');
      expect(() => canonicalJson({'n': 3.5}), throwsArgumentError);
    });
    test('unsignedCopy drops signatures and unsigned', () {
      expect(
        unsignedCopy({
          'a': 1,
          'signatures': {},
          'unsigned': {},
        }),
        {'a': 1},
      );
    });
  });

  group('key upload payloads (mock signer)', () {
    test('device keys signed over canonical JSON without signatures', () {
      String? signed;
      final obj = buildDeviceKeys(
        userId: '@me:example.org',
        deviceId: 'DEV1',
        curve25519Key: 'curvekey',
        ed25519Key: 'edkey',
        sign: (canonical) {
          signed = canonical;
          return 'fakesig';
        },
      );
      expect(obj['algorithms'], [olmAlgorithm, megolmAlgorithm]);
      expect(obj['keys'], {
        'curve25519:DEV1': 'curvekey',
        'ed25519:DEV1': 'edkey',
      });
      expect(obj['signatures'], {
        '@me:example.org': {'ed25519:DEV1': 'fakesig'},
      });
      expect(signed, canonicalJson(unsignedCopy(obj)));
      expect(signed, isNot(contains('signatures')));
    });
    test('one-time keys signed over {key} only', () {
      final signedPayloads = <String>[];
      final obj = buildSignedKeys(
        userId: '@me:example.org',
        deviceId: 'DEV1',
        keysById: {'AAAA': 'keyone', 'BBBB': 'keytwo'},
        sign: (canonical) {
          signedPayloads.add(canonical);
          return 'sig';
        },
      );
      expect(obj.keys, ['signed_curve25519:AAAA', 'signed_curve25519:BBBB']);
      expect(signedPayloads, ['{"key":"keyone"}', '{"key":"keytwo"}']);
    });
  });

  group('secret storage', () {
    final storageKey = Uint8List.fromList(List.generate(32, (i) => i));
    test('encrypt/decrypt round-trip, wrong key and wrong name fail', () {
      final item = ssssEncrypt(
          storageKey, 'm.megolm_backup.v1', 'backup-secret-value',
          iv: List.generate(16, (i) => i * 7 % 256));
      expect(
        ssssDecrypt(storageKey, 'm.megolm_backup.v1',
            iv: item['iv']!,
            ciphertext: item['ciphertext']!,
            mac: item['mac']!),
        'backup-secret-value',
      );
      final wrongKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
      expect(
        () => ssssDecrypt(wrongKey, 'm.megolm_backup.v1',
            iv: item['iv']!,
            ciphertext: item['ciphertext']!,
            mac: item['mac']!),
        throwsA(isA<SsssException>()),
      );
      expect(
        () => ssssDecrypt(storageKey, 'm.cross_signing.master',
            iv: item['iv']!,
            ciphertext: item['ciphertext']!,
            mac: item['mac']!),
        throwsA(isA<SsssException>()),
      );
    });
    test('key check accepts right key, rejects wrong', () {
      // Key description check: encryption of 32 zero bytes, info ''.
      final item = ssssEncrypt(storageKey, '', '\x00' * 32,
          iv: List.generate(16, (i) => 255 - i));
      expect(ssssKeyCheck(storageKey, item['iv']!, item['mac']!), isTrue);
      final wrongKey = Uint8List.fromList(List.generate(32, (i) => 9));
      expect(ssssKeyCheck(wrongKey, item['iv']!, item['mac']!), isFalse);
    });
    test('recovery key base58 round-trip and parity', () {
      final encoded = encodeRecoveryKey(storageKey);
      expect(decodeRecoveryKey(encoded), storageKey);
      expect(decodeRecoveryKey(encoded.replaceAll('', ' ')), storageKey);
      expect(decodeRecoveryKey('not a recovery key!!'), isNull);
      expect(decodeRecoveryKey('correct horse battery staple'), isNull);
    });
    test('passphrase derivation is deterministic 32 bytes', () {
      final info = {
        'algorithm': 'm.pbkdf2',
        'salt': 'somesalt',
        'iterations': 1000,
        'bits': 256,
      };
      final a = storageKeyFromPassphrase('hunter2', info);
      final b = storageKeyFromPassphrase('hunter2', info);
      final c = storageKeyFromPassphrase('hunter3', info);
      expect(a.length, 32);
      expect(a, b);
      expect(a, isNot(c));
    });
  });

  group('encrypted media', () {
    test('AES-CTR + hash round-trip, tamper detected', () {
      final key = List.generate(32, (i) => i * 3 % 256);
      final iv = List.generate(16, (i) => i);
      final plain = utf8.encode('hello encrypted world, hello!');
      final built =
          encryptMediaForTest(plain, key, iv, 'mxc://example.org/abc');
      expect(decryptEncryptedMedia(built.ciphertext, built.fileInfo), plain);
      final tampered = Uint8List.fromList(built.ciphertext)..[0] ^= 1;
      expect(() => decryptEncryptedMedia(tampered, built.fileInfo),
          throwsFormatException);
    });
    test('counter carries within low 64 bits only', () {
      // IV low half all 0xff: second block counter wraps to zero in
      // the low half, top half unchanged (WebCrypto length 64).
      final key = List.filled(32, 0);
      final iv = [...List.filled(8, 0xaa), ...List.filled(8, 0xff)];
      final data = List.filled(48, 0);
      final encrypted = aesCtr64(key, iv, data);
      expect(aesCtr64(key, iv, encrypted), data);
      // Block 2 keystream equals AES(key, aa..aa 00..00): encrypting
      // zeros with that IV gives the same second block.
      final iv2 = [...List.filled(8, 0xaa), ...List.filled(8, 0)];
      final block2 = aesCtr64(key, iv2, List.filled(16, 0));
      expect(encrypted.sublist(16, 32), block2);
    });
  });

  group('backup session data', () {
    test('parses and rejects wrong algorithm / missing key', () {
      final parsed = BackupSessionData.tryParse({
        'algorithm': megolmAlgorithm,
        'session_key': 'exportedkey',
        'sender_key': 'sendercurve',
        'sender_claimed_keys': {'ed25519': 'sendered'},
        'forwarding_curve25519_key_chain': ['a', 'b'],
      });
      expect(parsed?.sessionKey, 'exportedkey');
      expect(parsed?.senderClaimedEd25519, 'sendered');
      expect(parsed?.forwardingChain, ['a', 'b']);
      expect(
          BackupSessionData.tryParse(
              {'algorithm': 'm.other', 'session_key': 'x'}),
          isNull);
      expect(
          BackupSessionData.tryParse({'algorithm': megolmAlgorithm}), isNull);
    });
  });

  group('SAS representations', () {
    test('zero bytes give first emoji and 1000s', () {
      final emojis = sasEmojisFromBytes(List.filled(6, 0));
      expect(emojis.length, 7);
      expect(emojis.every((e) => e.$2 == 'Dog'), isTrue);
      expect(sasDecimalsFromBytes(List.filled(6, 0)), [1000, 1000, 1000]);
    });
    test('table has 64 entries', () {
      expect(sasEmoji.length, 64);
    });
  });

  group('to-device dispatch (no native lib needed)', () {
    late List<(String, Uri)> requests;
    late CryptoEngine engine;
    setUp(() {
      requests = [];
      engine = CryptoEngine(
        store: MemoryCryptoStore(),
        request: (method, uri, {json}) async {
          requests.add((method, uri));
          return <String, dynamic>{};
        },
        accountData: (_) async => null,
        onChanged: () {},
      );
      engine.userId = '@me:example.org';
      engine.deviceId = 'DEV1';
      engine.baseUrl = 'https://example.org';
    });

    test('withheld reason recorded', () async {
      await engine
          .handleToDeviceEvent('@them:example.org', 'm.room_key.withheld', {
        'session_id': 'sess1',
        'code': 'm.unverified',
        'reason': 'device not verified',
      });
      expect(engine.withheldReason('sess1'), contains('m.unverified'));
    });

    test('room key request from another user is ignored', () async {
      await engine
          .handleToDeviceEvent('@them:example.org', 'm.room_key_request', {
        'action': 'request',
        'body': {'session_id': 'sess1', 'room_id': '!r:example.org'},
        'request_id': 'r1',
        'requesting_device_id': 'THEIRDEV',
      });
      expect(requests, isEmpty);
    });

    test('secret request from another user is ignored', () async {
      await engine
          .handleToDeviceEvent('@them:example.org', 'm.secret.request', {
        'action': 'request',
        'name': 'm.megolm_backup.v1',
        'request_id': 'r1',
        'requesting_device_id': 'THEIRDEV',
      });
      expect(requests, isEmpty);
    });

    test('plaintext room_key / secret.send are not trusted', () async {
      expect(
          await engine.handleToDeviceEvent('@me:example.org', 'm.room_key', {
            'algorithm': megolmAlgorithm,
            'room_id': '!r:example.org',
            'session_key': 'whatever',
          }),
          isFalse);
      expect(
          await engine.handleToDeviceEvent('@me:example.org', 'm.secret.send',
              {'request_id': 'r1', 'secret': 'x'}),
          isFalse);
      expect(engine.inboundSessionCount, 0);
      expect(engine.heldSecretNames, isEmpty);
    });

    test('incoming verification request waits for user', () async {
      await engine.handleToDeviceEvent(
          '@me:example.org', 'm.key.verification.request', {
        'from_device': 'OTHERDEV',
        'methods': ['m.sas.v1'],
        'timestamp': 1,
        'transaction_id': 'txn1',
      });
      expect(engine.verification?.state, VerificationState.requested);
      expect(engine.verification?.peerDeviceId, 'OTHERDEV');
      expect(engine.verification?.needsUser, isTrue);
    });
  });

  group('client integration', () {
    test('sync request enables to_device + e2ee extensions', () {
      final c = MatrixClient(cryptoStore: MemoryCryptoStore());
      final extensions = c.syncRequest()['extensions'] as Map<String, dynamic>;
      expect(extensions['to_device'], {'enabled': true});
      expect(extensions['e2ee'], {'enabled': true});
    });

    test('encrypted event shows honest placeholder, account data cached', () {
      final c = MatrixClient(cryptoStore: MemoryCryptoStore());
      c.applySync({
        'pos': 'p1',
        'rooms': {
          '!enc:example.org': {
            'name': 'Secret',
            'timeline': [
              {
                'event_id': r'$e1',
                'type': 'm.room.encrypted',
                'sender': '@them:example.org',
                'origin_server_ts': 1000,
                'content': {
                  'algorithm': megolmAlgorithm,
                  'session_id': 'sess1',
                  'sender_key': 'sendercurve',
                  'ciphertext': 'ciphertext',
                },
              },
            ],
          },
        },
        'extensions': {
          'account_data': {
            'global': [
              {
                'type': 'm.secret_storage.default_key',
                'content': {'key': 'keyid1'},
              },
            ],
          },
        },
      });
      final event = c.rooms['!enc:example.org']!.events.single;
      expect(event.wasEncrypted, isTrue);
      expect(event.encryptedSessionId, 'sess1');
      expect(event.previewText, contains('Encrypted message'));
      expect(event.decryptError, isNotNull);
      expect(c.globalAccountData['m.secret_storage.default_key'],
          {'key': 'keyid1'});
    });

    test('fetchEventMedia decrypts encrypted attachment', () async {
      final key = List.generate(32, (i) => 255 - i);
      final iv = List.generate(16, (i) => i * 11 % 256);
      final plain = utf8.encode('fake png bytes');
      final built =
          encryptMediaForTest(plain, key, iv, 'mxc://example.org/img1');
      final c = MatrixClient(
        cryptoStore: MemoryCryptoStore(),
        mediaRequest: (uri, {required auth}) async => built.ciphertext,
      );
      c.session = Session(
        baseUrl: 'https://example.org',
        accessToken: 'token',
        deviceId: 'DEV1',
        userId: '@me:example.org',
      );
      final event =
          MxEvent(r'$img', 'm.room.message', '@them:example.org', 1000, {
        'msgtype': 'm.image',
        'body': 'img.png',
        'file': built.fileInfo,
      });
      expect(event.mxc, 'mxc://example.org/img1');
      expect(await c.fetchEventMedia(event, thumbnail: false), plain);
    });
  });

  group('vodozemac round-trip (skipped without native lib)', () {
    test('account, megolm, olm, sas, pk', () async {
      try {
        await flutter_vod.init();
      } catch (e) {
        markTestSkipped('native vodozemac not loadable here: $e');
        return;
      }
      final alice = vod.Account();
      final bob = vod.Account();
      alice.generateOneTimeKeys(1);
      final otk = alice.oneTimeKeys.values.first;
      final outbound = bob.createOutboundSession(
          identityKey: alice.curve25519Key, oneTimeKey: otk);
      final encrypted = outbound.encrypt('hello olm');
      final inbound = alice.createInboundSession(
        theirIdentityKey: bob.curve25519Key,
        preKeyMessageBase64: encrypted.ciphertext,
      );
      expect(inbound.plaintext, 'hello olm');

      final group = vod.GroupSession();
      final inboundGroup = vod.InboundGroupSession(group.sessionKey);
      final ciphertext = group.encrypt(jsonEncode({
        'type': 'm.room.message',
        'content': {'body': 'hi'}
      }));
      expect(inboundGroup.decrypt(ciphertext).plaintext, contains('hi'));
      final exported = inboundGroup.exportAtFirstKnownIndex();
      expect(
          vod.InboundGroupSession.import(exported).sessionId, group.sessionId);

      final pickleKey = Uint8List.fromList(List.filled(32, 7));
      final restored = vod.Account.fromPickleEncrypted(
          pickle: alice.toPickleEncrypted(pickleKey), pickleKey: pickleKey);
      expect(restored.ed25519Key.toBase64(), alice.ed25519Key.toBase64());

      final pk = vod.PkDecryption();
      final pkEncryption = vod.PkEncryption.fromPublicKey(
          vod.Curve25519PublicKey.fromBase64(pk.publicKey));
      expect(pk.decrypt(pkEncryption.encrypt('backup plaintext')),
          'backup plaintext');

      final sasA = vod.Sas();
      final sasB = vod.Sas();
      final establishedA = sasA.establishSasSecret(sasB.publicKey);
      final establishedB = sasB.establishSasSecret(sasA.publicKey);
      expect(establishedA.generateBytes('info', 6),
          establishedB.generateBytes('info', 6));
      final mac = establishedA.calculateMac('key', 'macinfo');
      establishedB.verifyMac('key', 'macinfo', mac);
    });
  });
}
