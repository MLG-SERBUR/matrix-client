# Regression tests

Checklist for both implementations. Every user-reported bug gets a
row here when it is reported, before or with its fix, so it cannot
silently come back. Run the manual rows on Windows before calling a
build ready; automated rows run in CI on every push.

- Branch: `flutter` = Eleflant, `uno` = Elephano, `both` = each
  branch must pass independently.
- Type: `A` automated (unit/widget/CI), `M` manual on device,
  `A+M` automated where possible plus manual confirmation.
- Sending is temporarily disabled as a testing precaution. Rows
  marked (temporary) flip when sending is enabled; the requirement
  itself is in [REQUIREMENTS.md](REQUIREMENTS.md).

## Framework-agnostic acceptance

This file is the acceptance checklist for any implementation,
including a future framework branch that does not exist yet. It
describes behaviour only, never a framework's widgets or APIs.

- `both` means every implementation branch, present and future,
  must pass the row independently on Windows and on Android
  (arm64 primary; armeabi secondary) unless the row says otherwise.
- A new framework starts by running this whole file. Passing is
  evidence, not code inspection: record branch, commit, build,
  platform/device, account scale (rooms/media), date, and
  pass/fail per row. Manual rows need a person or computer-control
  session on the real build; automated rows must assert the
  behaviour, not only that a mock was called (calls volume and
  media playback need acoustic/visual proof, rows 47 and 34).
- Rows marked (future) apply as soon as that feature is enabled;
  until then they are the acceptance bar, not a pass.
- Never delete a row to make a build pass. If behaviour
  intentionally changes, amend the row and note what superseded it.
- A bug found while running these rows gets its own new row before
  or with its fix.

## Sign-in

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 1 | Password fields identifiable | Open sign-in signed out | Homeserver, username, and password fields each have a visible label and placeholder; password field is obviously the password field | M | both |
| 2 | Regular sign-in | Enter homeserver, username, password; submit (incl. Enter key) | Signs in; rooms load; password cleared from the form | A+M | both |
| 3 | Full MXID sign-in | Enter `@user:server` as username | Homeserver discovery uses the MXID's server | A+M | both |
| 4 | SSO sign-in | Click SSO on matrix.org | Browser opens, sign-in completes, app receives session via redirect | M | both |
| 5 | Both methods offered | Open sign-in | Password form and SSO button both present; neither hidden behind the other | M | both |
| 6 | SSO-only server | Try password login on an SSO-only homeserver | Plain error directing to SSO, no crash, no hang | A+M | both |
| 7 | Bad credentials | Wrong password | Plain invalid-credentials error; form stays usable | A+M | both |
| 8 | Session survives upgrade | Sign in, install newer build over it, launch | Still signed in; no re-login | M | both |
| 9 | Logout | Log out from settings | Session revoked server-side, sign-in screen returns | A+M | both |

## Room list, spaces, search

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 10 | Room switching | Click several different rooms in the list | Timeline title and messages change to the clicked room every time | A+M | both |
| 11 | Content-heavy room | Open the busiest room available | Timeline loads and scrolls without freezing | M | both |
| 12 | Spaces rail | Click each space, then Home | Room list filters to that space; Home shows all | A+M | both |
| 13 | Room previews | Watch room list while messages arrive | Preview text, time, and unread badge update; no duplicate or stuck entries | M | both |
| 14 | Search rooms | Type in room search | Matching rooms filter live; clearing restores full list | A+M | both |
| 15 | Search messages | Search a known phrase, click a result | Jumps to that message in its room, highlighted | A+M | both |
| 16 | Topic header | Open a room with a topic | Header shows room name and topic (not alias in place of topic) | A+M | both |

## Timeline scrolling and navigation

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 17 | Smooth mouse-wheel | Wheel-scroll a long timeline, several notches fast | Animated smooth scroll, notches accumulate, no step-jumps | A+M | both |
| 18 | Trackpad scroll | Two-finger scroll | Natural, immediate, proportional movement | M | both |
| 19 | Scrollbar | Drag the timeline scrollbar | Timeline follows; scrollbar visible while scrolling | A+M | both |
| 20 | Keyboard scroll | Click timeline, PageUp/PageDown/Home/End | View moves by page / to start / to end | A+M | both |
| 21 | Per-room scroll position | Scroll up in room A, switch to B, back to A in the same session | A is where it was left, unless new unread arrived, in which case row 27 applies; first entry to a room lands at bottom (row 55) | A+M | both |
| 22 | Stick to bottom, new message | Sit at bottom; a new message arrives | View stays pinned to the new bottom | A+M | both |
| 23 | Stick to bottom, reply | Sit at bottom; a reply with quote arrives | View scrolls fully to the end, not just to the reply quote | A+M | both |
| 24 | Stick to bottom, media | Sit at bottom; image/video arrives and loads | View stays pinned after media layout, no jump | A+M | both |
| 25 | Scrolled up, new message | Scroll up into history; message arrives | View does not yank to bottom; jump-to-bottom/unread affordance appears | A+M | both |
| 26 | Scroll-to-bottom button | Scroll up, click the button | Lands exactly at the latest message | A+M | both |
| 27 | Jump to unread | Open a room with unread messages, use jump-to-unread | Lands at unread divider/read marker | A+M | both |
| 28 | No whole-page flicker | Watch timeline and room list while messages arrive | Only changed rows update; no full-view refresh/flicker per message | M | both |
| 29 | Load older history | Scroll to top of a room | Older messages load; position does not jump (detail: row 56) | A+M | both |

