# Tuneberth Android owner bridge

This plugin hosts one process-local headless account and download engine. It
provides lifecycle and routing only; Dart owns authentication, HTTP, files and
the database. It does not provide a system background scheduler.

- UI channel: `tuneberth/owner`, methods `attach`, `exchange`, `detach`; callbacks
  `event` and `closed`.
- Runtime channel: `tuneberth/owner_runtime`, methods `context`, `ready`, `active`,
  `failed`, `event`; native calls `exchange`, `detach`, `drain`.
- The root Dart entrypoint must be retained as `tuneberthOwnerMain`.
- Native startup registers only the credentials plugin, legacy secure storage,
  shared preferences, SQLite and the dedicated runtime bridge. It never uses the
  generated native plugin registrant or registers playback/UI plugins.
- Frames are strict JSON, at most 256 KiB in UTF-8. Native verifies routing
  version, owner boot and connection ownership; Dart owns domain validation,
  chunk assembly and request identity. Native does not deduplicate request IDs.
- The runtime must await `active(true)` before acknowledging work that will
  continue after its UI exchange. Send `active(false)` only when that real
  download reference is gone. Targeted events must contain the wrapper's
  `connectionId`; an optional broadcast frame contains `connectionId:null`.
- UI detach waits for runtime connection cleanup and releases no download
  intent. Accepted exchanges retain a reference through their actual replies.
- With no connection, exchange or active-download reference, native requests a
  real Dart `drain` and destroys the engine only after its void acknowledgement.
  Attach during stopping joins that exact stop before starting another engine.
- Startup (30 seconds), drain (60 seconds), unexpected engine restart/detach or
  drain errors retain an unavailable owner. A timeout never authorizes another
  writer. A normal transient account error belongs in Dart state, not `failed`.

The dependency graph requires the sibling `tuneberth_android_auth` package and
the secure-storage/shared-preferences/SQLite plugins declared in `pubspec.yaml`.
The host adds this package as a path dependency. Flutter still runs its generated
Dart registrant for the root isolate; the runtime explicitly installs the
preferences and SQLite factories it uses. The native whitelist does not disable
that Dart registration. Native engine compilation and no-Activity device
acceptance remain separate checks.

Run `flutter pub get` at the repository root and configure the host Android
toolchain before running the JVM routing and reference tests:

```powershell
pwsh -File packages/tuneberth_android_owner/android/run_jvm_tests.ps1
```

The script uses the host Gradle wrapper and its declared test dependencies.
It accepts `-JavaHome` to select an installed JDK and `-Offline` when all Gradle
dependencies are already cached. Otherwise Gradle uses `JAVA_HOME` or Java on
`PATH` and may download missing dependencies. No repository-local toolchain or
copied JUnit jars are required. The equivalent command from `android/` is:

```sh
./gradlew :tuneberth_android_owner:testDebugUnitTest --no-daemon
```

These JVM tests do not start a device or verify Flutter engine startup, plugin
behavior without an Activity, AndroidKeyStore migration, or system scheduling.
