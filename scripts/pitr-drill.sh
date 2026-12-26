#!/usr/bin/env bash
# pitr-drill.sh — rehearse PITR on the Aurora, in a throwaway k3s inside Docker. Never touches the lab: it has its own
# network, its own passwords and its own kubectl (docker exec), and it opens no port.
#   scripts/pitr-drill.sh            everything, then remove it all (about 15 minutes, ~5 GB of downloads the first time)
#   KEEP=1 scripts/pitr-drill.sh     leave it running afterwards, to look around
#   scripts/pitr-drill.sh clean      remove what KEEP=1 left
# It uses the lab's own files: the Postgres manifest, guardrails, NetworkPolicies and chart versions from gitops/,
# and Garage's settings from pitr/. Not covered: AppArmor, pi4's ARM processor, Tailscale. Exits 1 if a check fails.
set -euo pipefail
umask 077
die()  { echo "FAIL  $*" >&2; exit 1; }
ok()   { echo "OK    $*"; }
say()  { echo; echo "== $*"; }
cd "$(dirname "$0")/.."
exec </dev/null      # docker exec must not swallow what you type next
NET=pitr-drill K3S=pitr-drill-k3s GARAGE=pitr-drill-garage
remove() {
  docker rm -fv "$K3S" "$GARAGE" >/dev/null 2>&1 || true
  docker volume rm "$GARAGE" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
case ${1:-run} in clean) remove; echo "removed"; exit ;; run) ;; *) sed -n '2,8p' "$0"; exit 2 ;; esac
for t in docker jq openssl curl awk; do command -v "$t" >/dev/null || die "$t not found"; done
docker info >/dev/null 2>&1 || die "Docker isn't running, or you may not use it"
n=$(cat /proc/sys/fs/inotify/max_user_instances)
(( n >= 512 )) || echo "NOTE  fs.inotify.max_user_instances is $n; if pods fail with 'too many open files': sudo sysctl fs.inotify.max_user_instances=1024"

# Versions: what the lab runs (gitops/).
K3S_IMAGE=rancher/k3s:v1.37.2-k3s1
GARAGE_IMAGE=$(awk '$1 == "image:" && index($2, "garage") {print $2; exit}' gitops/manifests/garage/garage.yaml)
OPERATOR=$(awk '$1 == "targetRevision:" {print $2; exit}' gitops/apps/cnpg-operator.yaml)
[[ -n $GARAGE_IMAGE && -n $OPERATOR ]] || die "cannot read the versions from gitops/"
PLUGIN=barman-cloud.cloudnative-pg.io

tmp=$(mktemp -d)
kube() { docker exec -i "$K3S" kubectl "$@"; }
k() { kube -n data "$@"; }
pg_sql() { k exec pg-1 -c postgres -- psql -U postgres -d "$1" -XqAt -v ON_ERROR_STOP=1 -c "$2" </dev/null; }
wait_for() { # wait_for <seconds> <what> <command...>
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do (( SECONDS < end )) || die "$what: not within the time limit"; sleep 2; done
}
restarts() { # why the operator restarted a Postgres pod, if its log says so
  kube -n cnpg-system logs -l app.kubernetes.io/name=cloudnative-pg --tail=-1 2>/dev/null \
    | jq -rR 'fromjson? | select(.reason? != null) | "\(.ts[11:19]) \(.name // "?"): \(.msg): \(.reason)"' | cut -c1-300 | sort -u | tail -10 || true
}
# After a restore the operator can restart Postgres once more. Wait until pg is healthy on the same pod for 30 s.
seen='' since=''
pg_settled() {
  local phase id
  phase=$(k get cluster.postgresql.cnpg.io pg -o jsonpath='{.status.phase}/{.status.readyInstances}') || phase=''
  id=$(k get pod pg-1 -o jsonpath='{.metadata.uid}/{.status.containerStatuses[*].restartCount}') || id=''
  if [[ $phase != "Cluster in healthy state/1" || -z $id || $id != "$seen" ]]; then seen=$id since=''; fi
  [[ $phase == "Cluster in healthy state/1" && -n $id ]] || return 1
  since=${since:-$SECONDS}
  (( SECONDS - since >= 30 ))
}
finish() {
  local rc=$?
  if (( rc )); then
    { echo; echo "--- what the rehearsal looked like when it failed"
      echo "--- restarts by the operator, with the reason"; restarts
      kube get pods -A -o wide
      k get cluster.postgresql.cnpg.io,backups.postgresql.cnpg.io,pvc
      k get events --sort-by=.lastTimestamp | tail -15
      kube -n cnpg-system logs -l app.kubernetes.io/name=plugin-barman-cloud --tail=10
      kube -n cnpg-system logs -l app.kubernetes.io/name=cloudnative-pg --tail=10
      for p in $(k get pods -l cnpg.io/cluster -o name); do echo "--- $p"; k logs "$p" --all-containers --tail=12; done
      docker logs --tail 8 "$GARAGE"
    } 2>&1 | cut -c1-400 || true
    echo "FAILED. Send me everything from the last OK line on."
  fi
  rm -rf "$tmp"
  if [[ ${KEEP:-0} == 1 ]]; then echo "Still running. Look: docker exec -it $K3S kubectl -n data get pods   Remove: scripts/pitr-drill.sh clean"; else remove; fi
  exit "$rc"
}
trap finish EXIT
remove

