# Elephano

Uno Platform Matrix client for Windows and Android. Requirements
and benchmarks live on `master`.

Status: real read-only Matrix client. SSO/OIDC login (MAS,
dynamic registration + PKCE; loopback redirect desktop/Windows,
`elephano://callback` Android), simplified sliding sync
(MSC4186) rooms/timeline/media thumbnails, inbox jump-to-message,
pinned messages panel (read-only; click jumps + highlights,
Back returns to the prior room/scroll), jump-to-unread +
scroll-to-bottom, spaces rail with nested subspace drill +
back arrow (robust sticky classification: hierarchy
room_type/children_state, m.space.child state, fetched child
hierarchy/state through a bounded cache), server search
(space-scoped when a space is selected; Enter in the room
filter searches messages), logout. Threads view (🧵 header panel via /threads,
root-row reply counts, thread panel via /relations; thread
replies hidden from the main timeline unless fallback), polls
render read-only (MSC3381 both namespaces, latest-vote-per-user
tallies, undisclosed results hidden until ended, voting
disabled), custom emoji (MSC2545 formatted_body emoticons +
room image pack shortcodes) and stickers render as images,
read receipts UI (👁 Seen by … from the receipts extension,
all users), presence (🟢/🟡/⚪ sender dots + header line via
/presence polls; empty where the server disables presence),
media gallery (🖼 header panel, thumbnail grid, tap jumps,
load-older extends), spoiler media/text blurred until tap to
reveal (MSC4193/MSC2010, tiny pixelated decode while hidden),
link previews via the homeserver preview_url endpoint
(OpenGraph card, tap opens). Polish batch: login show-password/
busy/Enter, spaces-rail unread badges, room date stamps, sync
error banner + retry, defensive sync parsing (string/object
shape-tolerant receipts/presence/threads; one malformed entry
skips instead of pinning the sync banner; fixture tests in
Elephano.Tests run in CI before publish), timeline date
dividers, member/call system
lines, display names, Direct-URL caption strip, encrypted/media
previews, load-older spinner + start-of-history label, media
placeholder aspect, video/audio filename+duration tiles with
busy/no-duplicate play, clickable reply quotes (loaded +
unloaded fallback), reaction pills with own highlight, edits
folded into the original + redaction placeholders, inbox day
groups/replied-to-you/wrapping chips/auto-refresh/scroll
preserved on load more, search avatar/time/snippet rows with
focus + visible errors, settings own avatar/name, logout clears
header/rail/search/status, transient status returns to synced,
narrow single-pane layout under 760px. Chat sending disabled as a testing precaution. Calls:
listen-only MatrixRTC (transport discovery v1/unstable/
well-known, legacy + sticky membership only from the explicit
Join listen button, subscribe-only LiveKit in a WebView with
bundled livekit-client JS, multiview tiles, per-track volume,
stereo screenshare receive; no mic/camera/screen publishing;
encrypted-room media undecryptable until E2EE). See
docs/calls.md. Token storage: Windows Credential Locker;
app-private file elsewhere. Media soak mode retained.
Encrypted rooms show placeholders (no E2EE yet).

CI: `.github/workflows/elephano.yml` — Windows self-contained
publish, Android APK + arm32 APK.
