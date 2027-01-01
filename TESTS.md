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
