# Status — no-compromises gap table

Live audit of REQUIREMENTS.md against Eleflant (`flutter`) and
Elephano (`uno`). Updated as gaps close; a row moves to done
only after live verification on a real account/build (see
REQUIREMENTS.md, "No-compromises acceptance"). Newer audits
replace older ones.

Last audit: 2027-01-01.

## Done (live-verified at least on Windows)

| Area | Eleflant | Elephano |
|---|---|---|
| SSO/OIDC + password login, session restore | yes | yes |
| Sliding sync rooms/timeline, load older | yes | yes |
| Spaces rail/filter/nested/Home, avatars | yes | yes |
| Avatar aspect (circle, center-crop) | yes | yes |
| Unified inbox All/Highlights/per-room, jump | yes | yes |
| Search loaded + server, jump highlight | yes | yes |
| Images, video poster + playback, captions | yes | yes |
| Topic header, human state events | yes | partial |
| Smooth scroll, stick-to-bottom, unread/bottom | yes | yes |
| No whole-page flicker on sync/alt-tab | yes | yes |
| Rolling latest releases, README downloads | yes | yes |
| Pinned messages panel, jump, back-nav | yes | yes |

## Remaining (not done, do not claim done)

| Gap | Eleflant | Elephano | Notes |
|---|---|---|---|
| Sending/composer | disabled | disabled | User-held precaution; all composer P0s remain: atomic reply+media+caption+mention, multi-upload/album, edit/redact/react, drafts, paste/drag-drop, truthful send states |
| E2EE decrypt/verify/key backup | placeholder | placeholder | v1 gate; encrypted rooms unreadable, encrypted search/inbox local evaluation blocked on this |
| Calls (MatrixRTC multiview, per-track volume, stereo share) | mock volume only | placeholder | No MatrixRTC binding either stack; acoustic proof owed |
| Search filters/coverage, encrypted local search | partial | partial | Sender/room/date/media filters and honest coverage owed |
| Threads, polls, custom emoji/stickers | no | no | Model decision still open for threads |
| Read receipts UI + opt-out, presence/invisible | no | no | |
| Media gallery, spoiler media, link previews | no | no | |
| Room/space management, moderation, profiles | no | no | |
| Multi-account, push/ringing | no | no | Push deferred by decision |
| Android arm64 live verification | build only | build only | APKs ship; device pass owed |
| Performance gate at large-account scale | partial | partial | Directional soak only; decisive rerun owed |

## Rule

This table is the work queue. Continue closing rows in priority
order (composer once sending is lifted, E2EE, calls, then P1s);
never report the app finished while rows remain here.
