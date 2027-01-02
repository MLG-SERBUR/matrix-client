# MatrixRTC listen-only calls

Status: implemented, not yet proven against a live Element Call.
Joining is subscribe-only: microphone, camera and screen are
never published, and no chat message is ever sent. The only
writes are call membership and its delayed-leave switch, and
only after the explicit **Join listen** button. Opening the
Call panel is read-only (room state + transport discovery).

## Route decision (.NET LiveKit options)

| Route | Windows | Android (incl. arm32) | Verdict |
|---|---|---|---|
| `Livekit.Rtc.Dotnet` (Rust FFI) | native x64/arm64 | no Android binaries | rejected: desktop-only, plus we would own PCM playback + video rendering per platform |
| Own Rust bridge (livekit rust SDK) | cross-compile WebRTC | arm32 WebRTC build | rejected: huge, unmaintainable here |
| WebView + livekit-client JS | WebView2 (Edge runtime) | Android WebView (Chromium WebRTC) | **chosen**: one code path, mature SDK, tiles/volume/stereo from the browser engine |

The JS SDK (livekit-client 2.26.3, Apache-2.0) is bundled as an
embedded resource and inlined into the call page at runtime:
no CDN, works offline, the SFU token never leaves the app
except to the SFU itself. Linux desktop uses the same page
through Uno's WebView (needs libwebkit2gtk); if the WebView is
unavailable there, join fails with the error shown, nothing is
published.

Safety in the page, in order: `getUserMedia`/`getDisplayMedia`
are stubbed to reject before the SDK loads; the room connects
with `autoSubscribe: true` and no publish call exists in the
page; after connect the page reports the local published-track
count (expected 0). Android requests INTERNET only — no
RECORD_AUDIO/CAMERA permission.

## Discovery (read-only)

1. `GET /_matrix/client/v1/rtc/transports` (MSC4143)
2. `GET /_matrix/client/unstable/org.matrix.msc4143/rtc/transports`
3. `GET /.well-known/matrix/client` → `org.matrix.msc4143.rtc_foci`
   (list or single object; legacy Element Call deployments)

Entries: `{type:"livekit", livekit_service_url}` (JWT service)
or `{type:"m.livekit", url:"wss://…"}` (bare SFU, MSC4195).
URLs from other users' memberships are validated the same way:
https/wss only, http/ws on loopback only, no URL credentials.

Roster comes from sliding sync required_state
(`org.matrix.msc3401.call.member`, `m.call.member`,
`m.rtc.slot`), the MSC4480 sticky-events extension
(`m.rtc.member`; dropped for the session if the server rejects
it, so sync cannot pin), timeline events, and a full room-state
fetch when the panel opens. Expired/left memberships are pruned.

## Membership (explicit Join listen only)

- Room has an open `m.rtc.slot` (`m.call#room`): sticky
  `m.rtc.member` (MSC4143/MSC4354), random member id,
  `transports.published: []`, `can_subscribe: [m.livekit,
  livekit]`, capabilities `m.render_audio`/`m.render_video`,
  1h stickiness refreshed every 20 min.
- Otherwise legacy Element Call shape:
  `org.matrix.msc3401.call.member` state, key
  `_@user_DEVICE_m.call`, intent `audio`, `focus_active`
  multi_sfu, `foci_preferred` = discovered service, 4h expiry.
- Both: MSC4140 delayed leave (30s, restarted every 10s) as a
  dead man's switch when the server supports it; explicit leave
  on Leave/logout; expiry is the backstop. If no SFU token can
  be obtained after publishing membership, we leave again —
  never lurk unannounced, never stay announced without media.

## Tokens + SFU connections

One connection per distinct SFU/service target: members'
published transports first (their media lives there), then
discovered ones, deduped, capped at 8.

- Service URL: OpenID token from our homeserver, then
  lk-jwt-service `/sfu/get` (legacy identity `user:device`) or
  `/get_token` (sticky member shape), whichever matches the
  membership, with the other as fallback. The Matrix access
  token is never sent to the service.
- Bare SFU URL: homeserver MSC4195
  `POST /_matrix/client/v1/rtc/livekit/get_token`
  (unstable `io.element.msc4195` path as fallback) with
  `server_name`/`url`/`room_id`/`slot_id`/`member_id`.

Participant names map by identity: legacy `user:device`, sticky
unpadded-base64 SHA-256 of canonical `[sender, member.id]`
(MSC4195). Unknown identities show as-is.

## Tiles, volume, stereo

Multiview grid, one tile per participant per SFU: camera and
screenshare video (screenshare spans two columns), speaking
ring, and a volume slider per audio track — microphone and
screenshare audio are separate sliders. Volume is
`RemoteAudioTrack.setVolume`, 0–100%, persisted per
participant+source in the WebView profile. Honest limits: no
boost above 100% (element volume, no WebAudio gain graph), and
screenshare stereo is preserved as published (nothing
downmixes; if the publisher sent mono, it stays mono). If
autoplay is blocked, a "Tap to enable sound" button calls
`Room.startAudio()`.

## Known blockers / unproven

- **Encrypted rooms**: media is E2EE (per-member keys over Olm
  to-device). Elephano has no E2EE yet, so tiles may be
  black/silent. The panel warns before joining.
- Not yet tested against a live Element Call (legacy or
  sticky), on Windows WebView2, Android WebView, or Linux
  WebKitGTK. Token endpoint shapes follow MSC4195 and
  lk-jwt-service as documented; a server that only accepts the
  other shape falls back, then errors visibly.
- Multi-SFU: the same person publishing on two SFUs appears
  twice (once per SFU tile).
- No ringing/notifications (MSC4075), no 1:1 legacy VoIP.
