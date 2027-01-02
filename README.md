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
hierarchy/state through a bounded cache), search over loaded
messages, logout. Sending disabled as a testing precaution (no send
endpoints called). Token storage: Windows Credential Locker;
app-private file elsewhere. Media soak mode retained.
Encrypted rooms show placeholders (no E2EE yet).

CI: `.github/workflows/elephano.yml` — Windows self-contained
publish, Android APK + arm32 APK.
