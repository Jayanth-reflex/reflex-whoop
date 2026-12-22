# Decisions

Choices that aren't obvious from the code, and why. The larger decision to make the
archive source-neutral is [ADR-001](ADR-001-data-sovereignty.md); how the system fits
together is [ARCHITECTURE.md](ARCHITECTURE.md).

## Build and platform

### A Ruby generator instead of xcodegen or tuist

`scripts/generate_project.rb` builds `ReflexWhoop.xcodeproj` from the files on disk with
the `xcodeproj` gem, which installs with `gem install --user-install` and needs no
Homebrew or sudo. Re-run it after adding or removing a file; never hand-edit the
project. UUIDs are derived from the project's contents (two passes of
`predictabilize_uuids`), so regenerating an unchanged tree writes an identical file.

### Signing comes from a git-ignored xcconfig

`xcodebuild` can only sign a device build non-interactively with `DEVELOPMENT_TEAM`
set, but a team ID identifies one person's developer account and has no place in a
public repository. The generated project sets neither the team nor a literal bundle
ID. Both come from `Config/Signing.xcconfig`, applied at the project level, which
optionally includes `Config/Signing.local.xcconfig`: git-ignored, one line per
developer. Xcode and `xcodebuild` read it the same way, and regenerating the project
never disturbs it. Without it, Simulator builds and tests still work.

A fork also sets `REFLEXWHOOP_BUNDLE_ID` there, because a bundle ID can belong to
only one team.

Xcode's own stored Apple ID login can expire silently ("The login details were
rejected", or "No Accounts"). The fix is removing and re-adding the account in Xcode →
Settings → Accounts; it needs the password interactively and can't be scripted.

### A daily launchd check, not a weekly alarm

A free Apple ID's provisioning profile lasts seven days; after that the app won't
launch, though its container survives. `scripts/refresh_device_install.sh` rebuilds
with `-allowProvisioningUpdates`, which mints a fresh profile, and reinstalls over the
existing app. Same bundle ID and same certificate make that an upgrade install, so the
archive comes through untouched.

The launchd agent runs daily and the script decides whether five days have passed,
rather than launchd firing every six days. An alarm that lands while the phone is
elsewhere is a missed week; a daily check just tries again tomorrow, still inside the
window. Last-install time, backups and logs live under
`~/Library/Application Support/ReflexWhoop` and `~/Library/Logs/ReflexWhoop`, outside
the repository — the generated plist holds a local path, so it isn't committed either.

It installs a Release build. Reading the longest recording back took 23.6 s of CPU in
Debug and 3.6 s in Release, and this build records all day.

A rebuild doesn't necessarily carry a new profile: Xcode reuses a cached one while it
is valid, so a refresh on day five could install a build that still lapses on day
seven. The script reads the profile it just embedded, and if that won't outlast the
next refresh by a day it removes this app's cached profiles from
`~/Library/Developer/Xcode/UserData/Provisioning Profiles` and builds again; Xcode
then mints a new one. If it still doesn't, the run fails rather than installing a
build that will lapse.

The database is copied off the phone before each install. The upgrade-install
guarantee is Apple's, not ours, and the archive is the one thing here that can't be
rebuilt. Only the SQLite file, its write-ahead log and its shared-memory file: past
exports also live in `Documents`, and they are large and derived. A copy that fails
stops the run, because a locked phone and an app that was never installed report the
same error, and guessing wrong means installing over an archive with no copy of it.

The checkout has to live somewhere a launchd agent can read. A user agent holds no TCC
grant and can't be prompted for one, so under `~/Desktop`, `~/Documents` or
`~/Downloads` it fails with `Operation not permitted` before `xcodebuild` even starts —
while the same script run from a terminal succeeds, because the terminal has a grant.
`~/Developer` is fine.

### Each band frame is exported once, and a new export replaces the old

