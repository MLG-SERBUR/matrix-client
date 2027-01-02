# Status — no-compromises gap table

Live audit of REQUIREMENTS.md against Eleflant (`flutter`) and
Elephano (`uno`). Updated as gaps close; a row moves to done
only after live verification on a real account/build (see
REQUIREMENTS.md, "No-compromises acceptance"). Newer audits
replace older ones.

Last audit: 2027-01-01 (read-only batch 2027-01-02; E2EE decrypt-side implemented 2027-01-01, live PC verification still owed).

## Done (live-verified at least on Windows)

| Area | Eleflant | Elephano |
|---|---|---|
| SSO/OIDC + password login, session restore | yes | yes |
| Sliding sync rooms/timeline, load older | yes | yes |
| Spaces rail/filter/nested/Home, avatars | yes | yes |
| Avatar aspect (circle, center-crop) | yes | yes |
| Unified inbox All/Highlights/per-room, jump | yes | yes |
| Search loaded + server, jump highlight | yes | yes |
| Images, video poster + playback, captions | yes | yes |
| Topic header, human state events | yes | partial |
| Smooth scroll, stick-to-bottom, unread/bottom | yes | yes |
| No whole-page flicker on sync/alt-tab | yes | yes |
| Rolling latest releases, README downloads | yes | yes |
| Pinned messages panel, jump, back-nav | yes | yes |

## Implemented — read-only batch (2027-01-02)

Eleflant `ba2f7aa` (`flutter`), Elephano `39ac880` + defensive
sync-parse fix `ad525ef` (`uno`). Sending stays disabled, so every
write half (vote, send sticker/reaction, set presence, thread
reply) remains in Remaining below. PC-verified so far: threads
and media gallery. The rest is implemented with automated tests
(Eleflant unit/widget tests; Elephano `Elephano.Tests` sync
fixture in CI) and still owes individual PC verification before
it counts as done under the rule above (TESTS.md rows 135–143).

| Area | Implemented (both branches) | Limits |
|---|---|---|
| Threads view | Thread list/panel, root reply-count chip, thread replies hidden from main timeline (fallback replies stay), jump to message | Pages from loaded history / `/threads` + `/relations` (Eleflant: 50 roots, 500 replies); no thread reply composer, no search-inside-thread claim (row 99 still governs) |
| Polls, read-only | MSC3381 stable + unstable forms render, results bars/counts, disclosed vs undisclosed (hidden until ended), latest-vote-per-user, ended state | Voting disabled (voting is sending); create/end not implemented (row 100) |
| Custom emoji/stickers | MSC2545 room/user image packs, `formatted_body` emoticons inline/jumbo, shortcode + mxc reactions, `m.sticker` render | Render only: no picker, no sending, no freeform-reaction compose (row 101) |
| Read receipts UI | All users from receipts extension, avatar stack / "Seen by …" with names | Display only: no privacy opt-out, receipt sending behaviour unchanged/unverified (row 102) |
| Presence | `m.presence` dots on senders/DM peers, status in header/settings | Per-user endpoint polling (Eleflant 60 s cache; sliding sync has no presence extension), empty where server disables presence; no set-status/invisible mode (row 103) |
| Media gallery | Per-room grid of loaded images/videos/stickers, spoiler cells covered, tap jumps to message, load-older pages history | Loaded-history only until paged; no gallery search/filter claim (row 104) |
| Spoiler media | MSC4193 stable + unstable keys, covered/blurred until explicit reveal, reason shown; Eleflant does not download until revealed, Elephano decodes only a tiny pixelated preview while hidden | Re-hide and jump/search/gallery non-leak still to verify per row 105 |
| Link previews | Homeserver `preview_url` OpenGraph card (title/description/image), honest no-card fallback, tap opens | Skipped in encrypted rooms and where `org.matrix.room.preview_urls` disables them (Eleflant); no silent content scanning (row 106) |

## Implemented — E2EE decrypt-side (2027-01-01)

