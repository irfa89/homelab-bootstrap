#!/usr/bin/env bash
# check-encrypted.sh <file>... — fail if a file in secrets/, or a terraform/**/*.env file, holds
# anything SOPS has not encrypted. Run by pre-commit. Never prints values and does not need the
# age key.
set -euo pipefail

fail=0
for f in "$@"; do
  if [[ $f == terraform/* ]]; then
    # Terraform credentials: a whole-file dotenv, so every line is a sops_* field or ENC[...].
    if [[ $f != terraform/*/creds.sops.env ]]; then
      echo "$f: Terraform credentials go in <stack>/creds.sops.env only"; fail=1; continue
    fi
    if ! sops filestatus "$f" 2>/dev/null | jq -e .encrypted >/dev/null; then
      echo "$f: not encrypted (sops encrypt -i $f)"; fail=1; continue
    fi
    awk -v f="$f" '
      /^sops_mac=ENC\[AES256_GCM,.*\]$/                 { mac = 1; next }
      /^(#|$)/ || /^sops_/                              { next }
      !/^[A-Za-z_][A-Za-z0-9_]*=ENC\[AES256_GCM,.*\]$/   { printf "%s:%d: plaintext value\n", f, NR; rc = 1 }
      END { if (!mac) { printf "%s: no sops_mac\n", f; rc = 1 }; exit rc }
    ' "$f" || fail=1
    continue
  fi
  if [[ $f != *.sops.yaml ]]; then
    echo "$f: only *.sops.yaml files belong in secrets/"; fail=1; continue
  fi
  # `sops filestatus` only looks for the sops metadata, so a plaintext line added by hand would
  # pass. Check each value under data/stringData as well.
  if ! sops filestatus "$f" 2>/dev/null | jq -e .encrypted >/dev/null; then
    echo "$f: not encrypted (sops encrypt -i $f)"; fail=1; continue
  fi
  awk -v f="$f" '
    /^kind:/                            { kinds++; if ($0 != "kind: Secret") bad("not a Secret") }
    /^[^ ]/                             { in_values = 0 }
    /^["\047]?(data|stringData)["\047]?[ ]*:/ {
      blocks++; in_values = 1
      if ($0 !~ /^(data|stringData):$/) bad("values must be in a block, one per line")
      next
    }
    in_values && NF && !/^ +(#|[A-Za-z0-9._-]+: )ENC\[AES256_GCM,.*\]$/ { bad("plaintext value") }
    function bad(why) { printf "%s:%d: %s\n", f, NR, why; rc = 1 }
    END { if (!kinds || kinds != blocks) bad("expected one data/stringData block per Secret"); exit rc }
  ' "$f" || fail=1
done
exit "$fail"