An export on the phone came to 1.55 GB, 1.4 GB of it band files, for 72 MB of band
data. The exporter gave a session with no `ended_at` the window "from its start
onward", and 18 of 61 sessions had been killed before they could close, so each of those
re-dumped every frame recorded after it. It now partitions frames by
`BleNormalizer.sessionWindows`, the definition the normalizer decodes by: a session with
no end owns frames up to the next session's start. Frames in no window go to
`unassigned.bin` rather than being dropped. The same data exports as about 115 MB, in
one streamed pass over the inbox instead of a scan per session with each file built in
memory.

Exports also piled up: four copies filled 1.6 GB. The archive is append-only, so the
newest export holds everything an older one did, and a finished export now removes the
ones before it — only after it is complete, so a failed export never leaves no copy.
The export sheet says so before the button is pressed.

### The inbox indexes what is looked up, and frames are written in batches

On the phone the database was 217 MB for 72 MB of band data. `idx_inbox_source_kind`
(48 MB) indexed `'ble'` plus a UUID string for every frame and served no query that
runs; `idx_inbox_undecoded` (13 MB) indexed every row when only the few undecoded are
looked up. Migration v4 replaces them with a partial `idx_inbox_pending` (41 KB) and
`idx_inbox_received` (11 MB), which gives a session's frames an access path instead of
a scan of the whole, daily-growing inbox. No row changes; a test upgrades a populated
v3 file and compares every row. The freed pages return to the phone at the first
`compact()`, a full VACUUM run by `DatabaseMaintenance` on the charger — never on
launch, where a multi-second rewrite would risk the watchdog.

Each band frame used to be its own transaction, and iOS reported the app dirtying
1,073 MB of flash in 6.4 hours. Measured on a copy of the phone's database, a commit
per frame writes 19 KB to the WAL for an 83-byte frame; `InboxWriteBuffer` batches for
up to 10 seconds, about 2 KB a frame. Past 10 s the savings flatten, and the window is
what a hard kill can lose, so the buffer is also flushed on stop and on backgrounding.
Batches chain, so frames keep arrival order, and a failed batch is counted into the
session's `dropped_count` instead of vanishing behind `try?`.

### Storage in Documents, not Application Support

`UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` expose only
`Documents/` in Files and over a Finder cable. A free Apple ID has no iCloud
entitlement, so this is the export path available.

## Database

### `Database` vs `GRDB.Database`

The app's `Database` class and GRDB's connection type share a name. Inside the app
module an unqualified `Database` resolves to the app's type, so every migration
helper, DAO and `ChunkStore` function must spell GRDB's as `GRDB.Database`; the test
target gets an ambiguity error instead. Get it wrong and the compiler reports
something misleading ("value of type 'Database' has no member 'create'").

### `PRAGMA auto_vacuum` is set outside `prepareDatabase`

`prepareDatabase` runs for every connection `DatabasePool` opens, including read-only
readers. `auto_vacuum` rewrites the header and fails on a reader with "attempt to
write a readonly database", intermittently, depending on which connection opens
first. It's set once in an explicit write in `Database.init`.

### The content-hash skip is per record, not per inbox row

An inbox row is never processed twice, but the same record can arrive in two rows
(today's sync and next week's 7-day lookback). `RecordDAO.upsert` hashes the fields
that matter and skips an unchanged record, which makes the lookback nearly free.

### `ApiNormalizer.processPending` re-sweeps until stable

Rows are processed in arrival order, which usually but not always matches dependency
order (profile before body measurement). One call re-sweeps, up to five rounds, while
a round makes progress and rows remain deferred.
`testBodyMeasurementDefersUntilProfileExistsThenSelfHealsOnNextPass` covers it.

### `sync_log.records_upserted` counts pages, not records

It increments once per inbox page that changed something. "14 requests, 13 upserted"
after a backfill that wrote 243 rows is correct; per-table counts are the
record-level check.

## WHOOP API

### `offline` isn't a Developer Dashboard checkbox

The dashboard lists six scopes and no `offline`. The app requests it in the authorize
URL anyway, and WHOOP returns a refresh token, so it's a request-time modifier rather
than a per-app registration.

### Responses are not cached

`URLSession.shared` kept its own copy of each WHOOP response in `Library/Caches`: about 50
files of health data the inbox already holds. `URLSession.whoop` has no cache, and
`DatabaseMaintenance` clears what earlier builds left.