Eleflant `039536e` (flutter_vodozemac; CI `53232238108` test/
windows/android/release green), Elephano `b869285` (own Rust
vodozemac =0.12.0 C-ABI FFI, natives bundled win-x64 +
android-arm64/armeabi/x64, artifact contents verified; CI
`53230569801` all jobs green). Automated evidence: Eleflant
crypto unit + fake-homeserver 3-device e2e tests (upload, SSSS
unlock, Olm key share, decrypt, backup, SAS, secret sharing);
Elephano Rust round-trips + C# fixture suite against real native
lib. **Live decrypt on the real account is not yet PC-verified
either branch** (both latest builds installed + reopened on PC
2027-01-01 via bridge task `e2ee-install-reopen-1810`, exit 0,
native crypto libs present, sessions preserved; recovery/
verification + encrypted-room check still owed),
so this does not count as Done under the rule above
(TESTS.md rows 144–150).

| Area | Implemented (both) | Limits |
|---|---|---|
| Identity + key upload | Per-device Olm account, pickle encrypted at rest bound user+device, signed device keys + 50 OTKs + fallback, replenishment, no rotation on restart | Elephano Android Keystore wrap CI-checked, not device-proven |
| To-device + Megolm decrypt | Sliding-sync to_device/e2ee extensions, Olm decrypt, room/forwarded keys, withheld, key requests (own verified only), decrypt timeline/load-older/threads/pins/inbox/search in place, honest undecryptable reason + request-keys | Key forwarding/secret sharing own-verified only |
| Encrypted media | AES-256-CTR + SHA-256 verify, thumbnail/download/video | Encrypted sending still disabled |
| Key backup + SSSS | Recovery key/passphrase unlock, wrong input changes nothing, /room_keys restore + upload new sessions, progress/errors | No creating SSSS/backup/cross-signing from scratch (UIA bootstrap owed); Eleflant default SSSS key id only, backup uploads is_verified:false; Elephano backup auth_data signatures unverified vs master key |
| Verification | Fingerprint + device list, SAS incoming/outgoing emoji+decimal MAC, cross-sign own/SAS-verified device from imported secrets | Elephano SAS to-device only, v1 MAC, no QR/in-room/other-user signing UI; no dehydration either |
| Encrypted search/inbox | Decrypted events feed local search + inbox mention evaluation | Local/loaded only; server cannot search encrypted rooms; full local index owed |


## Remaining (not done, do not claim done)

