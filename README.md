# Eleflant

Flutter Matrix client for Windows and Android. Requirements and
benchmarks live on `master`.

Status: real sliding-sync client — password + SSO sign-in, space
tree rail (untyped subspaces classified by a capped, cached
direct-child hierarchy probe), rooms, timeline
media/captions/replies/reactions,
inbox from the server notifications API (All / Highlights /
this-room filters, date grouping, pagination, jump-to-event with
context fetch), read-only pinned messages panel
(m.room.pinned_events, jump in context with back-navigation),
jump-to-unread, scroll-to-bottom, server search
with loaded fallback, sync status line. Sending is disabled for
now.

CI: `.github/workflows/eleflant.yml` — analyze + tests, Windows
release, Android APK, rolling `eleflant-latest` release.
