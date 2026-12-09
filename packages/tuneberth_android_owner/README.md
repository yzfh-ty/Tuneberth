# Tuneberth Android owner bridge

This plugin hosts one process-local headless account and download engine and
connects it to Android JobScheduler. Dart owns authentication, HTTP, files and
the database; a JobService supplies execution time to that same owner. System
scheduling and coordinated backup maintenance are wired in source. Exact-source
validation checkpoints and Android device acceptance remain separate evidence.

- UI channel: `tuneberth/owner`, methods `attach`, `exchange`, `detach`; callbacks
  `event` and `closed`.
- Runtime channel: `tuneberth/owner_runtime`, methods `context`, `ready`, `active`,
  `failed`, `event`, `installScheduleRepair`, `replaceSchedule`, `finishHost`,
  `setMaintenanceGate`, `rearmSchedule`;
  native calls `exchange`, `detach`, `startHost`, `stopHost`, `drain`.
- UI `attach` returns a JSON string with exactly `v:1`, `bootId`,
  `connectionId`, `filesPath` and `cachePath`. Runtime `context` returns a
  platform map with exactly `v:1`, `bootId`, `filesPath`, `cachePath` and
  `systemScheduling:true`. These projections are constructed separately so
  internal runtime capabilities cannot change the strict UI handshake.
- The root Dart entrypoint must be retained as `tuneberthOwnerMain`.
- Native startup registers only the credentials plugin, legacy secure storage,
  shared preferences, SQLite, the dedicated SAF media storage plugin and the
  runtime bridge. It never uses the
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

## Backup maintenance and recovery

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

- `maintenance.acquire` accepts exactly `{nonce:String}`. The nonce is 1–128
  characters from `A-Z`, `a-z`, `0-9`, `_`, `.`, `:`, `-`. It closes ordinary
  admission synchronously, withdraws execution, closes native host admission,
  and awaits accepted RPCs, account restoration, schedule delivery, actual
  download workers and final manifest/catalog acknowledgements. Only then does
  it persist and return the exact `BackupRestoreMaintenanceLease` projection.
  A same-connection, same-nonce request shares acquisition or confirms its
  existing durable lease. Another connection cannot borrow that capability.
- `maintenance.release` accepts exactly `{lease:...}` and returns the status
  projection above. It validates the current boot, connection and complete
  capability before retiring its reservation. A pending preference journal
  remains blocked. Otherwise it confirms the final store, repairs scheduling,
  forces ordinary delivery and reopens admission. A release whose reply was
  lost can be repeated explicitly; it cannot retire a different reservation.
- `OwnerMaintenanceClient` supplies strict typed status, refresh, acquire and
  release calls. Maintenance bypasses hung or failed ordinary directives but
  retains ordinary request capacity, leaving the two account-revocation slots
  available. It does not automatically replay mutations after a lost reply.
- Transient final manifest/catalog or host-finish failures keep maintenance
  closed. An explicit same-nonce retry must obtain fresh storage/catalog
  confirmation and an actual idempotent native ACK for each retained host ID.
  A failed initialization remains sticky on that manager.
- Connection detach first drains accepted wire work, then retires only that
  connection's exact capability. A delayed restore must validate its retired
  capability again and fails. Detach and close preserve a committed pending
  preference journal; neither infers ownership from an old boot ID.

Native `setMaintenanceGate` accepts exactly `{generation:Int,blocked:Boolean}`
with a monotonically increasing safe-integer generation. A duplicate value at
the same generation is idempotent; stale generations and changed values at the
same generation are rejected. Closing releases queued, unstarted system hosts;
Dart remains responsible for the active host's actual drain. The gate starts
closed for each new owner engine.

`rearmSchedule` accepts exactly `{snapshot:String}` while native admission is
closed. It validates the complete durable schedule and forces ordinary
registration even at the same revision. Opening native admission also reads and
rearms the latest durable schedule before its ACK and before pumping queued
hosts, covering an OS job consumed while the gate was closed. A duplicate open
shares that transition's result. An uncertain open ACK requires a newer close
and explicit recovery. Rearm preserves user STOP and never claims UIDT.

