# Elephano E2EE

End-to-end encryption via a thin Rust FFI over **vodozemac
0.12.0** (Apache-2.0, the Matrix.org Olm/Megolm implementation).
Chat sending stays disabled; everything here is decryption and
crypto plumbing (key upload, to-device key/secret sharing, SAS
verification, key backup restore).

## Why own FFI instead of a NuGet

- `Matrix.RustSdk` (meenzen) ships Windows/Linux/macOS natives
  but no Android native package — adopting it would compromise
  Android, which is a primary head.
- `native/vodozemac-ffi` is a ~600-line Rust crate exposing one
  C entry point (`elephano_crypto_call`, JSON in/out) over
  vodozemac: account create/pickle/sign, one-time + fallback
  key generation, Olm session encrypt/decrypt, Megolm inbound
  import/merge/decrypt/export, PkEncryption/PkDecryption (key
  backup), Ed25519 sign/verify (cross-signing), SAS.
  No hand-rolled Olm/Megolm anywhere; C# only does canonical
  JSON, SSSS, recovery-key base58, and AES-256-CTR media
  decryption (platform AES, NIST-vector tested).
- Stateless pickles: account/session state travels as
  vodozemac encrypted pickles; only short-lived SAS objects
  live in-process (vodozemac does not export their secret).
- CI builds natives for win-x64, android-arm64, android-arm
  (armeabi-v7a), android-x64, and linux-x64 (tests), bundles
  them into the Windows publish output / Android APK, and
  **fails the build if the native library is not inside the
  artifact**. If the native is absent at runtime, unencrypted
  rooms keep working and Settings says so honestly.

## What works

- Crypto identity bound to user+device, persisted in an
  AES-256-GCM encrypted store. Store key: Windows Credential
  Locker on Windows; Android Keystore-wrapped key on Android
  (app-private file fallback, stated in Settings); 0600 file
  on desktop Linux. Vodozemac pickles inside are additionally
  encrypted with a per-store pickle key.
- `/keys/upload`: signed device keys, signed one-time keys
  topped up to 50, fallback key; replenishment driven by
  upload responses + the sliding-sync `e2ee` extension counts.
  Pickles persist before upload, marked published after.
- To-device via the sliding-sync `to_device` extension, queued
  durably in the encrypted store before the sync pos advances
  (server deletes them after), processed async:
  `m.room_key`, `m.forwarded_room_key`, `m.room_key_request`
  (answers own devices with forwarded keys over Olm),
  `m.room_key.withheld`, `m.secret.request`/`m.secret.send`
  (only to verified/cross-signed own devices),
  `m.key.verification.*` SAS both roles, `m.dummy`.
  Olm payloads are sender/recipient/recipient-key bound;
  device and claimed one-time key signatures are verified.
- Megolm decrypt in timeline, load-older, threads, pins,
  inbox, search (server hits decrypt when the session is held;
  local decrypted hits always merge into search). New keys
  re-decrypt loaded timelines in place. Undecryptable events
  show the honest reason (key not shared / withheld / predates
  shared key / bad MAC) plus a Request-keys action; missing
  sessions auto-request from own devices (throttled).
- Encrypted media: `content.file` / `info.thumbnail_file`
  AES-256-CTR with SHA-256 verification before decrypt;
  thumbnails, gallery, video/audio download pipeline.
- Key backup + SSSS in Settings: fingerprint, backup status,
  recovery key (base58 + parity) or passphrase (PBKDF2-HMAC-
  SHA512) → `m.secret_storage.v1.aes-hmac-sha2` decrypt →
  cross-signing + megolm backup secrets → `/room_keys` restore
  via PkDecryption with progress/counts. Newly learned
  sessions upload to the backup when the backup key is held
  and matches the current backup version.
- Cross-signing: imported self-signing secret (verified
  against the published public key) signs this device and,
  after SAS, other own devices; master key signed by this
  device; signature upload failures surface.
- SAS verification: incoming request prompt, emoji + decimal
  comparison, commitment + MAC verification
  (`hkdf-hmac-sha256` v1 MAC only), done/cancel; verified own
  device triggers cross-sign + secret request. Initiate from
  Settings → Show my devices / verify.
- Decrypted events feed local search and inbox mention scans
  (they parse as their inner type).

## Honest limits / remaining

- No room-message sending (user precaution), so no outbound
  Megolm session creation/rotation, no encrypting to room
  members, no device-list tracking for other users' devices
  beyond on-demand `/keys/query` when encrypting to a device.
- Verification is to-device SAS only: no in-room
  (`m.room.message`) verification requests, no QR code, no
  `hkdf-hmac-sha256.v2` MAC (v1 is offered; peers must accept
  it), no verifying other users' cross-signing identity
  (user-signing) from the UI.
- No SSSS/backup/cross-signing *creation* (would risk
  overwriting an existing identity); restore/import only.
  Backup upload covers sessions learned while the backup key
  is held; no periodic full re-upload sweep.
- Secret sharing trusts cross-signed or SAS-verified own
  devices; a device verified only by another client but not
  cross-signed will not receive secrets from Elephano.
- Android store-key Keystore wrapping is compile-checked in CI
  but not device-proven yet; fallback is app-private file.
- Key backup auth_data signatures are not verified against
  the master key before restore (the backup secret is checked
  against the backup public key, and every session MAC is
  verified by PkDecryption).
- Live decrypt against a real account still needs the PC
  retest (install, sign in, open an encrypted room, restore
  with recovery key / verify with another session).
