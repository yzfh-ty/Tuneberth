# Tuneberth Android owner bridge

This plugin hosts one process-local headless account and download engine and
connects it to Android JobScheduler. Dart owns authentication, HTTP, files and
the database; a JobService supplies execution time to that same owner. The new
system-scheduling phase is wired in source, with final validation and Android
device acceptance still pending.

- UI channel: `tuneberth/owner`, methods `attach`, `exchange`, `detach`; callbacks
  `event` and `closed`.
- Runtime channel: `tuneberth/owner_runtime`, methods `context`, `ready`, `active`,
  `failed`, `event`, `installScheduleRepair`, `replaceSchedule`, `finishHost`;
  native calls `exchange`, `detach`, `startHost`, `stopHost`, `drain`.
- UI `attach` returns a JSON string with exactly `v:1`, `bootId`,
  `connectionId`, `filesPath` and `cachePath`. Runtime `context` returns a
  platform map with exactly `v:1`, `bootId`, `filesPath`, `cachePath` and
  `systemScheduling:true`. These projections are constructed separately so
  internal runtime capabilities cannot change the strict UI handshake.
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
- System hosts retain their own references. Start and stop are serialized; a
  stop retains its reference until Dart acknowledges the actual writer and
  checkpoint drain. With no UI, exchange, download or system-host references,
  native requests `drain` and destroys the engine only after acknowledgement.
  Attach during stopping joins that exact stop before starting another engine.
- Startup (30 seconds), drain (60 seconds), unexpected engine restart/detach or
  drain errors retain an unavailable owner. A timeout never authorizes another
  writer. A normal transient account error belongs in Dart state, not `failed`.

## Backup recovery at cold startup

The Dart owner reads the durable backup-maintenance reservation and preference
journal before initializing downloads. Either record keeps a cold owner
reachable and lets native report normal readiness, without opening the offline
directory, publishing its catalog, restoring credentials or reconciling jobs.
System hosts received in this state finish normally. Account snapshot, logout
and QR cancellation remain available; other account, gateway and download RPCs
are unavailable until recovery has been explicitly refreshed.

- `maintenance.status` accepts `{}` and returns exactly
  `{recoveryRequired:bool,persistentBlocked:bool}`. It exposes no capability
  token or permission to release another connection's reservation.
- `maintenance.refresh` has the same empty input and status response. Once an
  external recovery has cleared both durable records, it initializes the same
  manager, confirms repair registration and schedule reconciliation, and starts
  account restoration. Concurrent refreshes share the operation. Ordinary
  admission stays closed until initialization and registration are confirmed;
  refresh never grants a download execution permit.
- Explicit refresh can retry transient registration failures. A failed storage
  initialization stays failed on that manager, preventing a second writer.
  Closing drains any accepted refresh and never initializes a still-cold store.
- The UI requests a refresh before its initial facade reads. Connection/account
  invalidations may also request download pages; the runtime rejects these
  while cold. An explicit UI initialization can retry using the same facades
  and connection after recovery or a transient error.

This is a cold-start recovery gate. It does not drain an already running owner
for a new restore, acquire/release maintenance over RPC, infer orphan ownership
from an old boot ID, or provide the complete import/relink user interface.
An external writer must not establish a new maintenance reservation while
initialization is in progress; live restore requires a separate coordinated
admission and drain boundary.

## System download scheduling

- Android 14/API 34 and newer may use a user-initiated data transfer (UIDT) job
  for an explicit enqueue, resume or retry made while an Activity is visibly
  interactive and the platform permits it. Background reconciliation never
  claims to be a visible UIDT request.
- Older devices, background reconciliation and UIDT fallback use an ordinary
  persisted network-constrained job. It is interruptible and subject to Android
  quotas and scheduling policy. There is no older-version download foreground
  service or WorkManager implementation in this phase.
- A separate persisted periodic network job repairs missing registrations.
  Its configured minimum period is 15 minutes; actual execution is inexact and
  controlled by Android. It cannot bypass a user stop or promise prompt restart.
- Native stores a bounded complete schedule using `AtomicFile`, rejecting an
  older revision or a changed payload under the same revision. Repeated delivery
  repairs a missing registration without replaying user mutation commands.
- The Dart owner checks the complete current committed snapshot, task intent,
  queue identity, account and authorization generation before granting a fresh
  host execution permit. Account restoration alone grants no permit. Paused,
  cancelled, removed and re-created targets cannot borrow an old host.
- A system-reported user STOP persists a block on automatic transfers. API 30+
  also inspects the current process's historical user-requested exit reason.
  Revision growth, restoration and repair cannot clear that block; an explicit
  visible enqueue/resume/retry can clear it. Android force-stop behavior remains
  a platform restriction, not a promise of autonomous restart.
- UIDT uses the standard Android notification template with a launch-app tap.
  Pause and cancel are available in the app; notification actions are not
  implemented. There is no custom notification theme or device visual review.

The scheduling bridge does not add a second native HTTP downloader. Source
wiring and pure JVM/protocol tests do not establish Android no-Activity engine
startup, process-death/reboot recovery, UIDT eligibility, quota behavior, real
notification presentation or real 115 transfer acceptance.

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
behavior without an Activity, AndroidKeyStore migration, or the real Android
scheduler and lifecycle. Test counts and build results must be taken from a
completed checkpoint for the exact source revision.
