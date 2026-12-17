#!/usr/bin/env bash
# lake.sh — work with the lakehouse from the Aurora (DuckDB in Docker, through kubectl port-forward).
#   scripts/lake.sh sql "SELECT * FROM lake.ops.canary"    read-only: reader key + read-only door
#   scripts/lake.sh state                                  every table: version and rows
#   scripts/lake.sh compare FILE                           are the tables of a "state" here, with the same rows?
#   scripts/lake.sh locked                                 prove that the read-only door really is one
#   scripts/lake.sh canary [note]                          WRITES one test row to lake.ops.canary (writer key)
# Keys come from the live Secret and are never printed. Uses the local ports 3900 and 8181 while it runs.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
cmd=${1:-}
case $cmd in
  sql|compare) [[ $# -eq 2 ]] || die "usage: lake.sh $cmd <argument>" ;;
  state|locked) [[ $# -eq 1 ]] || die "usage: lake.sh $cmd" ;;
  canary) [[ $# -le 2 ]] || die "usage: lake.sh canary [note]" ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac

who=READER; door=lakekeeper-read
[[ $cmd != canary ]] || { who=WRITER; door=lakekeeper; }

docker build -q -t lake-tools lakehouse/tools >/dev/null || die "Could not build the image lake-tools"
keys=$(kubectl -n lakehouse get secret lake-keys -o json) || die "Cannot read the Secret lakehouse/lake-keys"
S3_KEY=$(jq -er --arg k "${who}_KEY_ID" '.data[$k] | @base64d' <<<"$keys")
S3_SECRET=$(jq -er --arg k "${who}_SECRET_KEY" '.data[$k] | @base64d' <<<"$keys")
export S3_KEY S3_SECRET

pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true' EXIT
for p in 3900 8181; do ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || die "Port $p is in use on this machine"; done
kubectl -n lakehouse port-forward --address 127.0.0.1 svc/garage 3900:3900 >/dev/null & pids+=($!)
kubectl -n lakehouse port-forward --address 127.0.0.1 "svc/$door" 8181:8181 >/dev/null & pids+=($!)
for p in 3900 8181; do
  for try in {1..20}; do (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && break; [[ $try -lt 20 ]] || die "No port-forward on $p"; sleep 0.5; done
done

# The same names as inside the cluster, because Lakekeeper hands Garage's address to its clients.
ns=lakehouse.svc.cluster.local
args=(--rm --network host --add-host "garage.$ns:127.0.0.1" --add-host "$door.$ns:127.0.0.1"
      -e S3_KEY -e S3_SECRET -e "S3_ENDPOINT=garage.$ns:3900" -e "CATALOG_URL=http://$door.$ns:8181/catalog")
if [[ $cmd == compare ]]; then
  args+=(-i); docker run "${args[@]}" lake-tools compare /dev/stdin < "$2"
else
  docker run "${args[@]}" lake-tools "$@"
fi
