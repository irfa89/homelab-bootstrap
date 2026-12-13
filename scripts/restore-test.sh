#!/usr/bin/env bash
# restore-test.sh [k3s] [kuma] [pg] — prove that the newest backups can be restored. Run on the Aurora; all by default.
#   k3s  restores the state files to a temporary folder in RAM and checks them. Works without the cluster.
#   kuma restores Uptime Kuma's data to the same folder and checks the database. Works without the cluster.
#   pg   restores app and litellm into new databases restore_test_*, compares them with the live ones,
#        and drops them again. Never writes to a live database.
# Uses only pi4 and the passwords in SOPS. Prints no secret values. Exits 1 if a check fails.
# By hand, the same way:  restic restore latest --target DIR   (variables: see use_repo)
set -euo pipefail
umask 077
die() { echo "FAIL  $*" >&2; exit 1; }
ok()  { echo "OK    $*"; }

cd "$(dirname "$0")/.."
for t in restic sops tailscale python3; do command -v "$t" >/dev/null || die "$t not found"; done
(( $# )) || set -- k3s kuma pg
for what in "$@"; do [[ $what =~ ^(k3s|kuma|pg)$ ]] || die "usage: restore-test.sh [k3s] [kuma] [pg]"; done

tmp=$(mktemp -d /dev/shm/restore-test.XXXXXX)
created=()
PG=(kubectl -n data exec -i pg-1 -c postgres --)
cleanup() {
  rm -rf "$tmp"
  for db in "${created[@]}"; do
    "${PG[@]}" dropdb -U postgres "$db" </dev/null || echo "Drop it by hand: $db" >&2
  done
}
trap cleanup EXIT

secret() { sops decrypt --extract "[\"stringData\"][\"$1\"]" secrets/hosts/backup.sops.yaml; }
use_repo() { # use_repo <name>: point restic at that repo
  local address
  address=$(tailscale ip -4 pi4) || die "Tailscale does not know pi4"
  RESTIC_REPOSITORY=rest:http://$address:8000/$1/
  RESTIC_REST_USERNAME=$1
  RESTIC_REST_PASSWORD=$(secret "$1-rest-password")
  RESTIC_PASSWORD=$(secret "$1-restic-password")
  export RESTIC_REPOSITORY RESTIC_REST_USERNAME RESTIC_REST_PASSWORD RESTIC_PASSWORD
  restic --no-cache snapshots --latest 1 --compact
}

test_k3s() {
  echo "== k3s state"
  use_repo k3s
  restic --no-cache restore latest --target "$tmp/k3s" >/dev/null
  (cd "$tmp/k3s" && sha256sum --quiet --strict -c SHA256SUMS) || die "checksums differ"
  ok "checksums of $(wc -l < "$tmp/k3s/SHA256SUMS") files"
  for f in token db/state.db cred/encryption-config.json tls/server-ca.key tls/service.key; do
    [[ -s $tmp/k3s/$f ]] || die "$f is missing or empty"
  done
  ok "token, encryption key and cluster CA are there"
  python3 -I - "$tmp/k3s/db/state.db" <<'PY' || die "state.db is damaged or empty"
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
one = lambda q: db.execute(q).fetchone()[0]
healthy, rows = one("pragma integrity_check") == "ok", one("select count(*) from kine")
boot = one("select count(*) from kine where name like '/bootstrap/%'")
print(f"      {rows} rows; k3s keeps its own copy of the certificates in state.db: {'yes' if boot else 'no'}")
sys.exit(not (healthy and rows))
PY
  ok "state.db is intact"
}

test_kuma() {
  echo "== Uptime Kuma"
  use_repo kuma
  restic --no-cache restore latest --target "$tmp/kuma" >/dev/null
  [[ -s $tmp/kuma/kuma.db ]] || die "kuma.db is missing or empty"
  python3 -I - "$tmp/kuma/kuma.db" <<'PY' || die "kuma.db is damaged or has no monitors"
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
one = lambda q: db.execute(q).fetchone()[0]
healthy, monitors = one("pragma integrity_check") == "ok", one("select count(*) from monitor where type != 'group'")
print(f"      {monitors} monitors")
sys.exit(not (healthy and monitors))
PY
  ok "kuma.db is intact"
}

# One line per table: name|rows
count_rows() {
  "${PG[@]}" psql -U postgres -d "$1" -XAtv ON_ERROR_STOP=1 <<'SQL'
select format('%I.%I', schemaname, tablename),
       (xpath('/row/n/text()', query_to_xml(format('select count(*) as n from %I.%I', schemaname, tablename), false, true, '')))[1]
from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by 1;
SQL
}

test_pg() {
  local db new
  echo "== Postgres"
  use_repo pg
  for db in app litellm terraform; do
    new=restore_test_$db
    "${PG[@]}" createdb -U postgres -T template0 "$new" </dev/null || die "could not create $new (left over from an earlier test?)"
    created+=("$new")
    restic --no-cache dump latest "/$db.dump" | "${PG[@]}" pg_restore -U postgres --exit-on-error -d "$new" \
      || die "$db: restore failed"
    count_rows "$db" > "$tmp/live"
    count_rows "$new" > "$tmp/restored"
    diff <(cut -d'|' -f1 "$tmp/live") <(cut -d'|' -f1 "$tmp/restored") || die "$db: the tables differ (< live, > restored)"
    ok "$db: $(wc -l < "$tmp/restored") tables, $(awk -F'|' '{n += $2} END {print n + 0}' "$tmp/restored") rows restored"
    # Not a failure: the live database has moved on since the backup. But read it.
    diff "$tmp/live" "$tmp/restored" | sed -n 's/^</      live now: /p; s/^>/      restored: /p' || true
  done
  [[ $("${PG[@]}" psql -U postgres -d restore_test_app -XAtc "select '[1,2]'::vector <-> '[1,2]'::vector" </dev/null) == 0 ]] \
    || die "pgvector does not work in the restored app database"
  ok "pgvector works in the restored app database"
}

for what in "$@"; do "test_$what"; done
echo "Restore test passed: $*"