### Token requests use `client_secret_post`

`WhoopAuth` sends `client_id` and `client_secret` in the form body rather than an
HTTP Basic header. WHOOP doesn't document which it expects; the body worked on the
first live test. If WHOOP starts rejecting it, switch `WhoopAuth.postTokenRequest` to
Basic auth first.

### An actor is not enough to serialize the token refresh

WHOOP rotates the refresh token on every use, so a second refresh that overlaps the
first spends a token the first already invalidated. `WhoopAuth` was made an `actor`
for exactly this reason, and it does not work: an actor releases its executor at
every `await`, so while the first caller is suspended inside `URLSession` a second
walks straight through the expiry check and sends the same token again. The phone's
`sync_log` has it — two runs starting in the same second, one succeeding with six
requests, the other failing `Token exchange failed (400): invalid_request`.

Every refresh now goes through `refreshOnce()`, which keeps the one in-flight
`Task` for later callers to await. Storing the task and awaiting it are reached with
no `await` between them, so no caller can slip in and start a second request.
`WhoopAuthRefreshTests` drives four concurrent refreshes through a stubbed session
and asserts WHOOP is called once; before the change it was called four times.

It is not recoverable. The next morning three syncs started in the same second —
foreground, pull and manual — and none got a token back: two `400 invalid_request`,
one `500 server_error`. The stored refresh token was spent and nothing had replaced
it, so every sync for the next ten hours failed the same way until a re-login.

### Foreground sync checks `auth.isSignedIn()` directly

Not the cached `isSignedIn` property. The `.task` that syncs on foreground and the one
that refreshes sign-in state have no ordering guarantee, so reading the cached value
could skip the first sync after launch.

## Analysis

### A baseline excludes the day it scores

`BaselineEngine` uses the days strictly before the target day. Including it would let
an extreme value pull its own baseline toward itself and mute the deviation.

### Correlations recompute the whole history every run

A personal history is a few hundred days, so a full recompute takes milliseconds, and
it can't get incremental invalidation subtly wrong.

### Normal ranges use the 60-day window

Every range the app draws is the 60-day mean ± 1 SD, and "unusual" is |z| ≥ 2. Both
constants come from `AnomalyEngine`, so a reading can't look normal on one screen and
appear in Unusual days on another. `ReadingStatusTests` pins the link.

### A day flagged for possible illness is never a day to push

`RecoveryBand.verdict(illnessFlagged:)` says to keep today easy whenever an illness
flag was raised, whatever the recovery score.

### Readiness hidden until sleep debt is rebuilt

Readiness appears on no screen. `ReadinessEngine` still computes it and the MCP server
still exposes it, but one of its four inputs is wrong.

WHOOP's `sleep_needed.need_from_sleep_debt_milli` is the extra sleep WHOOP attributes
to debt, and WHOOP caps it: raw sleep pages return exactly 7,668,000 ms (2 h 7.8 min)
on 55 of 68 nights. `DailyMetricsBuilder` copies it into `daily_metrics.sleep_debt_milli`
as if it were debt owed, and `ReadinessEngine` zeroes the component at a fixed 2 h,
below the cap, so the component scores zero on every capped night. It is WHOOP's value
as sent, not an ingestion bug. Measured directly (need = baseline + strain + nap need,
against light + deep + REM sleep), the real seven-night deficit over the same period
is 12–21 h.

Restore readiness when all of these hold:

- Debt is the app's own rolling seven-night deficit, grouped by `cycle_id`.
- It is scored on an absolute scale: 0 h scores 100, 14 h or more scores 0.
- Nothing presents the capped WHOOP term as debt.
- A fixture with capped nights proves the component no longer saturates.

### Days are shown as the morning they belong to

`RecordDAO.dayString(for:)` keys a day by the UTC date its cycle started, ignoring
`timezone_offset`, and a cycle starts when its night's sleep does. For anyone who
falls asleep before midnight UTC (every night in India) that key is the evening
before the morning the scores belong to. The key stays, since every engine joins on
it; only what's shown changes:

