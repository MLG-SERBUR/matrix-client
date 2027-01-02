# Requirements

## Product model

One home, spaces are lenses, rooms are places, attention is one
queue. Cohesion means one product model across Windows and Android:
same navigation, same feature set, same behaviour. Platform forms
adapt (window, touch, keyboard); capabilities do not shrink on
mobile. "No compromises" means shipped features work end to end,
not that every feature ships at once.

## No-compromises acceptance

A feature is not done because a screen exists. It is done only
when all of these hold, on both branches (Eleflant and Elephano)
and both platforms (Windows, Android arm64):

1. **End to end on a real account.** Login, sliding sync, and the
   feature itself verified live, not mock-only, not unit-test-only.
2. **Parity.** Same feature, same polish, both branches. One
   branch having it better is a gap in the other, tracked in
   [STATUS.md](STATUS.md), not a reason to call either done.
3. **No visual compromise.** No stretched/oval avatars (perfect
   circle, center-crop, zero aspect distortion everywhere), no
   cropped or upscaled media posters, no raw event-type text, no
   filename-as-caption, no whole-page flicker on sync or
   alt-tab, no placeholder labels where real data exists (topic,
   avatars, names).
4. **No silent partial states.** Loaded-only limits, encrypted
   placeholders, and missing history are shown honestly and
   counted as remaining gaps, never presented as complete.
5. **Every reported bug becomes a [TESTS.md](TESTS.md) row** and
   stays there; a fix is verified against that row on a real
   build before it is reported fixed. New builds are installed
   and reopened on the test PC automatically after CI.
6. **Remaining means remaining.** STATUS.md lists done vs
   remaining per requirement. Work continues until the remaining
   column is empty; nobody declares the app done while it is not.

Current explicit exception, held by the user: **sending is
disabled** as a testing precaution. The composer stays inert and
no send endpoints are called until the user lifts this. Every
composer requirement below is therefore remaining, not waived.

## Decisions

- **Sliding sync (MSC4186) hard-required.** No sync-v2 fallback.
- **Push deferred.** Gateway/ringing design decided later.
- **No upstream contribution.** Greenfield or fork only.
- **Windows and Android co-priority.** Performance non-negotiable.
  Standalone/self-contained builds preferred everywhere possible.
  Android arm64 is the primary target; armeabi (ARM32) is secondary.
- **E2EE is a v1 gate**, not optional scope. Unencrypted rooms stay
  usable when verification or recovery fails.
- **Element X is the UI base**: layout and interaction patterns
  start from Element X, adapted to the product model above.
- **Both sign-in methods**: SSO/OIDC (including matrix.org MAS)
  and regular username/password login, on every platform.

## P0 — foundation

1. Sliding sync, open-room-first. Cached timeline renders
   instantly; sync never blocks reading or sending. Partial-history
   states shown honestly, never as empty rooms.
2. Performance and memory at large-account scale: many rooms,
   media-heavy timelines, low idle CPU/RAM, smooth typing,
   scrolling, room switching. Proposed acceptance: idle CPU ~0%,
   cached room switch <100 ms perceived, no typing jank in a busy
   room.
3. Truthful send/state: pending/sent/failed with real error and
   retry; no duplicated, missing, or wrong-room messages; no
   phantom unread badges; room list without duplicate, stuck, or
   missing entries.
4. No crashes or freezes from ordinary actions or hostile content.
   State restores after failure. Windows GPU loss / sleep-wake /
   standby must recover rendering, never a blank window.
5. Stable timeline: scroll position never jumps when media loads,
   edits arrive, or history backfills; pinned to bottom only when
   the user is at the bottom; media previews reserve correct
   aspect ratio before load.
6. Timeline navigation: jump-to-unread (unread divider at the
   read marker), scroll-to-bottom button when scrolled up,
   jump-to-event from inbox/search/pins with highlight and back.
   Smooth scrolling: animated mouse-wheel with accumulating
   notches, natural trackpad, draggable scrollbar,
   PageUp/PageDown/Home/End, per-room scroll position preserved.
7. Search that covers history: all-room and in-room, literal
   substring/URL/stop-word search, filters (sender, room, date,
   has-media/link), encrypted rooms searched locally, honest
   coverage indicator, jump-to-message with highlight and back
   navigation.

## P0 — calls

1. Multiview grid: all cameras and screenshares visible at once,
   user-controlled stable layout, pin/focus/pop-out per tile.
2. Per-track volume/mute: separate control for every participant
   mic and every screenshare audio track, true zero, boost above
   100% with a defined upper clamp, level meters, persisted per
   user. Acoustic proof required; a mocked gain call is not done.
3. Clean screenshare audio: stereo, full-range, no voice
   processing on share audio by default, no echo or duplicate
   tracks, processing toggles exposed.
4. Accurate, quiet presence: participant list always correct, no
   ghosts, hang-up always works, starting or joining never pings
   the whole room, selective invites, shareable join link.
5. Call entry always present and self-explaining; reconnect and
   self-heal instead of rejoin; audio-only entry.
6. Never modal: chat and other rooms usable during a call; call
   docks as panel/mini-player/pop-out. Join muted/camera-off
   defaults, push-to-talk, visible sharing state, system audio
   stops when sharing stops.