## Inbox

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 30 | Inbox jump | Open inbox, click a mention/reply | Opens that room at that exact event, highlighted | A+M | both |
| 31 | Inbox current | Receive a mention while app is open | Inbox entry appears without restart | M | both |

## Media

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 32 | Images render | Open a room with images | Images display inline (authenticated media), correct aspect, no broken-image icon | A+M | both |
| 33 | Video poster | Open a room with videos | Video shows poster/thumbnail, not just filename text or broken icon | A+M | both |
| 34 | Video playback | Click a video | Plays inline with sound and controls; no whole-file download wait | M | both |
| 35 | Caption text | Open media sent with caption text | Caption shows as message text with the media | A+M | both |
| 36 | Media load stability | Scroll a media-heavy room while thumbnails load | Rows reserve aspect ratio; scroll position never jumps | M | both |

## Composer and sending

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 37 | Sending disabled (temporary) | Try to compose/send/attach/reply/react | All inert with a clear notice; no send endpoints called | A+M | both |
| 38 | No test UI | Inspect every screen and menu | No media soak, loopback, mock call, or other test/prototype UI anywhere | A+M | both |

## Sync and state

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 39 | Sliding sync login | Sign in to matrix.org | Rooms, spaces, unread counts, timeline load via sliding sync; no sync error banner | A+M | both |
| 40 | Live updates | Another client sends in the open room | Message appears promptly without manual refresh | M | both |
| 41 | Encrypted room placeholder | Open an encrypted room | Honest placeholder, no crash, other rooms unaffected | M | both |
| 42 | Idle cost | Leave app open idle in a busy account | CPU ~0%, memory plateau, no growth over time | M | both |

## Releases

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 43 | Release links | Open README download links | Eleflant and Elephano latest-release pages resolve with Windows zip and Android APK assets | A | master |
| 44 | Rolling release updates | Push to `flutter` / `uno` | That branch's `*-latest` release is recreated with the new build | A | both |
| 45 | Standalone Windows build | Unzip release on a clean machine profile, run | Launches with no runtime installs | M | both |
| 46 | Android arm64 build | Install APK on arm64 device | Installs and launches; armeabi is secondary only | M | both |
## Calls and platform

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 47 | Per-track volume clamp + acoustic | In a call, set a participant and a screenshare track to 0/50/100/150/200% and beyond | Gain clamps at the defined maximum, true zero mutes, boost is audible without clipping; settings persist | M | both |
| 48 | GPU loss / sleep-wake | Sleep, wake, and alt-tab the Windows app during use | Rendering recovers, no blank window, scroll and session intact | M | both |
| 49 | Screenshare stereo audio | Share a stereo source; listen on another client | Stereo, full-range, no voice processing, per-track volume applies | M | both |
| 50 | MatrixRTC interop join | Join an Element Call room from each app | Membership, media keys, participants, and hang-up behave; no ghost after leave | M | both |

## Timeline and media regressions

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 51 | State events human/hidden | Open a room with joins/leaves/invites and call join/leave events | Compact human lines ("X joined the room/call"); no raw `m.room.member`/`call.member`/other state event types in timeline | A+M | both |
| 52 | Video poster size/crop | Open videos: wide, portrait, and small/wide-aspect (e.g. 376x78) | Poster preserves aspect within a sane box, never upscaled or cover-cropped into a banner; play affordance visible | A+M | both |
| 53 | Direct URL caption metadata | Open bridged media whose body is or contains `Direct URL: https://...` metadata | Metadata line hidden; real caption text (if any) still shows; filename-as-body still hidden | A+M | both |

