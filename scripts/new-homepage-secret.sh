#!/usr/bin/env bash
# new-homepage-secret.sh — store the Argo CD token for Homepage's widget, encrypted (doc 20 stage 2):
#   secrets/homepage.sops.yaml  (Secret apps/homepage-widgets, key HOMEPAGE_VAR_ARGOCD_TOKEN)
# First: Argo CD UI > Settings > Accounts > homepage > Generate New. Paste the token when asked (input hidden).
# It is tested before it is stored: it must list the apps and must NOT be able to read clusters.
# No plaintext on disk except shredded /dev/shm files. Never overwrites (new token: rm the file, run again).
# Then: scripts/apply-secrets.sh secrets/homepage.sops.yaml
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
cd "$(dirname "$0")/.."
target=secrets/homepage.sops.yaml
argocd=https://argocd.tail5d6999.ts.net
[[ ! -e $target ]] || die "$target exists already. New token: rm it and run this again."

read -rsp "Argo CD token for account homepage (hidden): " tok; echo
[[ $tok =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] || die "That is not an Argo CD token (three parts with dots). Nothing changed."

tmp=$(mktemp /dev/shm/homepage.XXXXXX)
trap 'shred -u "$tmp" 2>/dev/null || true' EXIT
# The token reaches curl on stdin (-K -), not as an argument.
api() { printf 'header = "Authorization: Bearer %s"\n' "$tok" | curl -sS -m 15 -K - "$argocd$1"; }
apps=$(api '/api/v1/applications?fields=items.metadata.name' | jq -r '(.items // []) | length') || die "Argo CD did not answer. Nothing changed."
(( apps > 0 )) || die "The token can't list the apps (is gitops/bootstrap/argocd.yaml applied?). Nothing changed."
clusters=$(api /api/v1/clusters | jq -r '(.items // []) | length') || die "Argo CD did not answer. Nothing changed."
(( clusters == 0 )) || die "The token can read more than apps. Use one from the account homepage. Nothing changed."

cat > "$tmp" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: homepage-widgets
  namespace: apps
type: Opaque
stringData:
  HOMEPAGE_VAR_ARGOCD_TOKEN: ${tok}
YAML
unset tok
sops encrypt --filename-override "$target" "$tmp" > "$target" || { rm -f "$target"; die "Could not encrypt $target"; }
chmod 644 "$target"
./scripts/check-encrypted.sh "$target"
echo "OK: the token sees $apps apps and nothing else; $target written."
echo "Next: scripts/apply-secrets.sh $target"