7. MatrixRTC/Element Call interop and E2EE media keys. Known
   gap: no MatrixRTC binding for Flutter/Windows or .NET today;
   signalling, membership, and media keys are build-or-bridge
   work, and stereo screenshare capture is native code on both
   platforms. Neither is assumed from a LiveKit media SDK.

## P0 — media and composer

1. Text + attachment as one message, both directions: compose and
   display caption text with media, edit it, mentions in it ping.
2. Atomic reply + attachment + caption + mentions in one action on
   every platform; reply state explicit; never silently becomes a
   non-reply.
3. Multi-upload/album: many files at once, shared plus per-file
   text, reorder/remove before send, one album presentation.
4. Upload/download reliability: progress, local echo, cancel/retry
   without duplicates, background uploads survive room switching,
   real errors with thumbnail fallback, size limits explained
   before upload.
5. Video/GIF streams and plays inline, common codecs, no
   download-whole-file first, no surprise conversion.
6. Quality/filename/metadata fidelity: original-quality option,
   filename preserved, dimensions in event, copy/save original,
   alt text.
7. Paste/drag-drop/picker behave like a desktop app; multi-select.
8. Per-room gallery/media index with search and jump-to-message;
   spoiler media; link previews; sharp uncropped previews.
9. No silent content scanning; no E2EE keys or plaintext to server
   scanners without explicit visible consent.

## P1 — finding things and notifications

1. One unified notifications centre (Cinny-style inbox): a single
   queue for every notification, not separate mentions and
   notifications lists. Filters: **All** (every event the user's
   push rules notify on — mentions, replies, keywords, and
   messages in rooms set to notify on all messages) and
   **Highlights** (only the highlight subset: mentions, replies,
   keywords), plus a per-room filter that narrows either view to
   one room, combines with All/Highlights as an intersection, and
   clears back to the unfiltered view. Switching filters never
   duplicates or loses entries; a room/filter with nothing in it
   shows an honest empty state. Clicking an entry jumps to that
   exact event in its room, highlighted; at-least-once delivery
   with deduplication; invites stay in the room list. Inbox
   source is a merge, not one feed: the server notifications
   endpoint (`GET /_matrix/client/v3/notifications`, paginated;
   unfiltered for All, `only=highlight` for Highlights; the
   per-room filter applies client-side by room ID, the endpoint
   has no room parameter) covers notifications beyond loaded
   timelines, merged with notifications evaluated locally from
   sync and deduplicated by event ID, newest first. E2EE caveat:
   the server cannot see encrypted event type or contents, so it
   cannot reliably evaluate push rules or mentions for encrypted
   rooms (MSC4451 proposes deprecating that endpoint for this
   reason) — the endpoint alone is incomplete. Follow the Cinny
   pattern: evaluate push rules locally against decrypted events
   so encrypted-room mentions still reach the inbox; treat the
   endpoint as backfill for unloaded history, never as the sole
   source of truth.
2. Sender-controlled ping-on-reply with correct mention encoding.
3. Jump-to-reply/search/pin with highlight and back navigation,
   always in-app. Compact discoverable pins.
4. Threads searchable and navigable without cluttering or hiding
   replies. Contained vs forum model still open.
5. Custom emoji/stickers/freeform text reactions, searchable
   picker, current Unicode set, who reacted visible.
6. Read receipts visible in timeline with privacy opt-out.
7. Spaces/room organization: separated DMs/rooms/spaces, recent
   rooms, favourites, mutual rooms, member search, profiles,
   power-level and space management.
8. Polls; markdown fidelity with preview; mention autocomplete;
   edit history; up-arrow edit; drafts survive room switching.
9. Hide-attachments mode; home live chronological feed across
   rooms; room tabs for recent-room jumping at large room counts.

## P1 — account, encryption, trust

1. Sign-in: SSO/OIDC and regular username/password both offered,
   homeserver discovery, secure token storage, refresh handling,
   logout revokes; login failures explained in plain words.
2. E2EE decrypts encrypted rooms/history and media; device keys
   upload/replenish without identity rotation; to-device key
   sharing, key requests, and honest undecryptable states.
   Verification (SAS + recovery key) and key backup/SSSS restore
   work first try, guided recovery, never hard-block non-E2EE use
   behind verification. Creating cross-signing/backup/SSSS from
   scratch, encrypted sending, encrypted search index, and call
   media keys are part of the gate, not optional extras.
3. Session integrity: local data loss never silently logs out;
   accurate device/session list; login failures explained.
4. Presence with invisible mode and multi-account are candidates;
   defaults and timing open.
5. Power/moderation tools: hidden events/source view, raw state,
   deleted-event view, bulk redact, chat export, directory
   browsing, moderation tooling.
6. Auditable builds, no hidden scanning, updates preserve data,
   regression discipline: every reported bug is recorded in
   [TESTS.md](TESTS.md) with steps and expected behaviour, and
   both branches must pass it.
7. Readable adaptable UI: theme/font/density controls, skimmable
   layout, same product model with platform-appropriate forms.

## Open decisions

- Thread model: contained vs forum/searchable.
- Removed-from-room history visibility.
- Presence defaults and invisible scope.
- Multi-account timing.
- Verification/recovery UX acceptance criteria.
- Calling stack details within MatrixRTC.
- Push gateway operation (deferred).
- Decision weights and numeric performance pass bars.