## Session and navigation regressions

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 54 | Session restore | Sign in, close, reopen twice | Session restores both times; stored session JSON non-empty (serializer must include all session fields) | A+M | both |
| 55 | Room switch lands bottom | Click a different room with long history | Timeline at true bottom, latest message visible, no mid-history landing | M | both |
| 56 | Load older pagination | Scroll timeline to top repeatedly | Older pages load each time; scroll anchor stays on the same message, no jump to bottom/top | M | both |
| 57 | Inbox beyond loaded | Mention exists outside loaded timelines | Inbox includes server notifications/mentions; click jumps to event and highlights it | M | both |
| 58 | Search jump highlight | Search a term only in unloaded history, click result | Server search finds it; jump lands on the event with a visible highlight | M | both |
| 59 | Sync status not stuck | Sign in and wait | Status moves syncing… → synced with time; errors replace it, never stuck on syncing | M | both |
| 60 | Video controls visible/size | Play wide and portrait videos | Player box sane fixed size, seek/volume/fullscreen controls visible and usable | M | both |

## Audit additions (2027-01-01)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 61 | Downloads at top of README | Open the repo README | Download section with both latest-release links is the first section under the title | A | master |
| 62 | Alt-tab no flicker | Alt-tab away and back repeatedly, incl. during video playback | No whole-page redraw/flicker; room, scroll position, and playback state preserved | M | both |
| 63 | No-change sync no redraw | Sit in a quiet room through several sync heartbeats | Nothing redraws; scroll, selection, and hover state untouched | M | both |
| 64 | Token storage and refresh | Sign in, inspect storage location, let access token expire | Token in OS secure storage (never plaintext file/log); refresh renews silently; failed refresh explains and returns to sign-in without losing local data | A+M | both |
| 65 | Android sign-in both methods | On arm64 Android, sign in by password, log out, sign in by SSO | Both work; SSO callback returns to the app; session restores after force-stop | M | both |
| 66 | Network drop and reconnect | Kill network mid-sync, send from another client, restore network | App shows offline honestly, reconnects itself, no duplicated/missing/out-of-order messages, no phantom unread | M | both |
| 67 | Replies and reactions render | Open messages with reply quotes and reactions | Quote shows original sender/text and jumps on click; reactions show counts and who reacted | A+M | both |
| 68 | Room name/avatar fallback | Open unnamed, DM, and encrypted rooms | Human name/avatar or sensible fallback; raw room ID never the primary label | A+M | both |
| 69 | Authenticated media safety | Load media from own and federated servers; expire token | Token sent only to own homeserver; authenticated endpoint fallback works; 401 refreshes once, then honest error with retry | A+M | both |
| 70 | Media open/save | Click image, GIF, and file messages | Image opens full-size uncropped with save-original; GIF animates; file downloads with progress and real filename | M | both |
| 71 | Sending truthful states (future) | Enable sending; send text on good and broken network | Pending → sent, or failed with real error and retry; never duplicated, missing, or wrong-room (flips row 37) | A+M | both |
| 72 | Atomic reply+media+caption (future) | Reply with attachment, caption text, and a mention in one action | One message carrying all four; mention pings; never silently becomes a non-reply | A+M | both |
| 73 | Multi-upload album (future) | Attach many files, reorder/remove, add shared and per-file text, send | One album presentation; all files and text arrive; cancel/retry makes no duplicates | A+M | both |
| 74 | Edit/redact/react/drafts (future) | Edit, redact, react; type a draft, switch rooms, return | All apply truthfully with history; draft survives room switching | A+M | both |
| 75 | E2EE verify and decrypt (future) | Verify session, restore key backup, open encrypted history | First-try guided flow decrypts; failure never hard-blocks unencrypted rooms (supersedes row 41 placeholder) | M | both |
| 76 | Calls multiview, non-modal (future) | Join call with several cameras and screenshares; keep chatting | All tiles visible at once with stable layout; chat and other rooms usable; joining never pings whole room; selective invite works | M | both |
| 77 | Performance gate, large account | Busy account: cold start, room switches, fast scroll in media-heavy room, 30+ min soak | Meets BENCHMARKS.md bars for the branch; memory plateaus, no scroll jank or anchor drift; numbers recorded with build/device | M | both |
| 78 | Hostile content | Open rooms with huge images, malformed markdown/HTML, long words, spoofed links | No crash/freeze/layout breakage; links show real destination before opening | A+M | both |
| 79 | Search filters and coverage | Search with sender/room/date/has-media filters, literal URL and stop-words | Filters apply; coverage limits stated honestly; encrypted rooms searched locally when E2EE lands | A+M | both |
| 80 | Jump back navigation | Jump from inbox/search/pin, then go back | Returns to the exact prior room and scroll position | A+M | both |
| 81 | Notifications dedupe (future) | Receive mentions while app open, backgrounded, and closed (when push lands) | Each notification once, click jumps to event; invites stay in room list | M | both |
| 82 | Update preserves everything | Sign in, set preferences/drafts, install newer build over it | Session, settings, drafts, and local history all survive (extends row 8) | M | both |
| 83 | Inbox notifications API merge | Mentions/replies exist beyond loaded timelines, incl. in an encrypted room; open inbox, page older, click entries | Inbox merges `GET /_matrix/client/v3/notifications` (paginated by `next_token`; unfiltered for All, `only=highlight` for Highlights — rows 92–96) with locally evaluated sync notifications, deduplicated by event ID — each entry once, newest first; encrypted-room mentions the server cannot evaluate still appear from local decrypted evaluation (Cinny pattern: local push-rule evaluation, not server endpoint alone); click jumps to the exact event highlighted (extends rows 30, 31, 57, 81) | A+M | both |

