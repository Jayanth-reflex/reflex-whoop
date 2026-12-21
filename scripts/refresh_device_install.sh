#!/bin/bash
#
# Rebuild ReflexWhoop and reinstall it on the iPhone, so a free Apple ID build
# never reaches its seven-day expiry.
#
# A free (Personal Team) provisioning profile lasts seven days. When it lapses the
# app stops launching, though its data survives on disk. Reinstalling a freshly
# signed build of the same bundle ID with the same certificate is an upgrade
# install: iOS keeps the container, so the archive comes through untouched.
#
# "Freshly signed" has to be checked, not assumed. Xcode reuses a cached profile
# for as long as it is valid, so a rebuild on day five can carry a profile that
# still dies on day seven. After building, the script reads the profile it
# embedded; if that won't outlast the next refresh, it clears this app's cached
# profiles — which makes Xcode mint a new one — and builds again.
#
# The archive is the one thing here that cannot be recreated, so the app's
# Documents directory is copied off the phone before anything is installed over
# it. Backups live outside the repository and are never committed.
#
# Usage:
#   scripts/refresh_device_install.sh              # refresh now
#   scripts/refresh_device_install.sh --if-due     # only if the last one has aged out
#   scripts/refresh_device_install.sh --device NAME|UDID
#   scripts/refresh_device_install.sh --no-backup  # skip the container copy
#
# Environment:
#   REFLEXWHOOP_DEVICE        device name or UDID, same as --device
#   REFLEXWHOOP_STATE_DIR     state, backups and logs (default ~/Library/Application Support/ReflexWhoop)
#   REFLEXWHOOP_REFRESH_DAYS  age at which --if-due acts (default 5)
#   REFLEXWHOOP_KEEP_BACKUPS  backups to retain (default 5)

set -euo pipefail

readonly REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly STATE_DIR="${REFLEXWHOOP_STATE_DIR:-$HOME/Library/Application Support/ReflexWhoop}"
readonly BACKUP_DIR="$STATE_DIR/backups"
readonly STAMP_FILE="$STATE_DIR/last-install"
readonly DERIVED_DATA="$HOME/Library/Caches/ReflexWhoop/DerivedData"
readonly REFRESH_DAYS="${REFLEXWHOOP_REFRESH_DAYS:-5}"
readonly KEEP_BACKUPS="${REFLEXWHOOP_KEEP_BACKUPS:-5}"
readonly DB_FILE="reflexwhoop.sqlite"
readonly PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
# Release, because this is the build that runs all day. Unoptimized, the same work took
# over six times the CPU.
readonly CONFIGURATION=Release
readonly APP="$DERIVED_DATA/Build/Products/$CONFIGURATION-iphoneos/ReflexWhoop.app"
# An install must stay valid past the next scheduled refresh, with a day to spare.
readonly MIN_VALID_SECONDS=$(( (REFRESH_DAYS + 1) * 86400 ))

device="${REFLEXWHOOP_DEVICE:-}"
if_due=0
backup=1

while [ $# -gt 0 ]; do
  case "$1" in
    --device) device="${2:?--device needs a name or UDID}"; shift 2 ;;
    --if-due) if_due=1; shift ;;
    --no-backup) backup=0; shift ;;
    -h|--help) sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's|^# \{0,1\}||'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# launchd has no one to show a failure to, so say it with a notification as well
# as in the log. Quoting matters: the message reaches AppleScript as a string.
notify() {
  local message="${1//\"/}"
  osascript -e "display notification \"$message\" with title \"ReflexWhoop\" subtitle \"Device refresh failed\"" \
    >/dev/null 2>&1 || true
}

fail() { log "FAILED: $*"; notify "$*"; exit 1; }

# The install is due when the last successful one has aged past REFRESH_DAYS, or
# when there has never been one. Checking the age here rather than in launchd's
# schedule means a day the phone was away is retried tomorrow instead of lost.
install_is_due() {
  [ -f "$STAMP_FILE" ] || return 0
  local last now
  last="$(cat "$STAMP_FILE" 2>/dev/null || echo 0)"
  now="$(date +%s)"
  [ $(( (now - last) / 86400 )) -ge "$REFRESH_DAYS" ]
}

# The only physical device devicectl knows about. Simulators carry
# hardwareProperties.reality = "simulated"; a real phone has no such field.
resolve_device() {
  local json
  json="$(mktemp)"
  xcrun devicectl list devices --quiet --json-output "$json" >/dev/null 2>&1 \
    || { rm -f "$json"; return 1; }
  python3 - "$json" <<'PY'
import json, sys
devices = json.load(open(sys.argv[1]))["result"]["devices"]
physical = [d for d in devices
            if d.get("hardwareProperties", {}).get("reality") != "simulated"]
if len(physical) != 1:
    names = ", ".join(d["deviceProperties"].get("name", "?") for d in physical) or "none"
    sys.exit(f"expected exactly one physical device, found {len(physical)}: {names}")
print(physical[0]["hardwareProperties"]["udid"])
PY
  local status=$?
  rm -f "$json"
  return $status
}

bundle_id() {
  xcodebuild -project "$REPO/ReflexWhoop.xcodeproj" -scheme ReflexWhoop \
    -configuration "$CONFIGURATION" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ PRODUCT_BUNDLE_IDENTIFIER = /{print $2; exit}'
}

