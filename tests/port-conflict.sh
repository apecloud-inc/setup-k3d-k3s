#!/usr/bin/env bash
set -eu

# Exercise the action without network access, Docker, or real delays.
cd "$(dirname "$0")/.."
export VERSION=v1.33 K3D_NAME=kbcloud SKIP_CREATION='' SKIP_READINESS=''
export K3D_ARGS='-p 443:443@loadbalancer -p 80:80@loadbalancer --agents 3'
export GITHUB_OUTPUT=/dev/null GITHUB_TOKEN=''
curl() {
  if [[ "$*" == *releases* ]]; then
    echo '[{"tag_name":"v1.33.13+k3s2","prerelease":false}]'
  fi
}
sort() { cat; } # Single release fixture, including on macOS without GNU sort.
kubectl() { echo ready >&2; }
sleep() { echo "pause $1"; }
sudo() { return 1; }
ss() {
  if [[ $scenario == proxy* ]]; then
    echo 'LISTEN 0 4096 127.0.0.2:443 0.0.0.0:* users:(("outbound-proxy",pid=2165,fd=4))'
  else
    echo listeners
  fi
}
docker() {
  case "$1 $2" in
    'network create') echo "network-created" >&2; echo test-network-id ;;
    'network inspect') echo 172.29.0.1 ;;
    'network rm') echo "removed $3" ;;
    *) echo containers ;;
  esac
}
k3d() {
  case "$1 ${2:-}" in
    'cluster list') echo '[{"name":"other"},{"name":"kbcloud"}]' ;;
    'cluster delete') [[ $3 == kbcloud ]] || return 1; echo cleanup ;;
    'cluster create')
      echo "create $*"
      case "$scenario" in
        success|proxy_custom) return 0 ;;
        proxy*)
          if [[ "$*" == *'-p 172.29.0.1:443:443@loadbalancer -p 127.0.0.1:443:443@loadbalancer -p 80:80@loadbalancer --agents 3 --network k3d-'* ]]; then
            if [[ $scenario == proxy_failure ]]; then return 9; fi
            return 0
          fi ;;
        transient) if [[ -s "$attempted" ]]; then return 0; fi ;;
        mixed) if [[ -s "$attempted" ]]; then echo 'image pull failed' >&2; return 8; fi ;;
        unrelated) echo 'image pull failed' >&2; return 7 ;;
      esac
      echo tried > "$attempted"
      echo 'failed to bind host port 0.0.0.0:443/tcp: address already in use' >&2
      if [[ "$scenario" != incomplete ]]; then
        echo 'Cluster creation FAILED, all changes have been rolled back!' >&2
      fi
      return 7 ;;
    *) echo 'k3d version v5.9.0' ;;
  esac
}
export -f curl sort kubectl sleep sudo ss docker k3d
attempted=$(mktemp)
export attempted scenario
trap 'rm -f "$attempted"' EXIT

check() {
  scenario=$1
  : > "$attempted"
  status=0
  output=$(bash action.sh 2>&1) || status=$?
  if [[ $status != "$2" || $(grep -Fxc "create cluster create kbcloud --wait --image=rancher/k3s:v1.33.13-k3s2 $K3D_ARGS" <<< "$output") != "$3" ||
        $(grep -xc cleanup <<< "$output") != 1 || $(grep -c '^pause ' <<< "$output") != $(( $3 - 1 )) ||
        $(grep -xc listeners <<< "$output") != "$4" || $(grep -xc containers <<< "$output") != "$4" ||
        $(grep -xc ready <<< "$output") != "$5" ]]; then
    echo "FAIL $scenario (exit $status)" >&2
    echo "$output" >&2
    exit 1
  fi
  echo "PASS $scenario"
}

# scenario, exit status, creates, diagnostics, readiness checks
check success    0 1 0 1
check transient  0 2 1 1
check persistent 7 3 3 0
check incomplete 7 1 1 0
check unrelated  7 1 0 0
check mixed      8 2 1 0

K3D_ARGS="$K3D_ARGS --network existing" check proxy_custom 0 1 0 1
K3D_ARGS='-p 127.0.0.1:443:443@loadbalancer' check proxy_custom 0 1 0 1

for scenario in proxy proxy_failure; do
  status=0
  output=$(bash action.sh 2>&1) || status=$?
  echo "$output"
  [[ $(grep -c '^create ' <<< "$output") == 1 ]]
  [[ $(grep -xc network-created <<< "$output") == 1 ]]
  if [[ $scenario == proxy ]]; then
    [[ $status == 0 && $output != *'removed '* && $output == *ready* ]]
  else
    [[ $status == 9 && $output == *'removed test-network-id'* ]]
  fi
  echo "PASS $scenario"
done
