# Eleflant

Flutter Matrix client for Windows and Android. Requirements and
benchmarks live on `master`.

Status: real sliding-sync client — password + SSO sign-in, space
tree rail (untyped subspaces classified by a capped, cached
direct-child hierarchy probe), rooms, timeline
media/captions/replies/reactions, inbox from the server
notifications API (All / Highlights / this-room filters, date
grouping, pagination, jump-to-event with context fetch),
read-only pinned messages panel (m.room.pinned_events, jump in
context with back-navigation), jump-to-unread, scroll-to-bottom,
server search with loaded fallback, sync status line.

Read-only feature batch: threads (list from loaded replies +
GET /threads, thread timeline from root context + m.thread
relations, replies hidden from the main timeline, reply-count
chip on roots), polls (MSC3381 stable + unstable wire forms,
results bars, disclosed/undisclosed, valid-end tally; voting
disabled because voting is sending), custom emoji/stickers
(MSC2545 room/user image packs, formatted_body emoticons inline
and jumbo, mxc/shortcode reactions, m.sticker events), read
receipts (all users from the receipts extension, avatar stack
with names), presence (m.presence dots on senders and DM peers
via m.direct, status in DM header/settings), media gallery
(grid of loaded images/videos/stickers, spoiler cells covered,
tap jumps to the message, load older), spoiler media (MSC4193
stable + unstable keys, covered and not downloaded until
revealed, reason shown), link previews (authenticated
preview_url with legacy fallback, OpenGraph card; skipped in
encrypted rooms and where org.matrix.room.preview_urls disables
them). Sending is disabled for now.

Known limits: thread list/replies and gallery page from loaded
history (threads fetch 50 roots, 500 replies; gallery load-older
pages history), presence is per-user endpoint polling with a
60s cache (sliding sync has no presence extension), poll votes
load via m.reference relations when a poll renders.

CI: `.github/workflows/eleflant.yml` — analyze + tests, Windows
release, Android APK, rolling `eleflant-latest` release.