# Pull the database off the phone to a timestamped folder before installing over it:
# the SQLite file, and the write-ahead log and shared-memory file that go with it,
# since a WAL holds commits the main file hasn't absorbed yet.
#
# Only those three. Documents also holds past exports, which are large and derived
# from the database anyway; copying them would multiply every backup by their size.
#
# A missing -wal or -shm is normal — a cleanly closed database has neither. A missing
# main file is not, and stops the run. The reasons a copy fails are mostly
# indistinguishable from each other (a locked phone and an app that was never installed
# both come back as an error), and guessing wrong means installing over an archive with
# no copy of it. A genuine first install says so with --no-backup.
#
# Note --destination names a file, not a folder, when --source is a file.
back_up_archive() {
  local udid="$1" bundle="$2" destination problem file
  destination="$BACKUP_DIR/$(date '+%Y%m%d-%H%M%S')"
  mkdir -p "$destination"

  copy_out() {
    xcrun devicectl device copy from --device "$udid" \
      --domain-type appDataContainer --domain-identifier "$bundle" \
      --source "Documents/$1" --destination "$destination/$1" --quiet 2>&1 >/dev/null
  }

  if ! problem="$(copy_out "$DB_FILE")"; then
    rm -rf "$destination"
    log "could not copy the archive off the phone:"
    printf '%s\n' "$problem" | sed 's/^/    /'
    fail "not installing over an archive that isn't backed up. Fix the above, or pass --no-backup if the app has never been installed."
  fi

  for file in "$DB_FILE-wal" "$DB_FILE-shm"; do
    copy_out "$file" >/dev/null 2>&1 || true
  done

  log "archive backed up to $destination ($(du -sh "$destination" | cut -f1))"
}

# -allowProvisioningUpdates is what lets Xcode fetch or mint a profile without the
# IDE. Device registration is needed the first time only.
build_app() {
  xcodebuild build \
    -project "$REPO/ReflexWhoop.xcodeproj" \
    -scheme ReflexWhoop \
    -configuration "$CONFIGURATION" \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    -quiet \
    || fail "build failed. Check that the Apple ID is still signed into Xcode → Settings → Accounts."
  [ -d "$APP" ] || fail "built, but $APP is missing."
}

# Expiry of the profile embedded in the built app, as a Unix time. plistlib hands
# back a naive datetime in UTC, so it is pinned to UTC before converting.
profile_expiry() {
  security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | python3 -c '
import plistlib, sys, datetime
expiry = plistlib.loads(sys.stdin.buffer.read())["ExpirationDate"]
print(int(expiry.replace(tzinfo=datetime.timezone.utc).timestamp()))' || echo 0
}

profile_outlasts_next_refresh() {
  [ $(( $(profile_expiry) - $(date +%s) )) -ge "$MIN_VALID_SECONDS" ]
}

# Removes the cached profiles issued for this bundle ID and nothing else — wildcard
# and other apps' profiles are left alone. They are a cache; Xcode issues a new one
# on the next build.
forget_cached_profiles() {
  local bundle="$1" profile removed=0
  [ -d "$PROFILE_DIR" ] || return 0
  for profile in "$PROFILE_DIR"/*.mobileprovision; do
    [ -f "$profile" ] || continue
    if security cms -D -i "$profile" 2>/dev/null | python3 -c '
import plistlib, sys
identifier = plistlib.loads(sys.stdin.buffer.read())["Entitlements"]["application-identifier"]
sys.exit(0 if identifier.split(".", 1)[1] == sys.argv[1] else 1)' "$bundle"; then
      rm -f "$profile"
      removed=$((removed + 1))
    fi
  done
  log "cleared $removed cached profile(s) for $bundle"
}

prune_backups() {
  [ -d "$BACKUP_DIR" ] || return 0
  local stale
  stale="$(ls -1 "$BACKUP_DIR" 2>/dev/null | sort -r | tail -n "+$((KEEP_BACKUPS + 1))")"
  [ -n "$stale" ] || return 0
  while IFS= read -r old; do
    rm -rf "$BACKUP_DIR/$old"
    log "pruned old backup $old"
  done <<< "$stale"
}

main() {
  mkdir -p "$STATE_DIR" "$BACKUP_DIR"

  if [ "$if_due" -eq 1 ] && ! install_is_due; then
    log "last install is under $REFRESH_DAYS days old; nothing to do"
    exit 0
  fi

  if [ -z "$device" ]; then
    device="$(resolve_device)" || fail "no iPhone found. Plug it in, unlock it, and trust this Mac."
  fi

  local bundle
  bundle="$(bundle_id)"
  [ -n "$bundle" ] || fail "could not read PRODUCT_BUNDLE_IDENTIFIER from the project."
  log "device $device, bundle $bundle"

  if [ "$backup" -eq 1 ]; then
    back_up_archive "$device" "$bundle"
  fi

  log "building…"
  build_app
  if ! profile_outlasts_next_refresh; then
    log "Xcode reused a profile that expires $(date -r "$(profile_expiry)" '+%d %b %H:%M'); asking for a new one"
    forget_cached_profiles "$bundle"
    build_app
    profile_outlasts_next_refresh \
      || fail "Xcode did not issue a fresh profile; this build would lapse before the next refresh."
  fi

  log "installing…"
  local problem
  if ! problem="$(xcrun devicectl device install app --device "$device" "$APP" --quiet 2>&1 >/dev/null)"; then
    printf '%s\n' "$problem" | sed 's/^/    /'
    fail "install failed — see above. A locked phone is the usual cause."
  fi

  date +%s > "$STAMP_FILE"
  prune_backups
  log "installed. This build runs until $(date -r "$(profile_expiry)" '+%d %b %H:%M'); next refresh due in $REFRESH_DAYS days."
}

main "$@"
