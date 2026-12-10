#!/usr/bin/env bash
# terraform-validate.sh <file>... — run `terraform validate` in each stack (terraform/<stack>/)
# the files belong to. Run by pre-commit. Needs no credentials: init skips the backend, and
# validate never configures the provider. The lock file must already match (-lockfile=readonly).
# Since Step 2 the stacks use the pg backend: `init -backend=false` would reuse the backend
# already initialised in <stack>/.terraform and try to connect to Postgres. So each run gets a
# throwaway TF_DATA_DIR (no backend at all), and reuses the stack's installed providers as a
# read-only plugin cache instead of downloading them again.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail=0
for dir in $(printf '%s\n' "$@" | sed -nE 's#^(terraform/[^/]+)/.*#\1#p' | sort -u); do
  [[ -d $dir ]] || continue   # stack deleted in this commit
  data="$tmp/${dir//\//_}"
  cache=$PWD/$dir/.terraform/providers
  env=(TF_DATA_DIR="$data")
  [[ -d $cache ]] && env+=(TF_PLUGIN_CACHE_DIR="$cache")
  if ! out=$(env "${env[@]}" terraform -chdir="$dir" init -backend=false -input=false -lockfile=readonly 2>&1); then
    printf '%s: terraform init failed\n%s\n' "$dir" "$out"; fail=1; continue
  fi
  env "${env[@]}" terraform -chdir="$dir" validate -no-color || fail=1
done
exit "$fail"