say "1. A throwaway cluster and a Garage next to it"
docker network create "$NET" >/dev/null
rnd() { openssl rand -hex "$1"; }
KEY_ID=GK$(rnd 12) KEY_SECRET=$(rnd 32) SSE_KEY=$(openssl rand 32 | base64)
export GARAGE_RPC_SECRET GARAGE_ADMIN_TOKEN
GARAGE_RPC_SECRET=$(rnd 32) GARAGE_ADMIN_TOKEN=$(rnd 32)
sed 's/GARAGE_ADDRESS/0.0.0.0/' pitr/garage.toml > "$tmp/garage.toml"
chmod 644 "$tmp/garage.toml"      # no secrets in it; Garage runs without the right to read other people's files
docker run -d --name "$GARAGE" --network "$NET" --cap-drop ALL --security-opt no-new-privileges:true --read-only \
  -e GARAGE_RPC_SECRET -e GARAGE_ADMIN_TOKEN -v "$GARAGE:/var/lib/garage" -v "$tmp/garage.toml:/etc/garage.toml:ro" "$GARAGE_IMAGE" /garage server --single-node >/dev/null
garage() { docker exec "$GARAGE" /garage "$@"; }
wait_for 60 "Garage" garage status
garage key import --yes -n pg-pitr "$KEY_ID" "$KEY_SECRET" >/dev/null
garage bucket create pitr >/dev/null
garage bucket allow --read --write pitr --key "$KEY_ID" >/dev/null
garage bucket set-quotas --max-size 100GiB pitr >/dev/null
ok "Garage ($GARAGE_IMAGE): bucket pitr, at most 100 GiB, one key"

docker run -d --name "$K3S" --hostname "$K3S" --network "$NET" --privileged --cgroupns private \
  --tmpfs /run --tmpfs /var/run -v /lib/modules:/lib/modules:ro "$K3S_IMAGE" \
  server --disable traefik,servicelb --flannel-backend host-gw --node-label lab/tier=main >/dev/null
node_ready() { kube get nodes | grep -q ' Ready '; }
wait_for 300 "k3s" node_ready
address() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
API=$(address "$K3S") S3=$(address "$GARAGE")
[[ $API =~ ^[0-9.]+$ && $S3 =~ ^[0-9.]+$ ]] || die "no addresses"
# The lab's files with this cluster's addresses instead of um890's and pi4's.
here() { sed -e "s#192\.168\.68\.201/32#$API/32#" -e "s#100\.104\.110\.45/32#$S3/32#" -e "s#//100\.104\.110\.45:#//$S3:#" "$1"; }
ok "k3s $(kube get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')"

