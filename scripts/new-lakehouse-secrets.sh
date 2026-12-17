#!/usr/bin/env bash
# new-lakehouse-secrets.sh — make every secret of the lakehouse (doc 23 step 2) and write them, encrypted:
#   secrets/lakehouse.sops.yaml      Garage, its four keys, Lakekeeper, its Postgres login, the backup job
#   secrets/hosts/backup.sops.yaml   gets the login and passwords of the new restic repo "lake"
# First create a Push monitor "lake" in Uptime Kuma (group backup, heartbeat 93600 s). The script asks for its
# push URL, hidden. Prints no secrets; no plaintext touches the disk. Run once: it never overwrites.
# Next: scripts/apply-secrets.sh --check secrets/lakehouse.sops.yaml, then without --check.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }

cd "$(dirname "$0")/.."
cluster=secrets/lakehouse.sops.yaml
hosts=secrets/hosts/backup.sops.yaml
[[ ! -e $cluster ]] || die "$cluster exists already. Nothing changed."
for t in sops openssl jq tailscale; do command -v "$t" >/dev/null || die "$t not found"; done
server=$(tailscale ip -4 pi4) || die "Tailscale does not know pi4"
old=$(sops decrypt --output-type json "$hosts") || die "Cannot read $hosts"
jq -e '.stringData | has("htpasswd") and has("pg-rest-password") and (has("lake-rest-password") | not)' <<<"$old" >/dev/null \
  || die "$hosts is not as expected, or already knows the repo lake. Nothing changed."

read -rsp "Kuma push URL for lake (hidden): " url; echo
[[ $url =~ /api/push/([A-Za-z0-9]+) ]] || die "That is not a push URL (https://kuma.tail5d6999.ts.net/api/push/...). Nothing changed."
push=${BASH_REMATCH[1]}
if jq -e --rawfile p <(printf %s "$push") '.stringData | any(.[]; . == $p)' <<<"$old" >/dev/null; then
  die "Another job already uses that push URL. Nothing changed."
fi

rnd() { openssl rand -hex "$1"; }
rest=$(rnd 32); restic=$(rnd 32); db=$(rnd 32)

tmp=$(mktemp -d /dev/shm/lakehouse.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# The address is in the Secret because pods resolve "pi4" to its LAN IP, where the port is closed.
sops encrypt --filename-override "$cluster" /dev/stdin > "$tmp/cluster" <<YAML || die "Could not encrypt $cluster"
apiVersion: v1
kind: Secret
metadata:
    name: garage
    namespace: lakehouse
type: Opaque
stringData:
    rpc-secret: "$(rnd 32)"
    admin-token: "$(rnd 32)"
---
apiVersion: v1
kind: Secret
metadata:
    name: lake-keys
    namespace: lakehouse
type: Opaque
stringData:
$(for k in LAKEKEEPER WRITER READER BACKUP; do
    printf '    %s_KEY_ID: "GK%s"\n    %s_SECRET_KEY: "%s"\n' "$k" "$(rnd 12)" "$k" "$(rnd 32)"
  done)
---
apiVersion: v1
kind: Secret
metadata:
    name: lakekeeper
    namespace: lakehouse
type: Opaque
stringData:
    database-url: "postgresql://lakekeeper:$db@pg-rw.data.svc.cluster.local:5432/lakekeeper?sslmode=require"
    encryption-key: "$(rnd 32)"
---
apiVersion: v1
kind: Secret
metadata:
    name: pg-lakekeeper
    namespace: data
    labels:
        cnpg.io/reload: "true"
type: kubernetes.io/basic-auth
stringData:
    username: lakekeeper
    password: "$db"
---
apiVersion: v1
kind: Secret
metadata:
    name: lake-backup-restic
    namespace: lakehouse
type: Opaque
stringData:
    repository: rest:http://$server:8000/lake/
    rest-password: "$rest"
    restic-password: "$restic"
    push-token: "$push"
YAML

# SHA-1 is fine here: the password is 256 random bits. Values reach jq through pipes, never as arguments.
jq --rawfile rest <(printf %s "$rest") --rawfile restic <(printf %s "$restic") \
   --rawfile login <(printf 'lake:{SHA}%s\n' "$(printf %s "$rest" | openssl dgst -sha1 -binary | base64)") '
    .stringData["lake-rest-password"] = $rest
  | .stringData["lake-restic-password"] = $restic
  | .stringData.htpasswd = ((.stringData.htpasswd | rtrimstr("\n")) + "\n" + $login)' <<<"$old" \
  | sops encrypt --filename-override "$hosts" --input-type json --output-type yaml /dev/stdin > "$tmp/hosts" \
  || die "Could not encrypt $hosts. Nothing changed."

# Both must open again, and every old value must still be there, before anything is replaced.
sops decrypt --filename-override "$cluster" "$tmp/cluster" >/dev/null || die "The new file does not open. Nothing changed."
sops decrypt --filename-override "$hosts" --input-type yaml --output-type json "$tmp/hosts" \
  | jq -e --slurpfile old <(printf %s "$old") '.stringData as $n
      | ($old[0].stringData | to_entries | all(if .key == "htpasswd" then (.value | rtrimstr("\n")) as $v | $n.htpasswd | startswith($v)
                                               else $n[.key] == .value end))
        and ($n.htpasswd | rtrimstr("\n") | split("\n") | length) == (($old[0].stringData.htpasswd | rtrimstr("\n") | split("\n") | length) + 1)' \
  >/dev/null || die "The check of $hosts failed. Nothing changed."

cp "$tmp/cluster" "$cluster"; cp "$tmp/hosts" "$hosts"
chmod 644 "$cluster" "$hosts"
./scripts/check-encrypted.sh "$cluster" "$hosts"
echo "OK: wrote $cluster, added the repo lake to $hosts."
