# Eleflant

Flutter Matrix client for Windows and Android. Requirements and
benchmarks live on `master`.

Status: real sliding-sync client — password + SSO sign-in, spaces,
rooms, timeline media/captions, inbox from the server notifications
API (All / Highlights / this-room filters, date grouping,
pagination, jump-to-event with context fetch), jump-to-unread,
scroll-to-bottom, server search with loaded fallback. Sending is
disabled for now.

CI: `.github/workflows/eleflant.yml` — analyze + tests, Windows
release, Android APK, rolling `eleflant-latest` release.
