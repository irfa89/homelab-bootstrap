#!/usr/bin/env bash
# new-pipeline-secrets.sh — make the secrets of the nightly lake jobs and write them, encrypted, to secrets/pipeline.sops.yaml:
#   batch/lake-writer    Garage key that may write (the WRITER key from secrets/lakehouse.sops.yaml)
#   batch/lake-reader    Garage key that may only read
#   batch/lake-publish   password of the Postgres login lake_gold, and the heartbeat's token
#   data/pg-lake-gold    the same Postgres login, for CloudNativePG
# First create a Push monitor "lake-nightly" in Uptime Kuma (group platform, heartbeat 93600 s). The script asks for
# its push URL, hidden. Prints no secrets; no plaintext touches the disk. Never overwrites.
# Next: scripts/apply-secrets.sh --check secrets/pipeline.sops.yaml, then without --check.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
target=secrets/pipeline.sops.yaml
lake=secrets/lakehouse.sops.yaml
[[ ! -e $target ]] || die "$target exists already. Edit it with: sops $target"
for t in sops openssl jq kubectl; do command -v "$t" >/dev/null || die "$t not found"; done

keys=$(sops decrypt "$lake" | kubectl create --dry-run=client -o json -f - \
  | jq -cs '[.[] | {(.metadata.name): (((.data // {}) | map_values(@base64d)) + (.stringData // {}))}] | add') || die "Cannot read $lake"
get() { jq -er --arg s "$1" --arg k "$2" '.[$s][$k]' <<<"$keys" || die "$lake has no $1/$2"; }
wid=$(get lake-keys WRITER_KEY_ID); wkey=$(get lake-keys WRITER_SECRET_KEY)
rid=$(get lake-keys READER_KEY_ID); rkey=$(get lake-keys READER_SECRET_KEY)

read -rsp "Kuma push URL for lake-nightly (hidden): " url; echo
[[ $url =~ /api/push/([A-Za-z0-9]+) ]] || die "That is not a push URL (https://kuma.tail5d6999.ts.net/api/push/...). Nothing changed."
push=${BASH_REMATCH[1]}
[[ $push != "$(get lake-backup-restic push-token)" ]] || die "That is the push URL of the backup monitor \"lake\". Nothing changed."

db=$(openssl rand -hex 32)
out=$(sops encrypt --filename-override "$target" /dev/stdin <<YAML
apiVersion: v1
kind: Secret
metadata:
    name: lake-writer
    namespace: batch
type: Opaque
stringData:
    S3_KEY: "$wid"
    S3_SECRET: "$wkey"
---
apiVersion: v1
kind: Secret
metadata:
    name: lake-reader
    namespace: batch
type: Opaque
stringData:
    S3_KEY: "$rid"
    S3_SECRET: "$rkey"
---
apiVersion: v1
kind: Secret
metadata:
    name: lake-publish
    namespace: batch
type: Opaque
stringData:
    PGPASSWORD: "$db"
    PUSH_TOKEN: "$push"
---
apiVersion: v1
kind: Secret
metadata:
    name: pg-lake-gold
    namespace: data
    labels:
        cnpg.io/reload: "true"
type: kubernetes.io/basic-auth
stringData:
    username: lake_gold
    password: "$db"
YAML
) || die "Could not encrypt $target. Nothing changed."
printf '%s\n' "$out" > "$target"
chmod 644 "$target"
./scripts/check-encrypted.sh "$target"
echo "OK: wrote $target. Next: scripts/apply-secrets.sh --check $target, then without --check."