These APIs establish the account/download Owner boundary. A live import still
needs a coordinated UI playback/library writer drain and runtime rebuild. They
do not prove an orphaned capability can be taken over, provide the complete
import/relink interface, or authorize an unrelated writer to establish a new
reservation during Owner initialization. Unknown foreign reservations remain
blocked until exclusive ownership can be established.

Final host shutdown uses `maintenance.retire` with the exact lease. It confirms
capability retirement while keeping native scheduling and ordinary admission
closed, including after a started storage migration fails. Its same-lease
receipt supports explicit retries after a lost reply. This terminal Owner
does not refresh or acquire new work before it drains and exits.

## Download account scope

Download projections carry `bootId`, `authorizationGeneration`, `accountId`
and `accountScopeKnown`. The reader accepts the old three-field identity as an
already confirmed legacy scope; new writers always include the fourth field.
An unknown account is distinct from a confirmed null account after logout.

Before credentials or a profile are restored, the Owner can publish a device
projection at generation zero with an unknown account. Completed local copies
can be inspected and resolved without the profile request succeeding. Device
pause/cancel/remove and quota commands still validate the current boot and
snapshot identity. Cloud cache shortcuts, enqueue, retry and resume require a
confirmed account and positive authorization generation.

The observed generation never moves backwards while an unconfirmed change
withdraws cloud authority. The UI retains the confirmed account binding for
each current boot/generation, including confirmed logout. A first unknown scope
may become confirmed; an unknown transition cannot replace an already confirmed
account at the same generation. The native maintenance-open acknowledgement
opens admission independently of profile restoration; it never authorizes a
cloud transfer or restores a paused/cancelled intent.

`downloads.verifyMedia` is a separate read-only proof request with exactly
`{track,expected}`. It accepts only a currently confirmed completed independent
offline entry and reads the complete expected bytes and SHA-1 through the actual
manager/store. The observation is bound to the current connection, locator and
store/grant scope; a relink recheck makes another complete read. Unknown account
scope does not prevent device-local verification. This request does not enter
the download mutation ledger or create a portable media permission. Detach and
graph retirement withdraw and drain the accepted reader before closing its
storage owner.

## Device offline storage

The shared UI connection also exposes a typed `OwnerStorageClient`. Device
storage settings are separate from portable preferences and account authority.
The private control directory continues to own the download manifest and resume
bodies; verified completed audio may live in a managed SAF directory.

- `storage.snapshot` and `storage.refresh` accept `{}`. Their complete snapshot
  includes boot/revision/generation, active destination, pending plan, health,
  retained stores and the durable `recoveryRequired` flag. Health can report
  maintenance fencing independently of an unfinished storage migration.
- `storage.plan` and `storage.cancel` require the expected boot, revision and
  storage generation plus a unique command ID. Selecting a destination saves
  a plan; it does not interrupt the current store. A started migration cannot
  be cancelled as an unstarted plan.
- `storage.apply` additionally requires the exact database maintenance lease
  and plan ID. The UI process first drains and retires its entire old graph;
  the Owner validates its actual lease before copying any media. A persistent
  started flag fences ordinary downloads and scheduling after failure or
  process restart until the same migration completes.
- Migration journals retain target ownership and confirmed phases across
  references, catalog and active configuration commits. The process host
  retries by refreshing the snapshot under the same lease and checking the
  original plan. A lost final reply can be confirmed only by the exact target
  and generation; it cannot apply a replacement plan.
- `storage.reauthorize` uses the same plan, exact lease and current revision.
  The user selects the original source/target trees again; native ownership
  and root identities must match. Only their renewed persistent grant times
  are bound on this device. The original migration journal remains intact,
  and copied documents still require full ownership and content verification.
- Directory migration preserves task intent and stable offline track IDs.
  Playback and downloads remain paused while a new graph is prepared. Old
  audio is retained; writes and deletes use native ownership proofs and wait
  for actual document readers to retire.

The headless whitelist registers `AndroidSafMediaStorePlugin`, which has no
Activity or playback dependency. The ordinary UI SAF library plugin owns the
picker and playback leases. Protocol and device verification details are in
[the SAF plugin README](../tuneberth_android_saf/README.md).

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
