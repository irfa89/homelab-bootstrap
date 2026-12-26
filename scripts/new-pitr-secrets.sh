#!/usr/bin/env bash
# new-pitr-secrets.sh — make every secret of Postgres PITR (project doc 28) and write them, encrypted:
#   secrets/pitr.sops.yaml         for the cluster: Garage key + encryption key (data), two certificates (cnpg-system)
#   secrets/hosts/pitr.sops.yaml   for Ansible: Garage on pi4. It does NOT hold the encryption key: pi4 must never have it
# Asks nothing, prints no secrets; no plaintext touches the disk. Run once: it never overwrites. A new encryption key
# would make every older PITR file unreadable.
# Next: scripts/apply-secrets.sh --check secrets/pitr.sops.yaml, then without --check.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }

cd "$(dirname "$0")/.."
cluster=secrets/pitr.sops.yaml
hosts=secrets/hosts/pitr.sops.yaml
[[ ! -e $cluster && ! -e $hosts ]] || die "$cluster or $hosts exists already. Nothing changed."
for t in sops openssl; do command -v "$t" >/dev/null || die "$t not found"; done

tmp=$(mktemp -d /dev/shm/pitr.XXXXXX)      # memory, not disk
trap 'rm -rf "$tmp"' EXIT

rnd() { openssl rand -hex "$1"; }
key_id=GK$(rnd 12) key_secret=$(rnd 32)

# The operator and the plugin prove to each other who they are. Self-signed, 10 years, names as in the plugin's chart.
cert() { # cert <name> <common name> <usage>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -keyout "$tmp/$1.key" -out "$tmp/$1.crt" \
    -subj "/CN=$2" -addext "subjectAltName=DNS:$2" -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=$3" 2>/dev/null || die "Could not make the certificate $1"
}
cert barman-cloud-server-tls barman-cloud serverAuth
cert barman-cloud-client-tls barman-cloud-client clientAuth
tls_secret() { # tls_secret <name>
  cat <<YAML
---
apiVersion: v1
kind: Secret
metadata:
    name: $1
    namespace: cnpg-system
type: kubernetes.io/tls
stringData:
    tls.crt: |
$(sed 's/^/        /' "$tmp/$1.crt")
    tls.key: |
$(sed 's/^/        /' "$tmp/$1.key")
YAML
}

sops encrypt --filename-override "$cluster" /dev/stdin > "$tmp/cluster" <<YAML || die "Could not encrypt $cluster"
apiVersion: v1
kind: Secret
metadata:
    name: pg-pitr
    namespace: data
type: Opaque
stringData:
    ACCESS_KEY_ID: "$key_id"
    SECRET_ACCESS_KEY: "$key_secret"
    REGION: garage
    SSE_KEY: "$(openssl rand 32 | base64)"
$(tls_secret barman-cloud-server-tls)
$(tls_secret barman-cloud-client-tls)
YAML

sops encrypt --filename-override "$hosts" /dev/stdin > "$tmp/hosts" <<YAML || die "Could not encrypt $hosts"
apiVersion: v1
kind: Secret
metadata:
    name: pitr-hosts
type: Opaque
stringData:
    rpc-secret: "$(rnd 32)"
    admin-token: "$(rnd 32)"
    key-id: "$key_id"
    key-secret: "$key_secret"
YAML

# Both must open again before they are kept.
sops decrypt --filename-override "$cluster" "$tmp/cluster" >/dev/null || die "The new file does not open. Nothing changed."
sops decrypt --filename-override "$hosts" "$tmp/hosts" >/dev/null || die "The new file does not open. Nothing changed."
cp "$tmp/cluster" "$cluster"; cp "$tmp/hosts" "$hosts"
chmod 644 "$cluster" "$hosts"
./scripts/check-encrypted.sh "$cluster" "$hosts"
echo "OK: wrote $cluster and $hosts. Next: scripts/apply-secrets.sh --check $cluster, then without --check."