say "2. Postgres as it runs today, without PITR"
kube apply -f - < gitops/manifests/namespaces/namespaces.yaml >/dev/null
kube apply -f - < gitops/manifests/namespaces/guardrails.yaml >/dev/null
kube get ns cnpg-system >/dev/null 2>&1 || kube create ns cnpg-system >/dev/null
kube apply -f - >/dev/null <<YAML
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata: {name: cnpg-operator, namespace: kube-system}
spec:
  repo: https://cloudnative-pg.github.io/charts
  chart: cloudnative-pg
  version: $OPERATOR
  targetNamespace: cnpg-system
YAML
running() { # running <chart name>: its deployment is up
  [[ $(kube -n cnpg-system get deploy -l "app.kubernetes.io/name=$1" -o jsonpath='{.items[0].status.availableReplicas}') == 1 ]]
}
wait_for 600 "the operator" running cloudnative-pg
ok "operator chart $OPERATOR"
here gitops/manifests/network-policies/data.yaml | k apply -f - >/dev/null
# The real manifest, without the AppArmor profile (Docker on the Aurora doesn't have it) and without PITR (step 4 adds it).
k create --dry-run=client -o json -f - < gitops/manifests/postgres/postgres.yaml \
  | jq -s '[.[] | if .kind == "List" then .items[] else . end | del(.spec.podSecurityContext.appArmorProfile, .spec.plugins)]' > "$tmp/postgres.json"
jq -e 'any(.[]; .kind == "Cluster" and .metadata.name == "pg")' "$tmp/postgres.json" >/dev/null || die "no Cluster pg in postgres.yaml"
jq '.[] | select(.kind == "Cluster" and .metadata.name == "pg")' "$tmp/postgres.json" > "$tmp/cluster.json"
jq -r '(.spec.bootstrap.initdb | "\(.secret.name) \(.owner)"), (.spec.managed.roles[] | select(.passwordSecret) | "\(.passwordSecret.name) \(.name)")' "$tmp/cluster.json" \
  | while read -r secret user; do
      jq -n --arg s "$secret" --arg u "$user" --arg p "$(rnd 16)" \
        '{apiVersion: "v1", kind: "Secret", type: "kubernetes.io/basic-auth", metadata: {name: $s, namespace: "data"}, stringData: {username: $u, password: $p}}'
    done | k apply -f - >/dev/null
apply_all() { jq '{apiVersion: "v1", kind: "List", items: .}' "$tmp/postgres.json" | k apply -f -; }
wait_for 120 "creating Postgres" apply_all        # the operator's webhook needs a moment
pg_ready() { [[ $(k get cluster.postgresql.cnpg.io pg -o jsonpath='{.status.readyInstances}') == 1 ]] && pg_sql postgres "select 1"; }
wait_for 900 "Postgres" pg_ready
dbs=$(jq '[.[] | select(.kind == "Database")] | length' "$tmp/postgres.json")
dbs_ready() { [[ $(k get databases.postgresql.cnpg.io -o json | jq '[.items[] | select(.status.applied)] | length') == "$dbs" ]]; }
wait_for 180 "the databases" dbs_ready
pg_sql app "create table keep (id int, note text); insert into keep select g, 'row '||g from generate_series(1, 50000) g"
ok "$(pg_sql postgres 'show server_version' | cut -d' ' -f1-1) with $dbs extra databases and 50,000 rows"

say "3. The plugin, with our own certificates"
cert() { # cert <name in the secret> <common name> <usage>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -keyout "$tmp/$1.key" -out "$tmp/$1.crt" \
    -subj "/CN=$2" -addext "subjectAltName=DNS:$2" -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=$3" 2>/dev/null
  jq -n --arg n "$1" --rawfile c "$tmp/$1.crt" --rawfile k "$tmp/$1.key" \
    '{apiVersion: "v1", kind: "Secret", type: "kubernetes.io/tls", metadata: {name: $n, namespace: "cnpg-system"}, stringData: {"tls.crt": $c, "tls.key": $k}}' \
    | kube apply -f - >/dev/null
}
cert barman-cloud-server-tls barman-cloud serverAuth
cert barman-cloud-client-tls barman-cloud-client clientAuth
kube apply -f - < pitr/drill/plugin.yaml >/dev/null
wait_for 600 "the plugin" running plugin-barman-cloud
ok "plugin chart $(awk '$1 == "version:" {print $2}' pitr/drill/plugin.yaml) runs"

