# Elephano

Uno Platform Matrix client for Windows and Android. Requirements
and benchmarks live on `master`.

Status: scaffold from the investigation spike. 10k-row timeline,
media soak mode (external fixture beside exe or `MATRIX_FIXTURE`).
No login/sync yet. Windows NativeAOT soak verified after CsWinRT
fix; Android arm32 build available in CI.

CI: `.github/workflows/elephano.yml` — Windows self-contained
publish, Android APK + arm32 APK.
