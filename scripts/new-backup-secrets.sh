#!/usr/bin/env bash
# new-backup-secrets.sh — make the backup passwords and write them, encrypted, to:
#   secrets/backup.sops.yaml         what the Postgres CronJob needs (apply-secrets.sh loads it)
#   secrets/hosts/backup.sops.yaml   for Ansible, the prune and the restore test; never goes into the cluster
# Run once. First create three Push monitors in Uptime Kuma (heartbeat interval 93600 s = 26 h):
# the script asks for their push URLs. It prints no passwords, and no plaintext touches the disk.
# It never overwrites: a new restic password in these files would lock you out of the old backups.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }

cd "$(dirname "$0")/.."
cluster=secrets/backup.sops.yaml
hosts=secrets/hosts/backup.sops.yaml
[[ ! -e $cluster && ! -e $hosts ]] || die "$cluster or $hosts exists already. Nothing changed."
for t in sops openssl tailscale; do command -v "$t" >/dev/null || die "$t not found"; done
server=$(tailscale ip -4 pi4) || die "Tailscale does not know pi4"

declare -A rest restic push
htpasswd=""
for job in pg k3s kuma; do
  read -rp "Kuma push URL for $job: " url
  [[ $url =~ /api/push/([A-Za-z0-9]+) ]] || die "That is not a push URL (https://kuma.tail5d6999.ts.net/api/push/...). Nothing changed."
  push[$job]=${BASH_REMATCH[1]}
  rest[$job]=$(openssl rand -hex 32)
  restic[$job]=$(openssl rand -hex 32)
  # SHA-1 is fine here: the password is 256 random bits.
  htpasswd+="$job:{SHA}$(printf %s "${rest[$job]}" | openssl dgst -sha1 -binary | base64)"$'\n'
done
[[ ${push[pg]} != "${push[k3s]}" && ${push[k3s]} != "${push[kuma]}" && ${push[pg]} != "${push[kuma]}" ]] \
  || die "Each job needs its own push URL. Nothing changed."

encrypt() { # encrypt <file>: YAML on stdin
  mkdir -p "$(dirname "$1")"
  sops encrypt --filename-override "$1" /dev/stdin > "$1" || { rm -f "$1"; die "Could not encrypt $1"; }
  chmod 644 "$1"
}

encrypt "$hosts" <<YAML
apiVersion: v1
kind: Secret
metadata:
    name: backup-hosts
type: Opaque
stringData:
    htpasswd: |
$(sed 's/^/        /' <<<"${htpasswd%$'\n'}")
$(for job in pg k3s kuma; do
    printf '    %s-rest-password: "%s"\n    %s-restic-password: "%s"\n' "$job" "${rest[$job]}" "$job" "${restic[$job]}"
  done)
    k3s-push-token: "${push[k3s]}"
    kuma-push-token: "${push[kuma]}"
YAML

# The address is in the Secret because pods resolve "pi4" to its LAN IP, where the port is closed.
encrypt "$cluster" <<YAML
apiVersion: v1
kind: Secret
metadata:
    name: pg-backup
    namespace: data
    labels:
        cnpg.io/reload: "true"
type: kubernetes.io/basic-auth
stringData:
    username: backup
    password: "$(openssl rand -hex 32)"
---
apiVersion: v1
kind: Secret
metadata:
    name: pg-backup-restic
    namespace: data
type: Opaque
stringData:
    repository: rest:http://$server:8000/pg/
    rest-password: "${rest[pg]}"
    restic-password: "${restic[pg]}"
    push-token: "${push[pg]}"
YAML
echo "Wrote $hosts and $cluster (encrypted)."
