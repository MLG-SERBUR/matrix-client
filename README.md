# Matrix client

## Download

Rolling builds, updated on every push to each branch:

- **Eleflant** (Flutter) — [latest release](https://github.com/MLG-SERBUR/matrix-client/releases/tag/eleflant-latest)
  - Windows: `eleflant-windows.zip`, unzip and run `eleflant.exe`
  - Android: `eleflant-android.apk` (arm64 primary)
- **Elephano** (Uno) — [latest release](https://github.com/MLG-SERBUR/matrix-client/releases/tag/elephano-latest)
  - Windows: `elephano-windows.zip`, unzip and run `Elephano.exe`
  - Android: `elephano-android.apk` (arm64 primary)

One coherent Matrix client for Windows and Android. Same product
model and feature set on both platforms; neither is a reduced
companion to the other.

## Branches

- `master` — distilled requirements and live benchmark results.
  No implementation.
- `flutter` — **Eleflant**, Flutter implementation.
- `uno` — **Elephano**, Uno Platform implementation.

## Documents

- [REQUIREMENTS.md](REQUIREMENTS.md) — what the client must do.
- [BENCHMARKS.md](BENCHMARKS.md) — measured stack comparisons.
  Newer results replace older ones; superseded numbers are marked.
- [TESTS.md](TESTS.md) — regression checklist for both branches.
- [STATUS.md](STATUS.md) — no-compromises gap table: done vs remaining.
  Every reported bug gets a row.