## Spaces regressions

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 84 | Space avatars | Open an account with several spaces that have avatars | Each space shows its own avatar in the spaces rail/list, never blank, broken, or another space's image; an avatar change appears without restart | A+M | both |
| 85 | Selected space highlight/title | Click a space, then a different space | Only the selected space is highlighted, and the room-list title/header names that space; highlight and title move together to the newly selected space | A+M | both |
| 86 | `m.space.child` filter | Select a space whose child rooms are known; add/remove a child from another client | Room list contains exactly the joined rooms named by the space's `m.space.child` events — every child present, no non-child room present — and updates live when a child is added or removed | A+M | both |
| 87 | Home reset | Select a space, then click Home | Space filter clears, no space stays highlighted, title/header returns to Home, and the full room list (all joined rooms) is shown | A+M | both |
| 88 | Nested spaces | Open a space containing a subspace; select the subspace, then go back | Subspace is shown as a space entry inside its parent (not flattened into the parent's rooms, not missing); selecting it filters to the subspace's own children with its highlight/title; returning restores the parent view | A+M | both |
| 89 | Space with no avatar fallback | Open a space with no avatar set | A readable fallback (initials or generic space icon) is shown instead of a blank/broken image, and the space is still identifiable by name (label or tooltip) and selectable | A+M | both |
| 90 | Rooms in multiple spaces | Put one room in two spaces; select each space in turn | The room appears once in each space's filtered list (never duplicated within one list), opens the same room/timeline from either, and its unread state is consistent in both | A+M | both |
| 91 | Orphan rooms Home only | Join a room that belongs to no space; check Home and every space | The room appears in Home's full list and in no space's filtered list | A+M | both |

## Unified notifications (Cinny-style inbox)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 92 | Notifications All filter | Account has a mention, a reply, a keyword hit, a plain message in a notify-on-all-messages room, and a plain message in a mentions-only room; open the notifications centre on All | One unified list (no separate mentions list) with the mention, reply, keyword, and notify-all message each once, newest first; the mentions-only room's plain message absent; each entry names its room and sender; click jumps to the exact event highlighted | A+M | both |
| 93 | Notifications Highlights filter | Same account as row 92; switch All → Highlights → All | Highlights shows only the mention, reply, and keyword — the notify-all plain message excluded; switching back restores the full All list with no duplicated or lost entries | A+M | both |
| 94 | Notifications per-room filter | Notifications exist in rooms A and B; filter to room A, then Highlights + room A, then clear the room filter; also filter to a room with no notifications | Room A view contains only room A entries; Highlights + room A is the intersection (room A highlights only); clearing restores the previous All/Highlights view intact; the empty room shows an honest empty state, not another room's entries or a stuck spinner | A+M | both |
| 95 | Unified entry in every applicable filter | A mention beyond loaded timelines and a mention in an encrypted room exist; check All, Highlights, and each mention's room filter, paging older | Each mention appears once in All, once in Highlights, and once under its room filter — never duplicated within one view, never missing from a view it belongs in; the encrypted-room mention is present from local decrypted evaluation (extends row 83) | A+M | both |
| 96 | Live arrival under active filter | With Highlights + room A active, receive a mention in room B, a plain notify-all message in room A, then a mention in room A | Only the room A mention appears live, without restart; the other two stay out of the filtered view but are present when the filters are cleared/switched to include them; no entry duplicates on filter switch (extends rows 31, 81) | A+M | both |
| 97 | Avatar aspect | Rooms/spaces/users with non-square avatars (wide logo, tall image) in rail, room list, header, timeline, inbox | Perfect circle, center-crop, zero aspect distortion (no oval/squish) everywhere; square crop thumbnail only, never full-download fallback or stale non-square cache | A+M | both |

## No-compromises gate

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 98 | No-compromises parity gate | For any feature claimed done, run its rows on both branches, Windows + Android arm64, real account; check STATUS.md | Feature works end to end with equal polish both branches; no stretched avatars, flicker, raw event text, or silent partial state; STATUS.md row moved to done only with live evidence; sending-disabled exception noted until user lifts it | A+M | both |

## Remaining-feature acceptance (2027-01-01 audit)

Rows 99–114 are the acceptance bar for STATUS.md remaining rows;
(future) rows apply as soon as that feature/sending is enabled.

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 99 | Threads (future) | Open a threaded message, follow the thread, search for a reply inside it, jump from search/inbox into the thread and back | Thread replies reachable and searchable without cluttering or hiding main-timeline replies; jump lands on the exact reply highlighted, back restores prior position; unread/thread activity shown honestly (model: contained vs forum, still open) | A+M | both |
| 100 | Polls (future) | Create a poll, vote from a second account, change vote, end the poll; open a poll created by another client | Poll renders with options/results updating live, vote counted once per user, ended poll refuses new votes and shows final results; no crash on malformed/unknown poll events | A+M | both |
| 101 | Custom emoji/stickers/reactions (future) | Open picker, search custom emoji and stickers, send each, add a freeform text reaction, inspect who reacted | Searchable picker with current Unicode set plus room/account custom emoji and stickers; sent emoji/sticker renders at sane size uncropped; freeform reaction shows count and who reacted (extends row 67) | A+M | both |
| 102 | Read receipts + opt-out | Read a room with receipts on; check another client; turn receipts off, read new messages, check again; view receipts in timeline | Receipts visible in timeline against the right message/users; with opt-out on, no new receipts are sent (verified from the other client), and turning it back on resumes them | A+M | both |
| 103 | Presence + invisible | Set online/away/invisible; observe from a second account; background, close, and reopen the app | Presence shown accurately to others; invisible shows offline while sync/inbox still work; no stuck-online ghost after close/crash (defaults/invisible scope still open) | M | both |
| 104 | Media gallery | Open per-room gallery in a media-heavy room, search/filter it, click an item | Gallery indexes the room's media with sharp uncropped thumbnails, search narrows it, click jumps to that exact message highlighted with back navigation; loaded-only limits stated honestly | A+M | both |
| 105 | Spoiler media | Open spoiler image/video (incl. via search/gallery/jump), reveal it, navigate away and back, re-hide | Media hidden (no recognisable preview) until explicit reveal, plays/renders normally after, spoiler state not leaked by jump/search/gallery thumbnails, re-hide works | A+M | both |
| 106 | Link previews | Open messages with previewable, non-previewable, and spoofed/mismatched links | Preview shows title/description/image sharp and uncropped with the real destination visible; no preview or broken preview falls back to plain link text, never a broken box; no silent content scanning to build previews (extends row 78) | A+M | both |
| 107 | E2EE recovery failure + devices (future) | Enter wrong recovery passphrase, cancel verification midway, then recover correctly; open device/session list; simulate local data loss | Each failure explained in plain words with a guided retry; unencrypted rooms stay usable throughout; device list matches real sessions; local data loss never silently logs out (extends row 75) | M | both |
| 108 | Encrypted send/media/search (future) | In an encrypted room send text + captioned media, receive same from another client, search for it, check inbox mention | Sent/received content decrypts on both clients incl. media; local search finds it and encrypted mention reaches inbox via local evaluation; no keys/plaintext sent to server scanners (extends rows 72, 79, 83) | M | both |
| 109 | Call controls/dock/reconnect (future) | Join audio-only and muted/camera-off, pin/focus/pop out a tile, dock to mini-player, push-to-talk, drop network mid-call, stop screenshare, hang up | Defaults honoured, layout stable, chat usable while docked, PTT only transmits while held, reconnect/self-heal without rejoin or ghost, system audio stops when sharing stops, hang-up always leaves cleanly (extends rows 47, 49, 50, 76) | M | both |
| 110 | Paste/drag-drop/picker (future) | Paste image and files, drag-drop many files, use picker multi-select, cancel mid-selection | Each behaves like a desktop app: all files attached once in order, previewed before send, cancel attaches nothing, no duplicates (extends row 73) | A+M | both |
| 111 | Upload/download reliability (future) | Upload large/many files, switch rooms mid-upload, cancel and retry one, exceed size limit, download original | Progress + local echo truthful, background upload survives room switch, cancel/retry makes no duplicates, size limit explained before upload, original quality/filename/dimensions/alt text preserved, save-original byte-identical (extends rows 70, 73) | A+M | both |
| 112 | Android arm64 parity pass | On a real arm64 device run rows 1–111 applicable set: sign-in both methods, spaces, inbox, search, media, composer/E2EE/calls when enabled; force-stop, background, update APK over install | Same feature set and polish as Windows with touch/keyboard-appropriate forms, nothing shrunk on mobile; session/settings/drafts survive force-stop and update; armeabi result does not substitute (extends rows 46, 65, 82, 98) | M | both |
| 113 | Performance decisive rerun | Identical fixture + decode cap both branches, large account: cold start, cached room switches, typing in busy room, fast media scroll, repeated 30+ min soaks, idle | Private bytes for full process tree plateaus, frame times recorded, idle CPU ~0%, cached switch <100 ms perceived, no typing/scroll jank or anchor drift; numbers + build/device recorded in BENCHMARKS.md (numeric bars still open; extends rows 42, 77) | M | both |
| 114 | Markdown/mentions/ping-on-reply (future) | Compose markdown with preview, autocomplete a mention, reply with ping on and off, up-arrow to edit last message, view edit history | Rendered message matches preview (markdown fidelity), mention encoded and pings, ping-off reply does not ping, up-arrow edits own last message only, history shows prior versions (extends rows 72, 74) | A+M | both |

## Polish parity audit (2027-01-01)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 115 | Login polish | Show-password; Enter in homeserver/username/password; wrong password then retry; narrow window | Password peeks/toggles; Enter advances or submits once; fields+buttons disabled with busy state while signing in; failure red, retry status neutral, password cleared after success; form fits/scrolls narrow window, buttons full width (extends rows 1, 7) | A+M | both |
| 116 | Rail badges and room stamps | Unread/mention in space rooms; rooms active today/yesterday/this week/older | Home+space badges count (99+ cap), red highlight vs purple unread, tooltip count, clear when read; stamps time today, Yesterday, weekday/date older (extends rows 12, 13, 84, 85) | A+M | both |
| 117 | Timeline dates, grouping, display names | Scroll across days; same sender consecutive; sender with/without display name; join/leave/rename/avatar/call events | Date dividers; header/avatar once per <5min group, reply/new day breaks it; display name everywhere with localpart fallback; human member/call lines, no raw types or profile-churn spam (extends row 51) | A+M | both |
| 118 | Reply quote and reactions | Reply to loaded and unloaded messages; own+others' reactions incl. redacted | Quote sender+snippet, tap jumps/highlights, unloaded quote loads context; rich-reply fallback not repeated in body; reaction pills count+who, own highlighted, no reaction rows/preview/unread (extends row 67) | A+M | both |
| 119 | Edit and redact render | Edited message; redacted message/reaction | Replacement body + (edited), no edit row or "* …" fallback; deleted placeholder, media/content gone, redacted reaction absent (extends row 74) | A+M | both |
| 120 | Media kinds and tiles | Sticker, image, video, audio, file with dimensions/duration/size; double-tap Play; tap image | Placeholder holds aspect, no jump/crop/upscale; sticker image, audio/file tiles with size/duration, video poster+duration and player at intrinsic aspect; one download, busy disabled, retry on failure; image zoom returns to same scroll (extends rows 32–36, 52, 60, 70) | A+M | both |
| 121 | Captions and previews polish | Bridge Direct URL media; encrypted/media latest message | No Direct URL caption, real caption kept; preview 🔒 Encrypted message / 📷 Photo / 🎬 Video etc., never bare filename (extends rows 13, 35, 53) | A+M | both |
| 122 | Status line transient and errors | Sign in, jump inbox/search, pick space, load older, break/restore sync | Signed-in user + syncing→synced HH:mm; jumped/space/load outcomes shown then revert to synced; failures red/human with retry, never stuck/silent/raw JSON (extends rows 28, 59, 63, 66) | A+M | both |
| 123 | Load older polish | Scroll near top to history start; fail a load | Auto/manual load anchored, spinner pill, start-of-history label, failure status/pill (extends rows 29, 56) | A+M | both |
| 124 | Inbox polish and mode cache | Notifications across days incl. reply-to-you; long room name; Load more in All, switch Highlights and back; new mention while open | Day groups, room avatar images, replied/mentioned labels, chips wrap; each mode pages/token cached separately, switch-back instant no refetch/mixing; auto-refresh preserves panel scroll (extends rows 30, 31, 83, 92–96) | A+M | both |
| 125 | Search polish | Open search; type/clear/whitespace/no-match; server search failure | Box focused; searching indicator; rows avatar/room/sender/snippet/date, jump+highlight; clear restores rooms; failure banner + loaded fallback distinguishable from no results (extends rows 14, 15, 58, 79) | A+M | both |
| 126 | Settings, call placeholder, composer | Open Settings and Call with/without room; inspect composer | Own avatar/display name/MXID/homeserver, sliding-sync status, device, sending-disabled, logout; "No active call — <room>" no trailing dash; composer lock affordance, no dead reply banner (extends row 37) | A+M | both |
| 127 | Logout clears stale state | Log out, sign in as another account | No stale header/rail/rooms/search/status/panels behind login; other account shows only its rooms (extends rows 8, 9, 82) | A+M | both |
| 128 | Narrow layout | Resize phone width; open room/panel; back; widen | Single pane, back to rooms, spaces/inbox/settings reachable, panel fits; widening restores multi-pane (extends row 112) | A+M | both |
| 129 | Space tree and first room | Nested spaces; pick space while current room outside it; empty space | Alphabetical/order-hinted tree, nested indented, drilled subspace highlighted; first child room opens or room clears honestly; Home resets (extends rows 84–91) | A+M | both |
| 130 | Empty and error states | Empty account/space/search/inbox; sync error with no rooms | Honest named empty state or sync error with retry, never endless spinner or another view's data | A+M | both |
| 131 | Search never hangs | Search common term in Home and inside a space; wait; clear | Results or honest no-results within seconds, room list never blanked by stuck spinner, clear recovers; space search includes message hits (extends row 125) | A+M | both |
| 132 | Header/topic/presence polish | Room with long multiline topic; long space name; Settings while synced; 1-room space | Room name visible, topic clipped cleanly without overlapping timeline, titles ellipsize with tooltip, own presence matches signed-in state, singular/plural correct | A+M | both |
| 133 | Markdown/date/call dedupe | Messages with markdown links/bold in body and reply chips; old timeline dates; repeated call join/leave | Links/bold render, no raw markdown; date divider real year; call lines deduped against server events, no repeated join spam (extends rows 51, 114, 117, 118) | A+M | both |
| 134 | Sync payload shape tolerance | Sliding-sync response fields arrive as string vs object variants; reopen app | No JsonElement type sync error or empty-room state; tolerant parse or honest retry recovers without banner recurrence (extends rows 39, 66, 122) | A+M | both |

## Read-only batch (2027-01-02: Eleflant `ba2f7aa`, Elephano `39ac880` + `ad525ef`)

Implemented on both branches with sending disabled. PC-verified:
threads and media gallery (rows 135, 140). Rows 136–139 and
141–143 are implemented + automated-tested and still owe PC
verification per branch; rows 99–106 remain the full acceptance
bar (write halves, opt-out, invisible, search, re-hide).

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 135 | Threads view, read-only (PC-verified) | Room with threaded replies; open thread list/panel, click a root and a reply | Roots with reply counts; replies chronological in panel, absent from main timeline (fallback replies stay); jump lands on exact message; no reply box while sending disabled (extends row 99) | A+M | both |
| 136 | Polls render, read-only | Open disclosed, undisclosed, and ended polls in stable + unstable MSC3381 forms; change a vote from another client | Options/results bars update, latest vote per user counted once, undisclosed results hidden until ended, ended state shown, vote controls disabled, malformed poll does not crash (extends row 100) | A+M | both |
| 137 | Custom emoji/stickers render | Message with MSC2545 pack emoticon/shortcode, mxc reaction, and `m.sticker` | Emoji render inline/jumbo uncropped, sticker at sticker size not file tile, shortcode fallback until loaded, no duplicate shortcode text; no picker/send while sending disabled (extends row 101) | A+M | both |
| 138 | Read receipts display | Other users read up to a message, then read further | Avatar stack / "Seen by …" names sit under the right message and move as people read; own receipt still drives unread divider; opt-out not claimed (row 102) | A+M | both |
| 139 | Presence display | Online/away/offline senders and DM peer; repeat on presence-disabled server | Dots + header/settings status accurate; disabled server shows neither, no errors or stuck banner; set-status/invisible not claimed (row 103) | A+M | both |
| 140 | Media gallery (PC-verified) | Open gallery in media-heavy room, load older, click items incl. a spoiler cell | Grid of loaded images/videos/stickers, spoiler cells covered, load-older extends into history, tap jumps to exact message highlighted; loaded-only limit honest, no search claim (extends row 104) | A+M | both |
| 141 | Spoiler reveal | Open MSC4193 stable + unstable spoiler media/text via timeline, gallery, and jump; reveal | Covered/blurred with reason until explicit reveal, no recognisable preview or full download before reveal (tiny pixelated decode only, Elephano), renders/plays after; re-hide still owed (row 105) | A+M | both |
| 142 | Link previews | Messages with previewable, dead, and spoofed/mismatched links; encrypted room; preview-disabled room | OpenGraph card sharp/uncropped with real destination, tap opens; dead/no-preview falls back to plain link with no broken box or refetch loop; skipped in encrypted/preview-disabled rooms (extends row 106) | A+M | both |
| 143 | Batch sync-shape tolerance | Sync rounds carrying string- vs object-form receipts/presence/threads entries, one malformed entry | No recurring sync error banner or empty-room state; valid entries still show, malformed entry skipped without stalling sync (Elephano fixture tests in CI; extends row 134) | A+M | both |

## E2EE decrypt-side (2027-01-01: Eleflant `039536e`, Elephano `b869285`)

Implemented + automated-tested both branches; rows 144–150 owe
live PC verification on the real account before E2EE counts as
done (extends rows 41, 75, 107, 108).

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 144 | Live encrypted decrypt | Install latest, sign in, open encrypted room with history, load older | Messages decrypt in place (no placeholder), undecryptable ones name the reason with request-keys action; unencrypted rooms unaffected | M | both |
| 145 | Recovery unlock + backup restore | Settings → Encryption; enter wrong recovery key/passphrase, then correct one | Wrong input changes nothing and explains; correct unlock restores backup sessions with progress/counts and history decrypts | M | both |
| 146 | SAS verification | Verify this session from another client (incoming), and start verification to an own device (outgoing); cancel once | Emoji/decimal match both sides, confirm marks verified and secrets/keys flow; cancel leaves unverified, no stuck dialog | M | both |
| 147 | Identity persistence | Note fingerprint, restart app, update build, restart | Same fingerprint/device, no re-verification demanded, keys not rotated, session preserved | M | both |
| 148 | Encrypted media live | Open encrypted image/video/file, thumbnail + full + save | Decrypts and renders/plays, hash failure shows honest error, no plaintext/key sent to scanners | M | both |
| 149 | Encrypted search/inbox live | Search decrypted term; mention in encrypted room from another client | Local search finds it, inbox entry appears once and jumps highlighted; coverage limits honest | M | both |
| 150 | E2EE failure isolation | Break network during restore; corrupt local crypto store copy; open unencrypted room | Plain-words error + guided retry, unencrypted rooms stay usable, no silent logout or identity reset | M | both |

## Elephano deferred parity (2027-01-01)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 151 | Room-list search message hits | Type term in room-list search box in Home and inside a space; click a message hit; clear | Filtered rooms plus inline Messages hits (local immediately, server merged/deduped, space-scoped), Searching/no-results/failure honest, click jumps + highlights, clear restores rooms (extends rows 125, 131) | A+M | uno (flutter already) |
| 152 | File tile download/open | Tap m.file tile incl. small and encrypted files; double-tap; fail download | Busy/disabled once, authenticated download (encrypted hash-verified decrypt), opens in OS app, status names file, failure retries; no Play button on file tiles (extends row 120) | A+M | uno (flutter already) |
| 153 | Narrow layout proof | Resize ~520px; rooms → room → ‹ Rooms; open panel; jump from search hit; widen | Single pane, panel fits without overflow, header/composer/login unclipped, jump lands on timeline, widening restores multi-pane same room/scroll (extends row 128) | M | uno |

## Image quality (2027-01-01)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 154 | Timeline image size/quality parity | Same room/media in both apps side by side; wide screenshot, portrait photo, small image, video poster; resize wide/narrow | Both cap display at 420x320 intrinsic aspect (no full-timeline-width stretch, no upscale past intrinsic), thumbnail source/decode at least ~2x display (800x600) so screenshot text is sharp, placeholder reserves exact box with no jump; bound size values are real bindable properties, verified visually on PC not just in code |

## Gallery audio jump (2027-01-01)

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 155 | Gallery audio cell, message not loaded | Open gallery in a room with audio (and file) messages; load older until an audio cell shows; tap it after its message has left loaded history (sync replace / fresh start), and tap an audio cell that is a thread reply | Audio/file cells present with icon+label tile (no broken-image fetch of the audio mxc), spoiler audio covered until reveal; tap context-fetches (`/context`) the unloaded message and lands on it highlighted with back navigation, never "message not in loaded timeline"; thread-reply audio lands in the thread view with that reply highlighted (extends row 140) | A+M | both |
