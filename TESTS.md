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
| Search | Search term only in unloaded history | Server results; click jumps to room/event and highlights row |
| Sync status | Wait after sign-in | Status changes syncing… → synced HH:mm, never stuck |
| Video controls | Play a video | Player is a sane 520x300 box, transport controls (seek/volume/fullscreen) visible |
