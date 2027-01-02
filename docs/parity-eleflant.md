# Elephano ↔ Eleflant parity checklist

Compared against Eleflant (Flutter branch) `lib/shell.dart` +
`lib/matrix.dart` spaces/avatar behavior and screenshots.

## Spaces
- [x] Rail: Home, divider, space tree — alphabetical roots, nested
      subspaces indented + smaller, each space once, cycle-safe
- [x] Rail avatar: authenticated mxc crop thumbnail, circular
      (Ellipse+ImageBrush, no square corners/distortion), initial
      fallback, tooltip full name, selected ring, scroll + offset kept
- [x] Header: back arrow (drill trail, else hierarchy parent,
      else Home; tooltip names target) + space avatar + name +
      topic (2 lines) + Home button; Home = "Home"
- [x] Filter: Subspaces section (direct child spaces, `order` then
      name, chevron) + Rooms = recursive joined non-space
      descendants, recency order; unjoined children show,
      nameless unclassified placeholders stay hidden
- [x] Home resets to all joined rooms; picking space/Home clears
      search and opens first room if current is outside it
- [x] Nested spaces navigable from rail tree and Subspaces
      section; subspace row drills (trail kept for back arrow),
      drilled unjoined subspace rides the rail highlighted
- [x] Robust classification (JuiceMC): sticky space flag —
      untyped m.room.create never demotes; m.space.child
      presence classifies even with all children removed;
      no-via child links count, empty content removes;
      ambiguous direct children classified by fetching their
      own hierarchy (depth 1) then state (m.room.create /
      m.space.child), bounded cache (256 FIFO, 4 concurrent,
      negative results expire in 5 min, in-flight deduped)
- [x] Sync: `m.space.child "*"` required_state, selected space
      subscribed, timeline state events applied, space-with-children
      counts as space, hierarchy fetch for out-of-window children
- [x] Empty states: syncing / "No rooms in {space}" / no search match

## Avatars (room / space / user)
- [x] Room list, chat header, inbox rows, space rail/header:
      authenticated mxc `method=crop` thumbnail → authenticated
      download → legacy thumbnail/download; circular crop;
      initial fallback; reloads when mxc changes, cleared on removal
- [x] User (sender) avatars from `m.room.member` avatar_url
      ($LAZY + timeline), same fetch/crop/fallback — Eleflant shows
      initials only here, Elephano now shows the image
- [x] Decoded-avatar cache: rail/list rebuilds don't flash initials

## General UI
- [x] Rail bottom Inbox/Call/Settings; chat-header call button
      ("No active call" panel); search scoped to space, matches
      room names + loaded message bodies
- [x] Unread badge (red on highlight), bold unread names, red
      Unread divider, 🔒 Encrypted header label, jump buttons,
      sending disabled, session restore untouched
- [ ] Narrow/phone layout: Eleflant switches panes ≤760px;
      Elephano fixed 3-column (known gap, Android)
- [ ] Inline search message-hit rows: Eleflant lists hits in the
      room list; Elephano filters rooms inline + server Search panel

## Pinned messages
- [x] `m.room.pinned_events` in sliding-sync required_state +
      timeline state events applied; header 📌 count
- [x] Pins panel (inbox-row polish): circular center-crop sender
      avatar (square crop only, initial fallback, profile lookup
      for senders outside the lazy member set), sender/body/stamp,
      newest pin first, empty/loading/error states, Refresh
- [x] Click pin: /context fetch when outside loaded history,
      jump + highlight, 📌 Pinned row label; failure reopens
      panel with reason
- [x] ← Back after any jump (pins/inbox/search) returns to prior
      room, space filter, and scroll position
- [x] Read-only: no pin/unpin actions while sending is disabled

## Threads / polls / emoji / receipts / presence / gallery / spoiler / previews
- [x] Threads: /threads roots panel, root-row 🧵 counts (loaded
      or server count), /relations thread panel, non-fallback
      replies hidden from main timeline, read-only
- [x] Polls: MSC3381 both namespaces, disabled vote buttons,
      latest-per-user tallies capped at max_selections,
      undisclosed hidden until end, post-end responses ignored
- [x] Custom emoji: formatted_body data-mx-emoticon imgs +
      im.ponies.room_emotes / m.room.image_pack shortcodes;
      m.sticker renders at sticker size
- [x] Read receipts: receipts extension parsed for all users,
      👁 Seen by under the last-read message
- [x] Presence: /presence polls (bounded, 1/min/user) for
      recent senders, sender dots + header line; m.presence
      parsed if sent; silent when server disables presence
- [x] Media gallery: 🖼 panel grid over loaded timeline,
      tap-to-jump, load-older extends, live updates
- [x] Spoiler: MSC4193 media + MSC2010 text, tiny pixelated
      decode + dim while hidden, tap reveals full size
- [x] Link previews: preview_url OpenGraph card (cached,
      failures negative-cached), tap opens URL
