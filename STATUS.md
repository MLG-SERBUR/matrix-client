# Status — no-compromises gap table

Live audit of REQUIREMENTS.md against Eleflant (`flutter`) and
Elephano (`uno`). Updated as gaps close; a row moves to done
only after live verification on a real account/build (see
REQUIREMENTS.md, "No-compromises acceptance"). Newer audits
replace older ones.

Last audit: 2027-01-01 (read-only batch below implemented 2027-01-02).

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
| E2EE: decrypt encrypted rooms/history | placeholder | placeholder | v1 gate; encrypted rooms unreadable today (41, 75) |
| E2EE: verification + key backup/recovery | placeholder | placeholder | First-try guided flow; failure never hard-blocks unencrypted rooms; recovery UX criteria still open (75, 107) |
| E2EE: encrypted send + encrypted media | no | no | Blocked on sending lift + decrypt; no keys/plaintext to server scanners (108) |
| E2EE: encrypted search + inbox local evaluation | no | no | Server cannot evaluate encrypted mentions; local decrypted evaluation owed (79, 83, 95, 108) |
| E2EE: device/session list, session integrity | no | no | Accurate list; local data loss never silently logs out (107) |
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
