# Regression tests

Checklist for both implementations. Every user-reported bug gets a
row here when it is reported, before or with its fix, so it cannot
silently come back. Run the manual rows on Windows before calling a
build ready; automated rows run in CI on every push.

- Branch: `flutter` = Eleflant, `uno` = Elephano, `both` = each
  branch must pass independently.
- Type: `A` automated (unit/widget/CI), `M` manual on device,
  `A+M` automated where possible plus manual confirmation.
- Sending is temporarily disabled as a testing precaution. Rows
  marked (temporary) flip when sending is enabled; the requirement
  itself is in [REQUIREMENTS.md](REQUIREMENTS.md).

## Sign-in

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 1 | Password fields identifiable | Open sign-in signed out | Homeserver, username, and password fields each have a visible label and placeholder; password field is obviously the password field | M | both |
| 2 | Regular sign-in | Enter homeserver, username, password; submit (incl. Enter key) | Signs in; rooms load; password cleared from the form | A+M | both |
| 3 | Full MXID sign-in | Enter `@user:server` as username | Homeserver discovery uses the MXID's server | A+M | both |
| 4 | SSO sign-in | Click SSO on matrix.org | Browser opens, sign-in completes, app receives session via redirect | M | both |
| 5 | Both methods offered | Open sign-in | Password form and SSO button both present; neither hidden behind the other | M | both |
| 6 | SSO-only server | Try password login on an SSO-only homeserver | Plain error directing to SSO, no crash, no hang | A+M | both |
| 7 | Bad credentials | Wrong password | Plain invalid-credentials error; form stays usable | A+M | both |
| 8 | Session survives upgrade | Sign in, install newer build over it, launch | Still signed in; no re-login | M | both |
| 9 | Logout | Log out from settings | Session revoked server-side, sign-in screen returns | A+M | both |

## Room list, spaces, search

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 10 | Room switching | Click several different rooms in the list | Timeline title and messages change to the clicked room every time | A+M | both |
| 11 | Content-heavy room | Open the busiest room available | Timeline loads and scrolls without freezing | M | both |
| 12 | Spaces rail | Click each space, then Home | Room list filters to that space; Home shows all | A+M | both |
| 13 | Room previews | Watch room list while messages arrive | Preview text, time, and unread badge update; no duplicate or stuck entries | M | both |
| 14 | Search rooms | Type in room search | Matching rooms filter live; clearing restores full list | A+M | both |
| 15 | Search messages | Search a known phrase, click a result | Jumps to that message in its room, highlighted | A+M | both |
| 16 | Topic header | Open a room with a topic | Header shows room name and topic (not alias in place of topic) | A+M | both |

## Timeline scrolling and navigation

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 17 | Smooth mouse-wheel | Wheel-scroll a long timeline, several notches fast | Animated smooth scroll, notches accumulate, no step-jumps | A+M | both |
| 18 | Trackpad scroll | Two-finger scroll | Natural, immediate, proportional movement | M | both |
| 19 | Scrollbar | Drag the timeline scrollbar | Timeline follows; scrollbar visible while scrolling | A+M | both |
| 20 | Keyboard scroll | Click timeline, PageUp/PageDown/Home/End | View moves by page / to start / to end | A+M | both |
| 21 | Per-room scroll position | Scroll up in room A, switch to B, back to A | A is where it was left | A+M | both |
| 22 | Stick to bottom, new message | Sit at bottom; a new message arrives | View stays pinned to the new bottom | A+M | both |
| 23 | Stick to bottom, reply | Sit at bottom; a reply with quote arrives | View scrolls fully to the end, not just to the reply quote | A+M | both |
| 24 | Stick to bottom, media | Sit at bottom; image/video arrives and loads | View stays pinned after media layout, no jump | A+M | both |
| 25 | Scrolled up, new message | Scroll up into history; message arrives | View does not yank to bottom; jump-to-bottom/unread affordance appears | A+M | both |
| 26 | Scroll-to-bottom button | Scroll up, click the button | Lands exactly at the latest message | A+M | both |
| 27 | Jump to unread | Open a room with unread messages, use jump-to-unread | Lands at unread divider/read marker | A+M | both |
| 28 | No whole-page flicker | Watch timeline and room list while messages arrive | Only changed rows update; no full-view refresh/flicker per message | M | both |
| 29 | Load older history | Scroll to top of a room | Older messages load; position does not jump | A+M | both |

## Inbox

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 30 | Inbox jump | Open inbox, click a mention/reply | Opens that room at that exact event, highlighted | A+M | both |
| 31 | Inbox current | Receive a mention while app is open | Inbox entry appears without restart | M | both |

