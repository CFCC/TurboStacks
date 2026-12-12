#!/usr/bin/env bash
# sync-photos.sh
#
# Triggers a full Immich photo sync pipeline:
#   1. Scan all external libraries via the Immich API
#   2. Wait for the library scan job queue to drain
#   3. Run folder-album-creator (main user)
#   4. Run shared-library sync
#   5. Run folder-album-creator (camper user)
#
# Required environment variables:
#   API_KEY          - Immich API key (admin recommended)
#   IMMICH_URL       - Base URL of the Immich server, e.g. http://localhost:2283
#                      Defaults to http://server:2283 (container-internal name)
#
# Usage:
#   API_KEY=yourkey IMMICH_URL=http://localhost:2283 ./sync-photos.sh

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────

IMMICH_URL="${IMMICH_URL:-http://server:2283}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"   # optional: pass -p flag if needed
DC_FLAGS="${COMPOSE_PROJECT:+-p "$COMPOSE_PROJECT"}"

# Polling: how long to wait between job-status checks, and max total wait time
POLL_INTERVAL=10   # seconds
MAX_WAIT=3600      # seconds (1 hour)

# ── Helpers ───────────────────────────────────────────────────────────────────

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

require_env() {
  [[ -z "${API_KEY:-}" ]] && die "API_KEY environment variable is not set."
  [[ -z "${IMMICH_URL:-}" ]] && die "IMMICH_URL environment variable is not set."
}

immich_get() {
  local path="$1"
  curl -sf \
    -H "x-api-key: ${API_KEY}" \
    -H "Accept: application/json" \
    "${IMMICH_URL}/api${path}"
}

immich_post() {
  local path="$1"
  curl -sf -X POST \
    -H "x-api-key: ${API_KEY}" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    "${IMMICH_URL}/api${path}"
}

dc_exec() {
  # Run a command in a container. $1 = service name, rest = command.
  local svc="$1"; shift
  # shellcheck disable=SC2086
  docker compose ${DC_FLAGS} exec -T "$svc" "$@"
}

# ── Step 1: Trigger library scan ──────────────────────────────────────────────

TARGET_LIBRARY="Tech Focus Photos"

scan_target_library() {
  log "Fetching library list from Immich..."
  local libraries
  libraries="$(immich_get "/libraries")" \
    || die "Failed to fetch libraries. Is IMMICH_URL correct and the server reachable?"

  # Find the ID of the library whose name matches TARGET_LIBRARY.
  # The JSON looks like: [{"id":"...","name":"Tech Focus Photos",...},...]
  # We pull out id/name pairs and match on name.
  local lib_id
  lib_id="$(echo "$libraries" \
    | python3 -c "
import sys, json
libs = json.load(sys.stdin)
match = next((l['id'] for l in libs if l.get('name') == '${TARGET_LIBRARY}'), None)
if not match:
    print('NOT_FOUND')
else:
    print(match)
")"

  if [[ "$lib_id" == "NOT_FOUND" || -z "$lib_id" ]]; then
    die "Could not find a library named '${TARGET_LIBRARY}'. Check the name in Immich and update TARGET_LIBRARY in this script."
  fi

  log "Found '${TARGET_LIBRARY}' (id: $lib_id) — triggering scan..."
  immich_post "/libraries/${lib_id}/scan" \
    || die "Scan request failed for library $lib_id."
  log "Scan queued."
}

# ── Step 2: Wait for library job queue to drain ───────────────────────────────

wait_for_library_scan() {
  log "Waiting for library scan job queue to drain..."
  local elapsed=0

  # Give Immich a moment to register the jobs before we start polling
  sleep 5

  while (( elapsed < MAX_WAIT )); do
    local jobs
    jobs="$(immich_get "/jobs")" \
      || { log "  Warning: could not fetch job status, will retry..."; sleep "$POLL_INTERVAL"; (( elapsed += POLL_INTERVAL )) || true; continue; }

    # The jobs response is a dict keyed by queue name. We look at the "library"
    # queue's active + waiting counts.
    # Immich returns: {"library":{"jobCounts":{"active":N,"waiting":N,...},...},...}
    local active waiting
    active="$(echo "$jobs"  | grep -o '"library":{[^}]*"jobCounts":{[^}]*"active":[0-9]*' | grep -o '"active":[0-9]*' | grep -o '[0-9]*')" || active=0
    waiting="$(echo "$jobs" | grep -o '"library":{[^}]*"jobCounts":{[^}]*"waiting":[0-9]*' | grep -o '"waiting":[0-9]*' | grep -o '[0-9]*')" || waiting=0

    active="${active:-0}"
    waiting="${waiting:-0}"

    local total=$(( active + waiting ))

    if (( total == 0 )); then
      log "Library scan complete (queue drained)."
      return 0
    fi

    log "  Still running... active=$active waiting=$waiting — elapsed ${elapsed}s"
    sleep "$POLL_INTERVAL"
    (( elapsed += POLL_INTERVAL )) || true
  done

  log "Warning: timed out waiting for library scan after ${MAX_WAIT}s. Continuing anyway."
}

# ── Step 3: folder-album-creator (main user) ──────────────────────────────────

run_folder_album_creator() {
  log "Running folder-album-creator (main user)..."
  dc_exec folder-album-creator /bin/sh -c "UNATTENDED=1 /script/immich_auto_album.sh" \
    || die "folder-album-creator failed."
  log "folder-album-creator (main) done."
}

# ── Step 4: shared-library sync ───────────────────────────────────────────────

run_shared_library_sync() {
  log "Running shared-library sync..."
  # The shared-library container exposes a sync endpoint on port 8080.
  # Trigger it via its internal HTTP API (adjust the path if yours differs).
  dc_exec shared-library python -c "
import urllib.request, sys
try:
    resp = urllib.request.urlopen('http://localhost:8080/sync', timeout=300)
    print('Sync response:', resp.status, resp.read().decode())
except Exception as e:
    # Try /run or / if /sync doesn't exist — surface the error for the user
    print('Could not hit /sync:', e, file=sys.stderr)
    sys.exit(1)
" || {
    log "  /sync endpoint not found or failed — trying to run the sync script directly..."
    # Fallback: if the container has a CLI entry point, try it
    dc_exec shared-library python /app/main.py --sync 2>&1 || \
      log "  Warning: shared-library sync may have failed. Check the container logs."
  }
  log "shared-library sync done."
}

# ── Step 5: folder-album-creator (camper user) ────────────────────────────────

run_folder_album_creator_camper() {
  log "Running folder-album-creator (camper user)..."
  dc_exec folder-album-creator-camper /bin/sh -c "UNATTENDED=1 /script/immich_auto_album.sh" \
    || die "folder-album-creator-camper failed."
  log "folder-album-creator (camper) done."
}

# ── Main ──────────────────────────────────────────────────────────────────────

main() {
  log "=== Immich photo sync pipeline starting ==="
  require_env

  scan_target_library
  wait_for_library_scan
  run_folder_album_creator
  run_shared_library_sync
  run_folder_album_creator_camper

  log "=== All done! ==="
}

main "$@"
