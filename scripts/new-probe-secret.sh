#!/usr/bin/env bash
# new-probe-secret.sh — store the two Kuma push tokens for the platform-probe CronJob, encrypted:
#   secrets/platform-probe.sops.yaml  (Secret data/platform-probe: pg-token, valkey-token)
# First create two Push monitors in Uptime Kuma (group platform, heartbeat 900 s): postgres-push, valkey-push.
# Paste each push URL when asked; input is hidden and only the token part is kept. No plaintext on disk
# except a /dev/shm temp file that is shredded. Never overwrites. Then: scripts/apply-secrets.sh
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
target=secrets/platform-probe.sops.yaml
[[ ! -e $target ]] || die "$target exists already. Edit it with: sops $target"

declare -A tok
for m in pg valkey; do
  read -rsp "Kuma push URL for ${m} (hidden): " url; echo
  [[ $url =~ /api/push/([A-Za-z0-9]+) ]] || die "That is not a push URL (https://kuma.tail5d6999.ts.net/api/push/...). Nothing changed."
  tok[$m]=${BASH_REMATCH[1]}
done
[[ ${tok[pg]} != "${tok[valkey]}" ]] || die "The two monitors need different push URLs. Nothing changed."

tmp=$(mktemp /dev/shm/probe.XXXXXX)
trap 'shred -u "$tmp" 2>/dev/null || true' EXIT
cat > "$tmp" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: platform-probe
  namespace: data
type: Opaque
stringData:
  pg-token: ${tok[pg]}
  valkey-token: ${tok[valkey]}
YAML
sops encrypt --filename-override "$target" "$tmp" > "$target" || { rm -f "$target"; die "Could not encrypt $target"; }
chmod 644 "$target"
./scripts/check-encrypted.sh "$target"
for k in pg-token valkey-token; do
  printf '%s length: ' "$k"; sops decrypt --extract "[\"stringData\"][\"$k\"]" "$target" | wc -c
done
echo "OK: $target written. Next: scripts/apply-secrets.sh --check $target, then scripts/apply-secrets.sh $target"