say "4. Switch PITR on (in the lab: the one restart)"
jq -n --arg id "$KEY_ID" --arg s "$KEY_SECRET" --arg e "$SSE_KEY" '{apiVersion: "v1", kind: "Secret", metadata: {name: "pg-pitr", namespace: "data"},
  stringData: {ACCESS_KEY_ID: $id, SECRET_ACCESS_KEY: $s, REGION: "garage", SSE_KEY: $e}}' | k apply -f - >/dev/null
here gitops/manifests/postgres/pitr.yaml | sed 's/^  immediate: false/  immediate: true/' > "$tmp/store.yaml"
# The store first, the schedule (with its immediate first copy) once changes arrive.
awk '/^---$/ {exit} {print}' "$tmp/store.yaml" | k apply -f - >/dev/null
awk 'go {print} /^---$/ {go = 1}' "$tmp/store.yaml" > "$tmp/schedule.yaml"
with_pitr() { # with_pitr <folder>: the cluster with the plugin, writing to that folder
  jq --arg p "$PLUGIN" --arg f "$1" '.spec.plugins = [{name: $p, isWALArchiver: true, parameters: {barmanObjectName: "pitr", serverName: $f}}]' "$tmp/cluster.json"
}
old=$(k get pod pg-1 -o jsonpath='{.metadata.uid}')
with_pitr pg-2026 | k apply -f - >/dev/null
restarted() { [[ $(k get pod pg-1 -o jsonpath='{.metadata.uid}') != "$old" ]] && pg_ready; }
down=0 end=$((SECONDS + 600))
until restarted >/dev/null 2>&1; do
  (( SECONDS < end )) || die "Postgres did not come back with the plugin"
  t0=$SECONDS
  if pg_sql postgres "select 1" >/dev/null 2>&1; then sleep 1; else sleep 1; down=$((down + SECONDS - t0)); fi
done
ok "Postgres is back; it didn't answer for about $down s"
archiving() { [[ $(k get cluster.postgresql.cnpg.io pg -o json | jq -r '.status.conditions[]? | select(.type == "ContinuousArchiving").status') == True ]]; }
pg_sql postgres "select pg_switch_wal()" >/dev/null
wait_for 300 "sending changes to Garage" archiving
ok "changes arrive in Garage"
k apply -f - < "$tmp/schedule.yaml" >/dev/null
copies() { k get backups.postgresql.cnpg.io -o json | jq '[.items[] | select(.status.phase == "completed")] | length'; }
first_copy() { (( $(copies) >= 1 )); }
wait_for 600 "the first full copy" first_copy
ok "first full copy finished, started by the schedule"

say "5. Restore to a minute (the same script as in the lab)"
KUBECTL="docker exec -i $K3S kubectl" scripts/pitr-test.sh || die "pitr-test.sh"
echo "Restarts by the operator so far, with the reason (for information):"; restarts

say "6. Encrypted in Garage"
s3() { curl -s --max-time 20 --aws-sigv4 "aws:amz:garage:s3" --user "$KEY_ID:$KEY_SECRET" "$@"; }
object=$(s3 "http://$S3:3900/pitr?list-type=2&prefix=pg-2026/wals/" | grep -o '<Key>[^<]*</Key>' | sed -n '1s/<[^>]*>//gp')
[[ -n $object ]] || die "no change file in the bucket"
s3 "http://$S3:3900/pitr/$object" | grep -aq "encrypted" || die "Garage handed out $object without the key"
ok "refused without our key (the restore above read the same files with it)"

