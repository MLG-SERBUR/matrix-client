# Status — no-compromises gap table

Live audit of REQUIREMENTS.md against Eleflant (`flutter`) and
Elephano (`uno`). Updated as gaps close; a row moves to done
only after live verification on a real account/build (see
REQUIREMENTS.md, "No-compromises acceptance"). Newer audits
replace older ones.

Last audit: 2027-01-01.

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
| Calls: MatrixRTC/Element Call interop + media keys | no | no | No MatrixRTC binding either stack; signalling/membership/media keys build-or-bridge (50) |
| Calls: multiview grid, pin/focus/pop-out, dock/mini-player | no | no | All cameras/shares at once, stable layout, never modal, chat usable (76, 109) |
| Calls: per-track volume/mute + meters | mock volume only | placeholder | True zero, boost with defined clamp, persisted per user, acoustic proof owed — mock gain is not done (47) |
| Calls: stereo screenshare audio | no | no | Stereo/full-range, no voice processing by default, toggles, no echo/duplicates, system audio stops on stop-share; native capture both platforms (49, 109) |
| Calls: presence/invites/reconnect/controls | no | no | No ghosts, hang-up always works, no whole-room ping, selective invite + join link, audio-only, join muted/camera-off, push-to-talk, reconnect/self-heal (76, 109) |
| Android arm64 live verification | build only | build only | APKs ship; no live device pass yet — sign-in both methods, session restore, full feature parity, touch/keyboard forms (46, 65, 112) |
| Android armeabi (ARM32) | secondary | secondary | Secondary target only; not a substitute for arm64 pass (46, 112) |
| Performance gate at large-account scale | partial | partial | Directional soak only (BENCHMARKS.md confounders); decisive rerun owed: identical fixture/decode cap, private bytes full process tree, frame times, repeated longer runs; idle ~0% CPU, cached switch <100 ms, no typing jank; numeric pass bars still open (42, 77, 113) |
| Threads | no | no | Searchable/navigable without cluttering/hiding replies; contained vs forum model still open (99) |
| Polls | no | no | Create/vote/results/end; blocked in part on sending lift (100) |
| Custom emoji/stickers/freeform reactions | no | no | Searchable picker, current Unicode set, who reacted visible (101; render half in 67) |
| Read receipts UI + privacy opt-out | no | no | Visible in timeline; opt-out actually stops sending receipts (102) |
| Presence + invisible mode | no | no | Defaults and invisible scope still open (103) |
| Per-room media gallery/index | no | no | Search + jump-to-message, sharp uncropped previews (104) |
| Spoiler media | no | no | Hidden until revealed, re-hideable, caption/spoiler state survives jump/search (105) |
| Link previews | no | no | Sharp uncropped preview, honest fallback when none; no silent content scanning (106) |
| Search filters/coverage, encrypted local search | partial | partial | Sender/room/date/media filters and honest coverage owed (79) |
| Room/space management, moderation, profiles | no | no | |
| Multi-account, push/ringing | no | no | Push deferred by decision; multi-account timing open |

## Rule

This table is the work queue. Continue closing rows in priority
order (composer once sending is lifted, E2EE, calls, then P1s);
never report the app finished while rows remain here.
