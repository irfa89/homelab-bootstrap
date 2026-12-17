#!/usr/bin/env bash
# lake-drill.sh — build the lakehouse in Docker on the Aurora and restore a backup into it. Never writes to the cluster.
#   scripts/lake-drill.sh rehearsal   BEFORE a push: throwaway passwords and data; write, back up, destroy, restore, compare
#   scripts/lake-drill.sh restore     the restore test: last night's real backups from pi4, compared with the live lake
# Both use the images and config files in gitops/manifests/. Prints no secrets. Exits 1 if a check fails.
set -euo pipefail
umask 077
die() { echo "FAIL  $*" >&2; exit 1; }
ok()  { echo "OK    $*"; }
cd "$(dirname "$0")/.."
mode=${1:-}
[[ $mode == rehearsal || $mode == restore ]] || { sed -n '2,5p' "$0"; exit 2; }
for t in docker jq openssl; do command -v "$t" >/dev/null || die "$t not found"; done

# The image versions are read from the manifests, so the drill always tests what Argo CD deploys.
image() { # image <file> <name>
  local i; i=$(awk -v n="$2" '$1 == "image:" && index($2, n) {print $2; exit}' "gitops/manifests/$1")
  [[ -n $i ]] || die "no image $2 in $1"; echo "$i"
}
GARAGE_IMAGE=$(image garage/garage.yaml garage); PYTHON_IMAGE=$(image garage/garage.yaml python)
LAKEKEEPER_IMAGE=$(image lakekeeper/lakekeeper.yaml lakekeeper); NGINX_IMAGE=$(image lakekeeper/lakekeeper-read.yaml nginx)
RCLONE_IMAGE=$(image lake-backup/lake-backup.yaml rclone)
DRILL_UID=$(id -u)
mkdir -p "$HOME/.cache"
DRILL_DIR=$(mktemp -d "$HOME/.cache/lake-drill.XXXXXX")
export GARAGE_IMAGE PYTHON_IMAGE LAKEKEEPER_IMAGE NGINX_IMAGE RCLONE_IMAGE DRILL_UID DRILL_DIR

rnd() { openssl rand -hex "$1"; }
DB_PASSWORD=$(rnd 16); GARAGE_RPC_SECRET=$(rnd 32); GARAGE_ADMIN_TOKEN=$(rnd 32)
if [[ $mode == rehearsal ]]; then
  ENCRYPTION_KEY=$(rnd 32)
  for k in LAKEKEEPER WRITER READER BACKUP; do
    declare "${k}_KEY_ID=GK$(rnd 12)" "${k}_SECRET_KEY=$(rnd 32)"
  done
else
  for t in restic sops tailscale kubectl; do command -v "$t" >/dev/null || die "$t not found"; done
  # The restored catalog holds Lakekeeper's Garage key, encrypted with encryption-key: both must be the real ones.
  real=$(sops decrypt secrets/lakehouse.sops.yaml | kubectl create --dry-run=client -o json -f - \
    | jq -cs '[.[] | {(.metadata.name): (((.data // {}) | map_values(@base64d)) + (.stringData // {}))}] | add') || die "Cannot read secrets/lakehouse.sops.yaml"
  get() { jq -er --arg s "$1" --arg k "$2" '.[$s][$k]' <<<"$real"; }
  ENCRYPTION_KEY=$(get lakekeeper encryption-key)
  for k in LAKEKEEPER WRITER READER BACKUP; do
    declare "${k}_KEY_ID=$(get lake-keys "${k}_KEY_ID")" "${k}_SECRET_KEY=$(get lake-keys "${k}_SECRET_KEY")"
  done
fi
export DB_PASSWORD GARAGE_RPC_SECRET GARAGE_ADMIN_TOKEN ENCRYPTION_KEY
export LAKEKEEPER_KEY_ID LAKEKEEPER_SECRET_KEY WRITER_KEY_ID WRITER_SECRET_KEY READER_KEY_ID READER_SECRET_KEY BACKUP_KEY_ID BACKUP_SECRET_KEY

dc() { docker compose -f lakehouse/drill/compose.yaml "$@"; }
finish() {
  local rc=$?
  if (( rc )); then echo "--- last log lines"; dc logs --no-color --tail 15 garage postgres migrate lakekeeper lakekeeper-read 2>/dev/null || true; fi
  dc down -v --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$DRILL_DIR"
  exit "$rc"
}
trap finish EXIT
job() { dc run --rm -T --no-deps "$@"; }
tools() { # tools reader|writer <lake.py arguments>
  local who=$1 door=lakekeeper-read; shift
  if [[ $who == writer ]]; then
    S3_KEY=$WRITER_KEY_ID S3_SECRET=$WRITER_SECRET_KEY door=lakekeeper
  else
    S3_KEY=$READER_KEY_ID S3_SECRET=$READER_SECRET_KEY
  fi
  CATALOG_URL=http://$door.lakehouse.svc.cluster.local:8181/catalog
  export S3_KEY S3_SECRET CATALOG_URL
  job tools "$@"
}
copy() { # copy <key name> <from> <to>
  local id=${1}_KEY_ID secret=${1}_SECRET_KEY
  COPY_KEY_ID=${!id} COPY_SECRET_KEY=${!secret} job copy copy "$2" "$3" --use-server-modtime --retries 5 --stats-one-line
}

