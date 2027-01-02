# Elephano manual tests

| Area | Check | Expected |
|---|---|---|
| Flicker | Idle sync heartbeat (no new messages) | No room list/timeline redraw, scroll/selection unchanged |
| Flicker | New message in current room | Only new row appears, pinned bottom sticks, no full rebuild |
| Flicker | New message in other room | Only that room row preview/unread updates |
| Flicker | Alt-tab away and back | No rebuild, scroll/selection/media unchanged |
| Video | Room with m.video | Poster thumbnail or Play button; click downloads authenticated and plays inline |
| Topic | Room with m.room.topic | Topic in header; alias only when no topic |
| Scroll | Reply/media message at bottom while pinned | View reaches true bottom after layout/media load |
| Session | Sign in, close, reopen (twice) | Session restores both times, no login screen; stored JSON has non-empty fields (properties, not fields) |
| Room switch | Click another room | Timeline lands at true bottom, latest message visible |
| Load older | Scroll timeline to top | Older page loads, view stays anchored on same message, repeatable |
| Inbox | Open Inbox with mentions older than loaded timelines | Server notifications included; click jumps + highlights |
| Search | Search term only in unloaded history; repeat inside a space (Enter in room filter) | Server results scoped to the space's rooms; click jumps to room/event and highlights row; original+edit one hit |
| Sync status | Wait after sign-in | Status changes syncing… → synced HH:mm, never stuck |
| Video controls | Play a video | Player is a sane 520x300 box, transport controls (seek/volume/fullscreen) visible |
| Spaces rail | Sign in with joined/nested spaces | Home, divider, alphabetical tree with nested indented+smaller, avatar image circular crop (initial fallback), tooltip, selected ring, rail scrolls, bottom Inbox/Call/Settings |
| Spaces filter | Click a space, then Home | Subspaces section + Rooms recursive joined descendants, header avatar+name+topic, ring moves, search clears, first room opens if current outside; Home restores all joined rooms |
| Spaces nested | Space containing a subspace | Subspace in Subspaces section with chevron, tap opens it; also indented in rail tree |
| Spaces JuiceMC | Parent space whose nested subspace has no `type: m.space` in m.room.create, no-via/suggested m.space.child links, or no room_type/children_state/summary in the parent hierarchy | Subspace still classified as a space (sticky; child hierarchy/state fetched through bounded cache, no refetch storm on re-select/sync), shows in Subspaces with chevron, not as an ordinary room in parent/Home |
| Spaces drill/back | Drill parent → subspace → sub-subspace, then header ← repeatedly; pick a subspace from the rail, then ←; header ⌂ | Drill moves filter/title/rail ring (unjoined drilled subspace rides the rail highlighted); ← returns through the drill trail, else hierarchy parent, else Home, tooltip names the target; ⌂ and rail Home reset to all joined rooms |
| Avatars | Room/space/user with avatar; avatar removed; non-square avatar (wide bot B, Robrix cube) | Perfect circle, center-crop, ZERO aspect distortion (no oval/squish) on rail, room list, header, timeline sender, inbox; square crop thumbnail only (never full-download fallback), stale non-square cache never reused; initial fallback when absent/failed/removed |
| Spaces sync | New message in a space room / idle heartbeat | Badge/preview update without whole-rail flicker; idle sync touches nothing |
| Inbox pagination | Open Inbox with >50 server notifications, click Load more repeatedly | Older pages append via next_token, no duplicates, button disappears at end ("End of notifications.") |
| Inbox read/unread | Mix of read and unread mentions | Unread bold with ●, read dimmed with ○, header counts unread/shown |
| Inbox error | Open Inbox while server notifications endpoint fails | Red error banner, local loaded-room mentions still listed, shown items not lost |
| Inbox refresh | Click Refresh; fail a Load more then retry | Refresh re-fetches first page merged without duplicates; failed Load more keeps token so retry loads same page |
| Inbox jump | Click a notification; click one whose event the server cannot return | Success jumps + highlights + status names room; failure banners in reopened Inbox with reason |
| Inbox All/Highlights | Toggle All ↔ Highlights | All = every notification (no only param), Highlights = mentions only; each mode keeps its own pages/token, switching back is instant |
| Inbox this room | Toggle "This room" chip | Only current room's notifications shown, counts follow filter, Load more still pages older server notifications |
| Parity polish | Room list/header/timeline/composer/login | Circular avatars everywhere, red badge on highlight, bold unread names, header avatar + 🔒 Encrypted label, red Unread divider, file tile, image retry, jump-bottom only when scrolled up, lock composer pill, Enter signs in |
| Pins | Room with pinned messages; open 📌 panel | Header shows 📌 count; panel lists pins newest-pin-first with circular sender avatar (center-crop, no stretch), sender, body, stamp; empty room says no pinned messages |
| Pins jump | Click a pin outside loaded history; click a deleted/unloadable pin | Context fetched from server, jumps + highlights + 📌 Pinned label on row; failure reopens pins panel with reason |
| Pins back | Jump from a pin (same room scrolled up, and cross-room via inbox/search), then ← Back | Returns to prior room, space filter, and scroll position (bottom if that is where you were); Back hides when history empty |
| Pins live | Pin/unpin from another client while panel open / room open | Header count, row 📌 labels, and open panel update from m.room.pinned_events state without flicker; no pin/unpin controls (sending disabled) |
| Threads | Room with threaded replies; open 🧵 panel | Roots newest-activity first with reply counts; thread replies absent from main timeline (fallback replies stay); root row shows 🧵 N replies button |
| Threads open | Click a thread / root-row button | Thread panel: root + replies chronological (fetched via /relations when unloaded), media inline, jump-to-message works, no reply box (sending disabled) |
| Polls | Room with a poll (m.poll.* or org.matrix.msc3381.poll.*) | Question card, answer buttons disabled, vote bars + counts/percent, voter total; changed votes count once (latest per user); undisclosed poll hides results until ended; ended poll says poll ended and ignores later responses |
| Custom emoji | Message with formatted_body emoticon / room-pack :shortcode: | Emoji images render in a strip (shortcode label until loaded); emoticon-only message shows no duplicate shortcode text |
| Stickers | Room with m.sticker | Sticker image at sticker size (180px), not a file tile or full-width photo |
| Read receipts | Other users read up to a message | 👁 Seen by names under that message (capped list +N more); own receipt still drives the Unread divider; receipts move as people read further |
| Presence | Room with online/away recent senders (server presence on) | 🟢/🟡/⚪ dot before sender names, header presence line with status messages; presence-disabled server shows neither, no errors |
| Media gallery | Open 🖼 in a room with images/video/files/stickers | 3-column thumbnail grid newest first with type/date labels; tap jumps + highlights; Load older media extends into older history; new media appears live |
| Spoiler media | Image/video with MSC4193 spoiler; text with data-mx-spoiler | Blurred/dimmed thumbnail + 🫣 Spoiler tap-to-reveal (reason shown when set); reveal loads full size; gallery cell stays obscured; unrevealed spoiler text hidden |
| Link previews | Message containing a URL | preview_url OpenGraph card under the message (image/title/description/URL); tap opens the link; dead/no-preview URL shows no card and does not refetch |
| Sync parse | Sign in / wait through several sync rounds on an account with receipts, presence, threads | No recurring "requires an element of type 'Object'... 'String'" sync banner; rooms/timeline update each round; string-form receipts still show Seen-by; one malformed room/event skips without stalling sync; stale pos resets to initial sync; banner shows full untruncated error |
| Sync fixture | `dotnet run --project Elephano.Tests` (also CI, gates publish) | All fixture checks pass: string/object receipts, presence degrade, thread root/reply, gallery media, poison entries skipped, receipt delta moves, markdown stripped, call joins collapsed, edit canonical id, poison top-level shapes keep rooms |
| Call discovery | Open 📞 in a room (Element Call server / legacy foci / neither) | Roster + transports listed read-only, discovery notes shown; no membership written, nobody sees you join |
| Call join listen | Join listen in a room with an active unencrypted Element Call | Others see you in the call; tiles for camera/screenshare, audio plays, local published tracks = 0, no mic/camera prompt |
| Call volume | Drag mic and screenshare-audio sliders separately | Only that track changes, 0–100%, persists across rejoin; screenshare stays stereo |
| Call leave | Leave call / log out / kill the app | Leave: membership clears at once. Kill: delayed leave clears it within ~30s (else 4h legacy / 1h sticky expiry) |
| Call encrypted | Open 📞 in an encrypted room with a call | Warning shown before joining; media may be black/silent (no E2EE keys yet) |
| Call fixture | `dotnet run --project Elephano.Tests` | Transport/membership/identity/builder/page-guard checks pass (capture denied, no publish calls in page) |
| E2EE decrypt | Open an encrypted room after another session shares keys / after backup restore | Messages decrypt in timeline, load-older, threads, pins, inbox, search; room preview shows plaintext |
| E2EE undecryptable | Open an encrypted room this device has no key for | Rows show "Unable to decrypt — key not shared…" + Request keys button; approving on another device decrypts in place |
| E2EE media | Encrypted image/video/audio/file | Thumbnail/gallery decrypt locally; video plays after download; tampered ciphertext fails SHA-256, never renders |
| E2EE backup | Settings → recovery key (and passphrase variant) | Secrets recovered, device cross-signed, backup sessions imported with counts, history decrypts; wrong key errors without blocking unencrypted rooms |
| E2EE verify | Verify with another session (both directions) | SAS emoji/decimals match, MAC verifies, done; secrets arrive from verified own device; mismatch cancels |
| E2EE fixture | `cargo test` in native/vodozemac-ffi; `dotnet run --project Elephano.Tests` with ELEPHANO_CRYPTO_LIB set | Rust Olm/Megolm/Pk/SAS round-trips; C# canonical JSON, SSSS, recovery key, AES-CTR NIST vector, backup Pk round-trip, to-device m.room_key dispatch re-decrypts timeline |
| Room-list search hits | Type a term in the room-list "Search rooms and messages" box (Home, then inside a space); clear it | Filtered rooms stay on top; "Messages" section under them shows local loaded hits immediately with "Searching…", then server hits merged/deduped scoped to the space; click a hit jumps + highlights (narrow: lands on timeline pane); no-match and server-failure states honest; clear hides hits and restores rooms |
| File tile download/open | Tap an m.file tile (incl. small <1KiB file and encrypted file); tap again while downloading; tap with network down | Tile shows name/meta + tap affordance; busy label + disabled while downloading (no duplicate download); authenticated download (encrypted: hash-verified decrypt) opens in OS default app, status names the file; failure status + tap retries; audio tile tap also downloads/opens, Play still plays inline, file tile never shows a Play button |
| Narrow layout | Resize to phone width (~520px); open a room, use ‹ Rooms, open inbox/search/settings panel, jump from a search hit; widen again | Single pane at a time (rail + rooms, or rail + timeline), ‹ Rooms returns, panel takes the pane without squeezing/overflowing timeline, header/composer/login fit without clipping; widening restores multi-pane with same room/scroll |
| Image size/quality | Open a room with a wide screenshot/photo (compare Eleflant same room); resize window wide/narrow; check a small image and a video poster | Image fits within 420x320 at intrinsic aspect, never stretches to full timeline width, never upscales past intrinsic size; thumbnail requested/decoded 800x600 so text in screenshots stays sharp (no 440px upscale blur); placeholder box same size before load, no layout jump |
| Gallery audio jump | Open 🖼 in a room with audio/file (incl. thread-reply audio, spoiler audio); load older, tap an audio cell whose message left loaded history | Audio/file cells show 🎵/📎 glyph tile (no bitmap fetch of the audio mxc; real thumbnail only when info.thumbnail_url/_file present), redacted/edited media absent; tap context-fetches (/context, forced when loaded copy has no row) and lands highlighted with Back, thread-reply audio lands in thread view highlighted — never "message not in loaded timeline" |