| Gap | Eleflant | Elephano | Notes (TESTS.md rows) |
|---|---|---|---|
| Composer: truthful send states | disabled | disabled | User-held precaution, not waived; pending/sent/failed + real error/retry, no duplicate/missing/wrong-room (37, 71) |
| Composer: atomic reply+media+caption+mention | disabled | disabled | One action/message, mention pings, never silently non-reply; caption edit (72) |
| Composer: multi-upload/album | disabled | disabled | Shared + per-file text, reorder/remove, one album presentation (73) |
| Composer: edit/redact/react, drafts | disabled | disabled | Edit history, up-arrow edit, draft survives room switch (74, 114) |
| Composer: paste/drag-drop/picker | disabled | disabled | Desktop behaviour, multi-select (110) |
| Composer: upload/download reliability | disabled | disabled | Progress, local echo, cancel/retry, background across room switch, size limit before upload, original quality/filename/dimensions/alt text (111) |
| Composer: markdown, mentions, ping-on-reply | disabled | disabled | Markdown fidelity + preview, mention autocomplete, sender-controlled ping with correct encoding (114) |
| E2EE: live decrypt verification | implemented, PC-unverified | implemented, PC-unverified | Install latest on PC, open encrypted room, restore/verify, confirm history decrypts; until then not Done (41, 75, 144) |
| E2EE: verification + key backup/recovery | implemented, PC-unverified | implemented, PC-unverified | Live first-try flow owed; creating SSSS/backup/cross-signing from scratch (UIA bootstrap), QR/in-room verification, dehydration still owed (75, 107, 145–147) |
| E2EE: encrypted send | disabled | disabled | Outbound Megolm/rotation blocked on sending lift; encrypted media decrypt implemented, encrypt-on-send owed with composer (108) |
| E2EE: encrypted search index | local/loaded only | local/loaded only | Decrypted local search/inbox implemented; full local encrypted index + coverage owed (79, 83, 95, 108, 149) |
| E2EE: device/session integrity | device list implemented | device list implemented | Live accuracy + local-data-loss behaviour PC-unverified; other-user device tracking on-demand only (Elephano) (107, 150) |
| Calls: MatrixRTC/Element Call interop + media keys | listen-only implemented, live join unproven | listen-only implemented, live join + PC install unproven | Both: rtc/transports+well-known discovery, legacy/sticky membership read, explicit Join-listen membership + delayed leave, LiveKit subscribe-only multi-SFU. Eleflant `54b6680` PC screenshot real roster/transport; Elephano `e497224` WebView livekit-client. Media E2EE keys not implemented either — encrypted calls may be silent/black (50) |
| Calls: multiview grid, pin/focus/pop-out, dock/mini-player | tiles implemented | tiles implemented | Camera+screen tiles both; pin/focus/pop-out/dock still owed; all cameras/shares at once, stable layout, never modal, chat usable (76, 109) |
| Calls: per-track volume/mute + meters | 0–200% implemented | 0–100% implemented, no boost | Separate voice/screenshare sliders both, persisted; acoustic proof owed, meters owed (47) |
| Calls: stereo screenshare audio | receive-as-published | receive-as-published | No downmix either; subscriber SDP stereo not exposed (Eleflant), capture/publish still owed (49, 109) |
| Calls: presence/invites/reconnect/controls | no | no | No ghosts, hang-up always works, no whole-room ping, selective invite + join link, audio-only, join muted/camera-off, push-to-talk, reconnect/self-heal (76, 109) |
| Android arm64 live verification | build only | build only | APKs ship; no live device pass yet — sign-in both methods, session restore, full feature parity, touch/keyboard forms (46, 65, 112) |
| Android armeabi (ARM32) | secondary | secondary | Secondary target only; not a substitute for arm64 pass (46, 112) |
| Performance gate at large-account scale | partial | partial | Directional soak only (BENCHMARKS.md confounders); decisive rerun owed: identical fixture/decode cap, private bytes full process tree, frame times, repeated longer runs; idle ~0% CPU, cached switch <100 ms, no typing jank; numeric pass bars still open (42, 77, 113) |
| Threads: compose/search/model | read-only view | read-only view | Reply in thread, search inside thread, jump from search/inbox into thread + back, unread/thread activity; contained vs forum model still open (99) |
| Polls: create/vote/end | render only | render only | Blocked on sending lift; vote counted once, ended poll refuses votes (100) |
| Custom emoji/stickers: picker/send | render only | render only | Searchable picker, current Unicode set, send emoji/sticker, freeform reaction compose (101) |
| Read receipts: privacy opt-out | display only | display only | Opt-out actually stops sending receipts, verified from another client (102) |
| Presence: set status + invisible | display only | display only | Set online/away/invisible, no stuck-online ghost; defaults and invisible scope still open (103) |
| Media gallery: search/index | loaded grid | loaded grid | Search/filter, full index beyond loaded history, sharp uncropped previews (104) |
| Spoiler media: re-hide/non-leak proof | reveal only | reveal only | Re-hideable; caption/spoiler state survives jump/search/gallery without leaking (105) |
| Link previews: PC verification | implemented | implemented | Sharp uncropped preview + spoofed-link destination on PC, both branches (106) |
| Read-only batch PC verification | threads/gallery only | threads/gallery only | Polls, emoji/stickers, receipts, presence, spoiler, link previews each verified on PC per branch before moving to Done (135–143) |
| Search filters/coverage, encrypted local search | partial | partial | Sender/room/date/media filters and honest coverage owed (79) |
| Room/space management, moderation, profiles | no | no | |
| Multi-account, push/ringing | no | no | Push deferred by decision; multi-account timing open |

## Rule

This table is the work queue. Continue closing rows in priority
order (composer once sending is lifted, E2EE, calls, then P1s);
never report the app finished while rows remain here.
