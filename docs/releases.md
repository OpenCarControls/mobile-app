# CI & releases

## CI (`.github/workflows/ci.yml`)
Installs `protoc` and the host C++ toolchain that `flutter test` needs for Thermion's build hook (clang, libc++, GL/GLES/EGL, DRM and GBM headers), runs `flutter pub get` and codegen, then checks formatting (`dart format`, excluding `*.g.dart` and `lib/generated/`), `flutter analyze --fatal-infos` and `flutter test`. PR titles are validated as semantic/conventional-commit titles (`semantic-pr.yml`).

A first `Detect changes` job diffs the change against the PR's base (or the previous tip of `main`) and skips the rest when nothing the app depends on changed: docs, Markdown, editor and dev container settings, and the workflows and scripts other than `ci.yml` itself. A change to tests alone skips the APK build. Skipped jobs count as passed for the required checks, and if the detection job fails, every job runs. Any new folder is treated as app code, so update the list in `ci.yml` when adding files that can't affect the app.

The tests and the APK build run in parallel. CI caches the Gradle home (keyed on the Gradle files and `pubspec.lock`) and the native build hook outputs in `.dart_tool/hooks_runner` (keyed on the Flutter version and `pubspec.lock`), so Thermion's native library isn't recompiled on every run; `flutter-action` caches the Flutter SDK and pub packages. The release workflow restores the caches CI saved on `main`. A new push to a PR cancels that PR's previous run.

## Releases
Releases are automated with `semantic-release` (`.releaserc.json`) from the `release.yml` workflow, which runs after CI succeeds on `main` (or manually via `workflow_dispatch`).

*   Version bumps are derived from conventional commits (`feat:` → minor, `fix:` → patch, breaking → major).
*   Tags use the format `v<version>`.
*   The release runs `flutter build apk --release --target-platform android-arm64` (Thermion ships arm64 libraries only) and attaches `open-car-app-v<version>.apk` to the GitHub Release.
