# Eleflant

Flutter Matrix client for Windows and Android. Requirements and
benchmarks live on `master`.

Status: real sliding-sync client — password + SSO sign-in, space
tree rail (untyped subspaces classified by a capped, cached
direct-child hierarchy probe), rooms, timeline
media/captions/replies/reactions, inbox from the server
notifications API (All / Highlights / this-room filters, date
grouping, pagination, jump-to-event with context fetch),
read-only pinned messages panel (m.room.pinned_events, jump in
context with back-navigation), jump-to-unread, scroll-to-bottom,
server search with loaded fallback, sync status line. Edited
messages (m.replace) canonicalize to the original everywhere —
timeline, inbox, search, threads, gallery: one row with the
newer body under the original id, never original+edit duplicates.

Read-only feature batch: threads (list from loaded replies +
GET /threads, thread timeline from root context + m.thread
relations, replies hidden from the main timeline, reply-count
chip on roots), polls (MSC3381 stable + unstable wire forms,
results bars, disclosed/undisclosed, valid-end tally; voting
disabled because voting is sending), custom emoji/stickers
(MSC2545 room/user image packs, formatted_body emoticons inline
and jumbo, mxc/shortcode reactions, m.sticker events), read
receipts (all users from the receipts extension, avatar stack
with names), presence (m.presence dots on senders and DM peers
via m.direct, status in DM header/settings), media gallery
(grid of loaded images/videos/stickers, spoiler cells covered,
tap jumps to the message, load older), spoiler media (MSC4193
stable + unstable keys, covered and not downloaded until
revealed, reason shown), link previews (authenticated
preview_url with legacy fallback, OpenGraph card; skipped in
encrypted rooms and where org.matrix.room.preview_urls disables
them). Chat/media sending is disabled.

Calls (listen-only): MatrixRTC transport discovery
(/v1/rtc/transports, unstable MSC4143 path, well-known rtc_foci
fallback), legacy call.member state + sticky m.rtc.member
(MSC4354 sticky extension) membership list, explicit
"Join listen-only" button — the only write in the client is
that call membership (+ MSC4140 delayed leave); no mic, camera,
screen, or chat is published. LiveKit subscribe-only, multi-SFU
(one subscription per distinct transport members publish on),
multiview camera/screen tiles, per-audio-track volume 0-200%
(voice and screen-share audio separately; channels untouched —
neither livekit_client nor flutter_webrtc exposes subscriber
stereo negotiation, so stereo is preserved only as far as the
publisher/SFU negotiate it). Encrypted rooms: call media keys
are exchanged over Olm, not implemented yet, so joined media
may be undecryptable there; the call page says so up front.

Encryption (vodozemac Olm/Megolm beside the sync core): device
identity created/restored per device, pickle + state encrypted at
rest (keys in platform secure storage), signed device/one-time/
fallback key upload with replenishment from the e2ee sync
extension, to-device receiving (room keys, forwarded keys,
withheld notices, key requests answered only for own verified
devices, secret sharing with own verified devices, SAS
verification incoming and outgoing with emoji/decimal compare),
Megolm decryption in place across timeline/load-older/context/
relations/pins/search/inbox (decrypted events feed local search
and mention evaluation; server search still cannot see inside
encrypted rooms, hits decrypt when the key is held), honest
undecryptable placeholder with reason + request-keys action,
encrypted attachments (AES-256-CTR, SHA-256 verified) for image/
video/file/audio including thumbnails, secret storage unlock by
recovery key or passphrase, key backup restore (progress shown)
and upload of newly received sessions, cross-signing: own device
signed from the self-signing secret, SAS-verified own devices
signed too. Settings shows fingerprint, verification and backup
status. Not implemented: sending encrypted messages (sending is
disabled), creating cross-signing/backup/secret-storage from
scratch (needs UIA bootstrap), device dehydration, encrypted
call media keys.

Known limits: thread list/replies and gallery page from loaded
history (threads fetch 50 roots, 500 replies; gallery load-older
pages history), presence is per-user endpoint polling with a
60s cache (sliding sync has no presence extension), poll votes
load via m.reference relations when a poll renders. Call
membership we publish is the legacy form (sticky publishing
needs Megolm in encrypted rooms); sticky members are read.
Volume boost past 100% depends on native behaviour.

CI: `.github/workflows/eleflant.yml` — analyze + tests, Windows
release, Android APK, rolling `eleflant-latest` release.
