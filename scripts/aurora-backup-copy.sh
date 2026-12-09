#!/usr/bin/env bash
# Second copy of the pi4 restic repos on the Aurora's disk (doc 17 #4 follow-up).
# Reads from pi4 over Tailscale (append-only server allows reads); writes ~/backups/restic/<job>.
# Usage: scripts/aurora-backup-copy.sh [k3s|pg|kuma ...]   (default: all three)
# Secrets come from SOPS into env vars only — never printed, never in ps args, never on disk.
set -euo pipefail
cd "$(dirname "$0")/.."

ADDRESS=100.104.110.45              # pi4 Tailscale IP (REST server listens only here)
DEST_ROOT="${HOME}/backups/restic"
JOBS=("$@"); [[ ${#JOBS[@]} -eq 0 ]] && JOBS=(k3s pg kuma)

secret() { sops decrypt --extract "[\"stringData\"][\"$1\"]" secrets/hosts/backup.sops.yaml; }

umask 077
mkdir -p "$DEST_ROOT"

for job in "${JOBS[@]}"; do
  echo "== ${job}"
  export RESTIC_FROM_REPOSITORY="rest:http://${ADDRESS}:8000/${job}/"
  export RESTIC_REST_USERNAME="${job}"
  export RESTIC_REST_PASSWORD; RESTIC_REST_PASSWORD="$(secret "${job}-rest-password")"
  export RESTIC_FROM_PASSWORD; RESTIC_FROM_PASSWORD="$(secret "${job}-restic-password")"
  export RESTIC_PASSWORD="${RESTIC_FROM_PASSWORD}"   # local copy uses the same repo password
  export RESTIC_REPOSITORY="${DEST_ROOT}/${job}"

  if [[ ! -f "${RESTIC_REPOSITORY}/config" ]]; then
    echo "   first run: creating local repo with the same chunker params (dedup stays efficient)"
    restic init --copy-chunker-params
  fi

  restic copy
  restic check

  src=$(restic -r "${RESTIC_FROM_REPOSITORY}" snapshots --json | jq length)
  dst=$(restic snapshots --json | jq length)
  echo "   snapshots: pi4=${src}  aurora=${dst}"
  if (( dst < src )); then echo "   FAIL: aurora copy has fewer snapshots than pi4"; exit 1; fi
  date -Iseconds > "${DEST_ROOT}/.last-success-${job}"

  unset RESTIC_FROM_REPOSITORY RESTIC_REST_USERNAME RESTIC_REST_PASSWORD \
        RESTIC_FROM_PASSWORD RESTIC_PASSWORD RESTIC_REPOSITORY
done
echo "OK: ${JOBS[*]} copied to ${DEST_ROOT}"
