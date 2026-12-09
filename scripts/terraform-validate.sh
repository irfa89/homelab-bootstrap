#!/usr/bin/env bash
# terraform-validate.sh <file>... — run `terraform validate` in each stack (terraform/<stack>/)
# the files belong to. Run by pre-commit. Needs no credentials: init skips the backend, and
# validate never configures the provider. The lock file must already match (-lockfile=readonly).
set -euo pipefail

fail=0
for dir in $(printf '%s\n' "$@" | sed -nE 's#^(terraform/[^/]+)/.*#\1#p' | sort -u); do
  [[ -d $dir ]] || continue   # stack deleted in this commit
  if ! out=$(terraform -chdir="$dir" init -backend=false -input=false -lockfile=readonly 2>&1); then
    printf '%s: terraform init failed\n%s\n' "$dir" "$out"; fail=1; continue
  fi
  terraform -chdir="$dir" validate -no-color || fail=1
done
exit "$fail"
