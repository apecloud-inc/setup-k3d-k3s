#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
export VERSION=v1.33 K3D_NAME=kbcloud K3D_ARGS='' SKIP_CREATION='' SKIP_READINESS=''
export GITHUB_OUTPUT=/dev/null GITHUB_TOKEN=''
trace=$(mktemp)
export trace scenario
trap 'rm -f "$trace"' EXIT
curl() {
  local kind=installer
  if [[ $* == *releases* ]]; then kind=api; fi
  echo "$kind" >> "$trace"
  if [[ $scenario == "$kind-failure" || ( $scenario == retry && $(grep -cx "$kind" "$trace") == 1 ) ]]; then
    echo 'echo partial >> "$trace"'
    return 18
  fi
  if [[ $kind == api ]]; then
    echo '[{"tag_name":"v1.33.13+k3s2","prerelease":false}]'
  else
    echo 'echo installed >> "$trace"'
  fi
}
sort() { cat; }
sleep() { :; }
k3d() {
  echo "$*" >> "$trace"
  case "$1 ${2:-}" in
    'cluster list') echo '[{"name":"other"},{"name":"kbcloud"},{"name":"k3s-default"}]' ;;
    '--version ') echo 'k3d version v5.9.0' ;;
  esac
}
kubectl() { echo "$*" >> "$trace"; }
timeout() {
  echo "deadline $1" >> "$trace"
  if [[ $scenario == timeout ]]; then return 124; fi
  shift
  "$@"
}
export -f curl sort sleep k3d kubectl timeout
run_case() {
  scenario=$1
  : > "$trace"
  status=0
  output=$(bash action.sh 2>&1) || status=$?
  if [[ $status != "$2" ]] || grep -qx partial "$trace"; then
    echo "FAIL $scenario (exit $status)" >&2
    echo "$output" >&2
    exit 1
  fi
}
run_case retry 0
[[ $(grep -cx api "$trace") == 2 && $(grep -cx installer "$trace") == 2 ]]
grep -qx installed "$trace"
[[ $(grep '^cluster delete' "$trace") == 'cluster delete kbcloud' ]]
grep -qx 'get serviceaccount default -n default' "$trace"
for kind in api installer; do
  run_case "$kind-failure" 18
  [[ $(grep -cx "$kind" "$trace") == 3 ]]
  ! grep -Eq 'installed|^cluster ' "$trace" || exit 1
done
echo 'PASS download retries and failures'
K3D_NAME='' run_case default 0
[[ $(grep '^cluster delete' "$trace") == 'cluster delete k3s-default' ]]
K3D_NAME=new run_case fresh 0
! grep -q '^cluster delete' "$trace" || exit 1
K3D_NAME='' K3D_ARGS='--config cluster.yaml' run_case config 0
! grep -q '^cluster delete' "$trace" || exit 1
SKIP_CREATION=yes run_case skip 0
! grep -Eq '^cluster |^get ' "$trace" || exit 1
echo 'PASS targeted cleanup and skip-creation'
SKIP_READINESS=yes run_case skip_wait 0
! grep -Eq '^deadline |^get ' "$trace" || exit 1
run_case timeout 124
grep -qx 'deadline 120s' "$trace"
[[ $output == *'::error::'*120* ]]
echo 'PASS readiness deadline and skip-readiness'
