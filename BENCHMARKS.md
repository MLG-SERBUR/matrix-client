# Benchmarks

Live results. Newer tests replace older ones; superseded figures
are marked and kept only to explain what changed. All tests
2027-01-01 unless dated otherwise. Single runs unless noted;
rank stacks against each other on the same hardware, absolute
numbers are not final.

## Windows media soak (current)

Synthetic fixture: 500 rooms, 100,000 messages, ~33,600 media
entries, 200 real thumbnails. Auto-scroll media timeline cycling
rooms. Full process-tree working set sampled every 30 s for 330 s.
Standalone builds, no installs.

| Stack | Plateau MB | Shape |
|---|---|---|
| Flutter | ~180 | flat, lowest |
| Uno NativeAOT (fixed) | ~263–334 | GC drop at 180 s |
| Compose | ~289–324 | slow rise, may plateau later |
| WinUI | ~305–340 | slow rise, may plateau later |
| MAUI (fixed) | ~310–380 | GC drop at 270 s |
| Uno JIT | ~322–404 | superseded by Uno AOT |
| Avalonia NativeAOT | ~326–378 | AOT saves ~50 MB vs JIT |
| Avalonia JIT | ~380–424 | superseded by Avalonia AOT |
| Tauri/WebView2 | ~490–504 | flat; sampled after 360 s warmup |

No stack showed runaway growth in the window. Caveats: 5.5 min
per stack; thumbnails repeat across media entries, so decode
caches see fewer unique images than a real account; fixture
distribution is synthetic.

Superseded: first MAUI soak crashed at start (missing
`resources.pri` in publish output, plus unpackaged package-file
thumbnail path); fixed build above replaces it. First WinUI
launch crashed for the same missing-`resources.pri` reason;
fixed build retested OK at 156.9 MB launch working set.

## Windows launch (standalone, single cold-ish run)

Window time / working set after ~3 s, 10k-row timeline:

| Stack | Window ms | MB |
|---|---|---|
| Tauri | 431 | 26 + 100.8 WebView2 child (grandchildren not counted; undercount) |
| Uno | 587 | 141.4 |
| MAUI | 834 | 198.8 |
| Flutter | 1247 | 123.4 |
| Avalonia | 1604 | 138.9 |
| Compose | — | 235 child process |
| WinUI (fixed) | — | 156.9 |

## .NET NativeAOT Windows

Publish sizes (no pdb): Avalonia 38.0 MB, Uno 122.2 MB,
WinUI 132.6 MB, MAUI 136.4 MB. All four publish successfully.

Runtime: Avalonia AOT soak ~326–378 MB. Uno AOT initially crashed
at start (0xc000027b); fix (CsWinRT `AllowUnsafeBlocks`, partial
ABI types) retested OK, ~263–334 MB. MAUI and WinUI AOT still
crash at start after the same fix, `resources.pri` present.
Verdict: NativeAOT viable for Avalonia and Uno in these spikes;
not yet for MAUI/WinUI.

## Android

Android arm64 is the primary target; armeabi (ARM32) is secondary.
Results below are secondary ARM32 floor-device evidence (Android 9,
3.6 GB free, one APK at a time); newer arm64 devices will be
faster. Timeline builds unless noted.

| Stack | Cold start | Memory | Notes |
|---|---|---|---|
| Flutter release | 1254/675/661 ms | PSS ~49 MB at 20 s | scroll OK |
| Avalonia arm32 (21 MB APK) | 5325/5312 ms after first-run outlier | PSS 111→125 MB / 330 s | slow growth |
| Uno arm32 (28 MB APK) | >10 s (timeout status, activity up) | PSS 171→189 MB | plateau ~187–189 |
| MAUI arm32 (24 MB APK) | never started | — | cause undiagnosed |
| Compose debug | crashes on launch | — | exception in Compose measure/layout; exact exception unproven |

Caveats: Compose was a debug build; Flutter/Avalonia/Uno Android
builds are timeline-only (media fixture not embedded); scroll PSS
for Flutter not captured.

## Calls volume path (API/source level, acoustic test pending)

- Flutter: per-track `setVolume` proven through native channel in
  unit tests (two tracks 0.5 and 1.5 boost, negative clamped);
  Windows native handler exists in flutter_webrtc. Loopback page
  built for by-ear test; not yet run.
- Compose/Kotlin Android: LiveKit `RemoteAudioTrack.setVolume`
  proven in unit tests. No LiveKit Kotlin/JVM Windows client;
  Windows calls would need a bridge.
- .NET/Rust: no per-track gain in LiveKit Rust, C++, or community
  .NET bindings. Priced route: patch fork of webrtc-sys adding
  `set_volume` (estimate 2–4 days plus rebase per upstream bump).

## Core

- Rust matrix-sdk shim builds Windows x64 DLL and Android arm64
  `.so` in CI; sliding-sync (MSC4186) request shape unit-tested.
- UWP x64 Rust build compiles/links with appcontainer bit set;
  runtime in appcontainer unproven.
- Homeserver census (read-only): reference servers advertise
  simplified sliding sync; auth is mixed MAS/OIDC and legacy
  login, client needs both.

## Current reading

Flutter leads one-codebase evidence: lowest Windows media memory
(~180 MB vs next ~263 MB), fastest Android cold start and lowest
PSS, per-track call volume path present. Uno is the strongest
.NET option on Windows after the AOT fix; its Android cold start
and memory are weak on the floor device. Both continue as
branches until a decision gate.