start_storage() {
  job volume
  dc up -d --no-deps garage
  job garage-setup
}
start_catalog() { # start_catalog [dump file]
  dc up -d --no-deps postgres
  for try in {1..60}; do dc exec -T postgres pg_isready -q -h 127.0.0.1 -U postgres && break; [[ $try -lt 60 ]] || die "Postgres did not start"; sleep 1; done
  dc exec -T postgres psql -q -U postgres -v ON_ERROR_STOP=1 >/dev/null <<SQL
create role lakekeeper login password '$DB_PASSWORD';
create database lakekeeper owner lakekeeper;
SQL
  if [[ -n ${1:-} ]]; then
    dc exec -T postgres pg_restore -U postgres --exit-on-error --no-owner --no-acl --no-comments --role=lakekeeper -d lakekeeper < "$1" \
      || die "the catalog could not be restored"
    ok "catalog restored into an empty database"
  fi
  job migrate >/dev/null || die "lakekeeper migrate failed"
  dc up -d --no-deps lakekeeper
  job lakekeeper-setup
  dc up -d --no-deps lakekeeper-read
  for try in {1..30}; do job --entrypoint python tools -c "import urllib.request as u; u.urlopen('http://lakekeeper-read.lakehouse.svc.cluster.local:8181/ready', timeout=3)" 2>/dev/null && break
    [[ $try -lt 30 ]] || die "the read-only door did not start"; sleep 1; done
}

dc down -v --remove-orphans >/dev/null 2>&1 || true
docker build -q -t lake-tools lakehouse/tools >/dev/null || die "could not build lake-tools"
mkdir "$DRILL_DIR/files"
chmod 711 "$DRILL_DIR"      # the tools container reads state.json in it; nothing else is readable

if [[ $mode == rehearsal ]]; then
  echo "== 1. Build it, as the cluster would"
  start_storage; start_catalog
  job garage-setup >/dev/null || die "garage-setup fails the second time"
  job lakekeeper-setup >/dev/null || die "lakekeeper-setup fails the second time"
  ok "both setup scripts can run again"
  tools writer canary "rehearsal 1"; tools writer canary "rehearsal 2"
  echo "== 2. The read-only door"
  tools reader locked
  echo "== 3. Back up, then destroy everything"
  tools reader state > "$DRILL_DIR/state.json"; chmod 644 "$DRILL_DIR/state.json"
  # Catalog first, files second: the same order as at night.
  dc exec -T postgres pg_dump -U postgres -Fc -Z0 lakekeeper > "$DRILL_DIR/lakekeeper.dump"
  copy BACKUP lake:lake /drill/files
  ok "$(find "$DRILL_DIR/files" -type f | wc -l) files copied with the read-only backup key"
  dc down -v >/dev/null 2>&1
else
  echo "== 1. Fetch last night's backups from pi4"
  secret() { sops decrypt --extract "[\"stringData\"][\"$1\"]" secrets/hosts/backup.sops.yaml; }
  address=$(tailscale ip -4 pi4) || die "Tailscale does not know pi4"
  use_repo() {
    RESTIC_REPOSITORY=rest:http://$address:8000/$1/ RESTIC_REST_USERNAME=$1
    RESTIC_REST_PASSWORD=$(secret "$1-rest-password"); RESTIC_PASSWORD=$(secret "$1-restic-password")
    export RESTIC_REPOSITORY RESTIC_REST_USERNAME RESTIC_REST_PASSWORD RESTIC_PASSWORD
    restic --no-cache snapshots --latest 1 --compact
  }
  use_repo pg;   restic --no-cache dump latest /lakekeeper.dump > "$DRILL_DIR/lakekeeper.dump"
  pg_time=$(restic --no-cache snapshots --latest 1 --json | jq -er '.[-1].time[0:16]')
  use_repo lake; restic --no-cache restore latest --target "$DRILL_DIR/files" >/dev/null
  unset RESTIC_REPOSITORY RESTIC_REST_USERNAME RESTIC_REST_PASSWORD RESTIC_PASSWORD
  ok "catalog dump ($pg_time) and $(find "$DRILL_DIR/files" -type f | wc -l) files"
fi

echo "== Restore into an empty lakehouse"
start_storage
copy WRITER /drill/files lake:lake
start_catalog "$DRILL_DIR/lakekeeper.dump"
if [[ $mode == rehearsal ]]; then
  echo "== Compare with the original"
  tools reader compare /drill/state.json
else
  echo "== Every table opens in the restored copy"
  tools reader state > "$DRILL_DIR/state.json"; chmod 644 "$DRILL_DIR/state.json"
  tools reader compare /drill/state.json
  echo "== The live lake has the same rows at the same versions"
  scripts/lake.sh compare "$DRILL_DIR/state.json"
fi
echo "Lake drill passed: $mode"
