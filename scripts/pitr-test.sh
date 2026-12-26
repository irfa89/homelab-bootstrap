#!/usr/bin/env bash
# pitr-test.sh — prove that Postgres can be restored to a chosen moment.
#   Writes a small table "pitr_test" in the database "app", notes the time, drops the table, then starts a second
#   Postgres (pg-restore) as it was at the noted time, compares, and removes it again.
#   The live databases are only read, apart from that one table. Takes a few minutes and 1 GB of memory.
# On a failure pg-restore stays, so you can look at it. Remove it: kubectl -n data delete cluster.postgresql.cnpg.io pg-restore
# KUBECTL: another kubectl command (scripts/pitr-drill.sh uses it for its throwaway cluster).
set -euo pipefail
exec </dev/null
die() { echo "FAIL  $*" >&2; exit 1; }
ok()  { echo "OK    $*"; }
read -ra K <<<"${KUBECTL:-kubectl}"
k() { "${K[@]}" -n data "$@"; }
CLUSTER=cluster.postgresql.cnpg.io
command -v jq >/dev/null || die "jq not found"
sql() { # sql <pod> <database> <query>
  k exec "$1" -c postgres -- psql -U postgres -d "$2" -XqAt -v ON_ERROR_STOP=1 -c "$3" </dev/null
}
wait_for() { # wait_for <seconds> <what> <command...>
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do (( SECONDS < end )) || die "$what: not within the time limit"; sleep 2; done
}
# What must be the same afterwards: every database, its owner and how many tables it has.
inventory() { # inventory <pod>
  local db dbs n
  sql "$1" postgres "select 'db '||datname||' '||pg_get_userbyid(datdba) from pg_database where not datistemplate order by 1" || return 1
  dbs=$(sql "$1" postgres "select datname from pg_database where not datistemplate order by 1") || return 1
  for db in $dbs; do
    n=$(sql "$1" "$db" "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('r','p') and n.nspname !~ '^pg_'") || return 1
    echo "tables $db $n"
  done
}
# The operator can restart a restored Postgres once, just after its first start. Wait until that is over:
# healthy, and the same pod without a restart for 30 s.
seen='' since=''
settled() {
  local phase id
  phase=$(k get $CLUSTER pg-restore -o jsonpath='{.status.phase}/{.status.readyInstances}') || phase=''
  id=$(k get pod pg-restore-1 -o jsonpath='{.metadata.uid}/{.status.containerStatuses[*].restartCount}') || id=''
  if [[ $phase != "Cluster in healthy state/1" || -z $id || $id != "$seen" ]]; then seen=$id since=''; fi
  [[ $phase == "Cluster in healthy state/1" && -n $id ]] || return 1
  since=${since:-$SECONDS}
  (( SECONDS - since >= 30 ))
}

live=$(k get $CLUSTER pg -o json) || die "no Postgres cluster pg"
jq -e 'any(.spec.plugins[]?; .name == "barman-cloud.cloudnative-pg.io" and .isWALArchiver)' <<<"$live" >/dev/null || die "PITR isn't switched on for pg"
folder=$(jq -r 'first(.spec.plugins[] | select(.name == "barman-cloud.cloudnative-pg.io")).parameters.serverName // "pg"' <<<"$live")
store=$(jq -r 'first(.spec.plugins[] | select(.name == "barman-cloud.cloudnative-pg.io")).parameters.barmanObjectName' <<<"$live")
pod=$(jq -r '.status.currentPrimary' <<<"$live")
k get $CLUSTER pg-restore >/dev/null 2>&1 && die "pg-restore exists already. Look at it, then delete it (see the top of this script)"
k get backups.postgresql.cnpg.io -o json | jq -e 'any(.items[]; .spec.cluster.name == "pg" and .spec.method == "plugin" and .status.phase == "completed")' >/dev/null \
  || die "there is no finished full copy yet"
