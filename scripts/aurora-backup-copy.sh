#!/usr/bin/env bash
# Second copy of the pi4 restic repos on the Aurora's disk (doc 17 #4 follow-up).
# Reads from pi4 over Tailscale (append-only server allows reads); writes ~/backups/restic/<job>.
# Usage: scripts/aurora-backup-copy.sh [k3s|pg|kuma|lake ...]   (default: all four)
# Secrets come from SOPS into env vars only — never printed, never in ps args, never on disk.
# After a full run (all four jobs) it sends a heartbeat to the Kuma push monitor "aurora-copy"
# (group backup, 8-day heartbeat because the Aurora is often off). Token: aurora-copy-push-token
# in secrets/hosts/backup.sops.yaml. A partial run (named jobs) sends none.
set -euo pipefail
cd "$(dirname "$0")/.."

ADDRESS=100.104.110.45              # pi4 Tailscale IP (REST server listens only here)
DEST_ROOT="${HOME}/backups/restic"
KUMA_URL=https://kuma.tail5d6999.ts.net   # Kuma via the Tailscale operator (tag:dev -> tag:lab-ui:443)
JOBS=("$@"); FULL=0; [[ ${#JOBS[@]} -eq 0 ]] && JOBS=(k3s pg kuma lake) && FULL=1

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

# Heartbeat. The copy itself succeeded, so a failed push only warns; Kuma alerts if pushes stop arriving.
if (( FULL )); then
  if token=$(secret aurora-copy-push-token 2>/dev/null) && [[ -n $token ]]; then
    # Through stdin (curl -K -), so the token is not in ps.
    if curl -fsS -m 20 --retry 5 --retry-all-errors -o /dev/null -K - \
         <<<"url = \"${KUMA_URL}/api/push/${token}?status=up&msg=OK\""; then
      echo "   Kuma heartbeat sent"
    else
      echo "   WARN: Kuma heartbeat failed (copy is fine)" >&2
    fi
    unset token
  else
    echo "   WARN: no aurora-copy-push-token in secrets/hosts/backup.sops.yaml — no heartbeat" >&2
  fi
fi