## Media

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 32 | Images render | Open a room with images | Images display inline (authenticated media), correct aspect, no broken-image icon | A+M | both |
| 33 | Video poster | Open a room with videos | Video shows poster/thumbnail, not just filename text or broken icon | A+M | both |
| 34 | Video playback | Click a video | Plays inline with sound and controls; no whole-file download wait | M | both |
| 35 | Caption text | Open media sent with caption text | Caption shows as message text with the media | A+M | both |
| 36 | Media load stability | Scroll a media-heavy room while thumbnails load | Rows reserve aspect ratio; scroll position never jumps | M | both |

## Composer and sending

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 37 | Sending disabled (temporary) | Try to compose/send/attach/reply/react | All inert with a clear notice; no send endpoints called | A+M | both |
| 38 | No test UI | Inspect every screen and menu | No media soak, loopback, mock call, or other test/prototype UI anywhere | A+M | both |

## Sync and state

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 39 | Sliding sync login | Sign in to matrix.org | Rooms, spaces, unread counts, timeline load via sliding sync; no sync error banner | A+M | both |
| 40 | Live updates | Another client sends in the open room | Message appears promptly without manual refresh | M | both |
| 41 | Encrypted room placeholder | Open an encrypted room | Honest placeholder, no crash, other rooms unaffected | M | both |
| 42 | Idle cost | Leave app open idle in a busy account | CPU ~0%, memory plateau, no growth over time | M | both |

## Releases

| # | Test | Steps | Expected | Type | Branch |
|---|---|---|---|---|---|
| 43 | Release links | Open README download links | Eleflant and Elephano latest-release pages resolve with Windows zip and Android APK assets | A | master |
| 44 | Rolling release updates | Push to `flutter` / `uno` | That branch's `*-latest` release is recreated with the new build | A | both |
| 45 | Standalone Windows build | Unzip release on a clean machine profile, run | Launches with no runtime installs | M | both |
| 46 | Android arm64 build | Install APK on arm64 device | Installs and launches; armeabi is secondary only | M | both |
| 47 | Per-track volume clamp + acoustic | In a call, set a participant and a screenshare track to 0/50/100/150/200% and beyond | Gain clamps at the defined maximum, true zero mutes, boost is audible without clipping; settings persist | M | both |
| 48 | GPU loss / sleep-wake | Sleep, wake, and alt-tab the Windows app during use | Rendering recovers, no blank window, scroll and session intact | M | both |
| 49 | Screenshare stereo audio | Share a stereo source; listen on another client | Stereo, full-range, no voice processing, per-track volume applies | M | both |
| 50 | MatrixRTC interop join | Join an Element Call room from each app | Membership, media keys, participants, and hang-up behave; no ghost after leave | M | both |
| 51 | State events human/hidden | Open a room with joins/leaves/invites and call join/leave events | Compact human lines ("X joined the room/call"); no raw `m.room.member`/`call.member`/other state event types in timeline | A+M | both |
| 52 | Video poster size/crop | Open videos: wide, portrait, and small/wide-aspect (e.g. 376x78) | Poster preserves aspect within a sane box, never upscaled or cover-cropped into a banner; play affordance visible | A+M | both |
| 53 | Direct URL caption metadata | Open bridged media whose body is or contains `Direct URL: https://...` metadata | Metadata line hidden; real caption text (if any) still shows; filename-as-body still hidden | A+M | both |
| 54 | Session restore | Sign in, close, reopen twice | Session restores both times; stored session JSON non-empty (serializer must include all session fields) | A+M | both |
| 55 | Room switch lands bottom | Click a different room with long history | Timeline at true bottom, latest message visible, no mid-history landing | M | both |
| 56 | Load older pagination | Scroll timeline to top repeatedly | Older pages load each time; scroll anchor stays on the same message, no jump to bottom/top | M | both |
| 57 | Inbox beyond loaded | Mention exists outside loaded timelines | Inbox includes server notifications/mentions; click jumps to event and highlights it | M | both |
| 58 | Search jump highlight | Search a term only in unloaded history, click result | Server search finds it; jump lands on the event with a visible highlight | M | both |
| 59 | Sync status not stuck | Sign in and wait | Status moves syncing… → synced with time; errors replace it, never stuck on syncing | M | both |
| 60 | Video controls visible/size | Play wide and portrait videos | Player box sane fixed size, seek/volume/fullscreen controls visible and usable | M | both |