[[ $(jq -r '.status.conditions[]? | select(.type == "ContinuousArchiving").status' <<<"$live") == True ]] || die "changes don't reach the store (ContinuousArchiving isn't True)"
ok "PITR is on, changes arrive, a full copy exists"

echo "== 1. Write, note the time, then make the mistake"
mark=$(date +%s)-$RANDOM
sql "$pod" app "set client_min_messages = warning; drop table if exists pitr_test; create table pitr_test (note text, at timestamptz default clock_timestamp()); insert into pitr_test (note) select '$mark' from generate_series(1, 100)"
before=$(inventory "$pod") || die "cannot read the live databases"
sleep 2
target=$(sql "$pod" app "select to_char(clock_timestamp() at time zone 'utc', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'")
sleep 2
sql "$pod" app "drop table pitr_test"
ok "100 rows written; noted time $target; table dropped"
segment=$(sql "$pod" postgres "select pg_walfile_name(pg_switch_wal())")
arrived() { [[ $(sql "$pod" postgres "select coalesce(last_archived_wal >= '$segment', false) from pg_stat_archiver") == t ]]; }
wait_for 180 "sending $segment to the store" arrived
ok "the change file $segment is in the store"

echo "== 2. Start a second Postgres as it was at that time"
start=$SECONDS
jq --arg t "$target" --arg folder "$folder" --arg store "$store" '{
  apiVersion, kind,
  metadata: {name: "pg-restore", namespace: "data"},
  spec: ({
    instances: 1,
    imageName: .spec.imageName,
    priorityClassName: "lab-batch",
    storage: .spec.storage,
    affinity: {nodeSelector: .spec.affinity.nodeSelector},
    resources: {requests: {memory: "1Gi"}, limits: {memory: "2Gi"}},
    postgresql: {parameters: .spec.postgresql.parameters},
    bootstrap: {recovery: {source: "archive", recoveryTarget: {targetTime: $t}}},
    externalClusters: [{name: "archive", plugin: {name: "barman-cloud.cloudnative-pg.io", parameters: {barmanObjectName: $store, serverName: $folder}}}]
  } + (if .spec.podSecurityContext then {podSecurityContext: .spec.podSecurityContext} else {} end))
}' <<<"$live" | k create -f - >/dev/null
ready() { [[ $(k get $CLUSTER pg-restore -o jsonpath='{.status.readyInstances}') == 1 ]] && sql pg-restore-1 postgres "select 1"; }
wait_for 900 "pg-restore" ready
ok "pg-restore runs after $((SECONDS - start)) s"
wait_for 600 "pg-restore coming to rest" settled
ok "pg-restore is healthy and stays up"

echo "== 3. Compare"
# During recovery Postgres can already answer: wait until it has reached the noted time and is writable.
writable() { [[ $(sql pg-restore-1 postgres "select pg_is_in_recovery()") == f ]]; }
wait_for 300 "the end of the recovery" writable
[[ $(sql pg-restore-1 app "select count(*) from pitr_test where note = '$mark'") == 100 ]] || die "the 100 rows are not in pg-restore"
ok "the dropped table is back, with its 100 rows"
[[ $(sql "$pod" app "select to_regclass('pitr_test') is null") == t ]] || die "pitr_test still exists in the live database"
ok "the live database was not changed by the restore"
after=$(inventory pg-restore-1) || die "cannot read the databases in pg-restore"
diff <(echo "$before") <(echo "$after") || die "databases or tables differ (< at the noted time, > restored)"
ok "$(grep -c ^db <<<"$before") databases, same owners, same number of tables"

echo "== 4. Clean up"
k delete $CLUSTER pg-restore --wait=true >/dev/null
gone() { [[ -z $(k get pods,pvc -l cnpg.io/cluster=pg-restore -o name) ]]; }
wait_for 180 "removing pg-restore" gone
ok "pg-restore and its disk are gone"
echo "PITR test passed: restored to $target"