say "7. Garage off for a while (pi4 is down)"
docker stop "$GARAGE" >/dev/null
for i in 1 2 3; do pg_sql app "insert into keep values (-$i, 'while Garage was off')"; last=$(pg_sql postgres "select pg_walfile_name(pg_switch_wal())"); sleep 5; done
[[ $(pg_sql app "select count(*) from keep where id < 0") == 3 ]] || die "Postgres did not keep working"
waiting=$(pg_sql postgres "select count(*) from pg_ls_archive_statusdir() where name like '%.ready'")
(( waiting > 0 )) || die "nothing is waiting, although Garage is off"
ok "Postgres kept working; $waiting files wait on its own disk"
docker start "$GARAGE" >/dev/null
[[ $(address "$GARAGE") == "$S3" ]] || die "Garage came back with another address"
caught_up() { [[ $(pg_sql postgres "select last_archived_wal >= '$last' from pg_stat_archiver") == t ]]; }
t0=$SECONDS; wait_for 600 "catching up" caught_up
ok "everything sent $((SECONDS - t0)) s after Garage returned"

say "8. What the monitoring will read"
metrics=$(kube get --raw /api/v1/namespaces/data/pods/pg-1:9187/proxy/metrics)
for m in 'cnpg_collector_pg_wal_archive_status{value="ready"}' barman_cloud_cloudnative_pg_io_last_available_backup_timestamp barman_cloud_cloudnative_pg_io_first_recoverability_point; do
  if line=$(grep -v '^#' <<<"$metrics" | grep -F "$m"); then ok "${line%%$'\n'*}"; else echo "NOTE  metric $m is missing (tell me; it doesn't stop the rehearsal)"; fi
done

say "9. Total loss: Postgres and its disk are gone"
pg_sql app "insert into keep values (0, 'last row before the loss')"
last=$(pg_sql postgres "select pg_walfile_name(pg_switch_wal())")
wait_for 180 "the last change file" caught_up
k delete scheduledbackups.postgresql.cnpg.io --all >/dev/null
k delete cluster.postgresql.cnpg.io pg --wait=true >/dev/null
no_disk() { [[ -z $(k get pods,pvc -l cnpg.io/cluster=pg -o name) ]]; }
wait_for 180 "removing Postgres" no_disk
t0=$SECONDS
with_pitr pg-2027 | jq --arg p "$PLUGIN" '.spec.bootstrap = {recovery: {source: "archive", database: "app", owner: "app", secret: {name: "pg-app"}}}
  | .spec.externalClusters = [{name: "archive", plugin: {name: $p, parameters: {barmanObjectName: "pitr", serverName: "pg-2026"}}}]' | k create -f - >/dev/null
wait_for 900 "the new Postgres" pg_ready
recovered() { [[ $(pg_sql postgres "select pg_is_in_recovery()") == f ]]; }
wait_for 300 "the end of the recovery" recovered
wait_for 600 "the new Postgres coming to rest" pg_settled
[[ $(pg_sql app "select count(*) from keep") == 50004 && $(pg_sql app "select note from keep where id = 0") == "last row before the loss" ]] || die "rows are missing"
ok "a new Postgres from the archive in $((SECONDS - t0)) s, nothing missing"
pg_sql postgres "select pg_switch_wal()" >/dev/null
wait_for 300 "sending changes to the new folder" archiving
k apply -f - < "$tmp/schedule.yaml" >/dev/null
new_folder() { s3 "http://$S3:3900/pitr?list-type=2&prefix=pg-2027/base/" | grep -q 'backup.info'; }
wait_for 600 "a full copy in pg-2027" new_folder
ok "it writes to its own new folder, pg-2027"

say "10. Memory and space"
kube -n cnpg-system top pods --no-headers 2>/dev/null || echo "(no memory numbers for the operator yet)"
k top pods --containers --no-headers 2>/dev/null || echo "(no memory numbers for Postgres yet)"
docker stats --no-stream --format 'Garage: {{.MemUsage}}' "$GARAGE"
garage bucket info pitr | grep -iE '^(Size|Objects)'
echo
echo "PITR rehearsal passed"