- `DayDates` shows a day as the local date its main sleep ended, the same sleep
  `DailyMetricsBuilder` scores the day from. A day with no sleep keeps its key's date.
- Strain reads "so far" while the day's cycle has no end, not by comparing dates.
- "Last night" means a sleep that ended today; anything older is "Latest sleep".

### Skin temperature leads with its change from normal

WHOOP sends an absolute reading (33.9 °C), but the number varies far more between
people than night to night, so the WHOOP app shows the change from baseline. The app
leads with the difference from that day's 60-day mean, with the reading beside it. A
night without a normal range shows the reading alone rather than a difference made up
from too little history.

The Temperature setting in Archive is Automatic (the iPhone's temperature unit, which
can differ from its region), Celsius or Fahrenheit. Stored values, exports and every
calculation stay in Celsius; only display converts. A difference converts by
converting both ends, so Fahrenheit's 32° offset cancels.

## Band

### The inbox queries name their index

The inbox holds nearly a million band frames and only a handful are ever undecoded,
which is what `idx_inbox_pending` is for. SQLite keeps no statistics here, so it can
prefer a path that walks nearly every row: that once held a full core until iOS killed
the app for CPU use (`cpu_resource_fatal`, twice). The queries say `INDEXED BY` rather
than nudging the planner: SQLite's own guidance is that it exists to make a plan change
fail loudly. `BleNormalizerTests.testInboxQueriesSeekTheirIndexes` asserts each plan.

### Reading a recording back streams it, off the main actor

Every launch and every stop re-reads any session with new frames, whole, because
`ChunkStore` overwrites a bucket rather than merging into it. For the longest recording
(143,000 frames, 21 hours) that took 3.6 s of a Mac core and 69 MB, and on stop it ran on
the main actor. It now takes 1.5 s and 14 MB, measured on a copy of the phone's database:

- Rows come from a cursor in `idx_inbox_received` order. `ORDER BY seq` made SQLite sort
  the session, payloads included, in memory before returning the first row.
- Only undecoded rows are marked, in one statement. Marking the whole session again
  rewrote every one of its rows each time a frame was added.
- CRC-32 uses a table instead of eight steps a byte.
- Each session is its own transaction, so a live recording can write between them.

### The live chart keeps a reading every five seconds

The band sends about one reading a second and the chart holds 20 minutes, so each reading
laid out some 2,400 marks again, even with the app in the background on the Band tab. At
150 points tall the difference between 1,200 and 240 readings can't be seen. The current
number is its own view, so it can change every second without touching the chart.

### The recorder updates the screen only while someone can see it

SwiftUI lays out changed views even when the app is in the background. Left on the Band
tab, the app spent 4% of a core there around the clock, because each frame changed a count
that screen read. `SpikeRecorder` counts into a private `BandSignal` and copies it to the
observed one every five seconds, and only while the app is on screen. The session row in
the database is written from the private count, so it is always exact.

The current heart rate doesn't animate either. iOS draws `.numericText` digits with a blur
on the CPU, and at this size, a reading a second, that took 36% of a core on an iPhone 14.

### Motion and optical streams are not requested

Each connection used to ask for them. In 958,000 frames recorded since, the band sent no
motion or optical packet, so the requests could only cost it battery. Beat intervals don't
depend on them: thousands arrived before the first such request was ever sent. The opcodes
stay on the allowlist, which says what is safe to send, not what is sent.

### HRV from the band is its own figure

`session_metrics.rmssd_milli` comes from `BeatVariability`, over a whole recording. On the
four nights where band records covered at least 90% of WHOOP's sleep window, the same
calculation limited to sleep put the nights in the same order as WHOOP's figure but read
about 13% lower. Four nights is too few to correct for, and a
correction would be made up, so the two are never merged: `daily_metrics` keeps WHOOP's.

### Recording from the band is one setting

Keep recording is the only way to record. On, `AppContainer` holds one app-lifetime
`SpikeRecorder` that reconnects by itself and survives backgrounding; off, there is no
recorder. The earlier one-off session did the same with less resilience, so it was
removed rather than kept as a second path. The Bluetooth permission prompt therefore
appears when someone turns recording on, never at launch.
