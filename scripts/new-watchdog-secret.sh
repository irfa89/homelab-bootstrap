#!/usr/bin/env bash
# new-watchdog-secret.sh — store the Kuma push URL for Prometheus' Watchdog, encrypted (doc 19 step 5):
#   secrets/alertmanager-kuma.sops.yaml  (Secret observability/alertmanager-kuma, key "url")
# First create a Push monitor in Uptime Kuma: name prometheus-watchdog, group platform, heartbeat 300 s,
# retries 0. Paste its push URL when asked (input hidden); only the token is kept, and the URL is rebuilt
# with Kuma's in-cluster address (Alertmanager -> Service uptime-kuma -> pi4, the pg-backup path).
# Alertmanager reads it with webhook url_file. No plaintext on disk except a shredded /dev/shm file.
# Never overwrites. Then: scripts/apply-secrets.sh secrets/alertmanager-kuma.sops.yaml
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
target=secrets/alertmanager-kuma.sops.yaml
[[ ! -e $target ]] || die "$target exists already. Edit it with: sops $target"

read -rsp "Kuma push URL for prometheus-watchdog (hidden): " url; echo
[[ $url =~ /api/push/([A-Za-z0-9]+) ]] || die "That is not a push URL (https://kuma.tail5d6999.ts.net/api/push/...). Nothing changed."
tok=${BASH_REMATCH[1]}
unset url

tmp=$(mktemp /dev/shm/watchdog.XXXXXX)
trap 'shred -u "$tmp" 2>/dev/null || true' EXIT
cat > "$tmp" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: alertmanager-kuma
  namespace: observability
type: Opaque
stringData:
  url: http://uptime-kuma.observability.svc.cluster.local:3001/api/push/${tok}?status=up&msg=watchdog
YAML
unset tok
sops encrypt --filename-override "$target" "$tmp" > "$target" || { rm -f "$target"; die "Could not encrypt $target"; }
chmod 644 "$target"
./scripts/check-encrypted.sh "$target"
printf 'url length: '; sops decrypt --extract '["stringData"]["url"]' "$target" | wc -c
printf 'url prefix: '; sops decrypt --extract '["stringData"]["url"]' "$target" | cut -c1-63; echo
echo "OK: $target written. Next: scripts/apply-secrets.sh --check $target, then scripts/apply-secrets.sh $target"
