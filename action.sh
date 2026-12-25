#!/bin/bash
set -eu

: ${GITHUB_API_URL:=https://api.github.com}
: ${VERSION:=latest}
: ${REPO:=k3s-io/k3s}

if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  authz=("-H" "Authorization: Bearer ${GITHUB_TOKEN}")
else
  authz=()
fi

# Discard partial responses before retrying, especially for the installer.
download() {
  local attempt body status
  for attempt in 1 2 3; do
    if body=$(curl --silent --show-error --fail --location "$@"); then
      printf '%s\n' "$body"
      return 0
    else
      status=$?
    fi
    echo "curl attempt $attempt/3 failed (exit $status)" >&2
    if [[ $attempt != 3 ]]; then sleep "$attempt"; fi
  done
  return "$status"
}

# Fetch all K3s versions usable for the specified partial version.
# Even if the version is specific and complete, assume it is possibly partial.
# GitHub API caps per_page at 100, so loop pages until a short/empty page
# instead of relying on a fixed page count (k3s has far more than 500 releases).
versions=""
for page in $(seq 1 20) ; do
  url="${GITHUB_API_URL}/repos/${REPO}/releases?per_page=100&page=${page}"
  releases=$(download "${authz[@]}" "$url")
  count=$(jq <<< "$releases" 'length')
  versions+=$(jq <<< "$releases" '.[] | select(.prerelease==false) | .tag_name')
  versions+=$'\n'
  # Stop once we reach the last (short or empty) page.
  if [[ "$count" -lt 100 ]]; then
    break
  fi
done
versions_sorted=$(sort <<< "$versions" --field-separator=- --key=1,1rV --key=2,2rV)

echo "::group::All available K3s versions (newest on top)"
echo "$versions_sorted"
echo "::endgroup::"

# The "latest" version is not directly exposed, but we hard-code its meaning.
if [[ "${VERSION}" == "latest" ]]; then
  VERSION=$(jq --slurp <<< "$versions_sorted" --raw-output '.[0]')
fi

# The select only those versions that match the requested one.
# Do not rely on the parsed forms of the versions -- they may miss some parts.
# Rely only on the actual name of the version.
# TODO: LATER: Handle release candidates: v1.18.2-rc3+k3s1 must be before v1.18.2+k3s1.
versions_matching=$(jq --slurp <<< "$versions_sorted" --arg version "${VERSION}" '
  .[]
  | select((.|startswith($version + ".")) or
           (.|startswith($version + "-")) or
           (.|startswith($version + "+")) or
           (.==$version))
  ')

echo "::group::All matching K3s versions (newest on top)"
echo "$versions_matching"
echo "::endgroup::"

# Validate that we could identify the version (even a very specific one).
if [[ -z "$versions_matching" ]]; then
  echo "::error::No matching K3s versions were found."
  exit 1
fi

# Get the best possible (i.e. the latest) version of K3s/K8s.
K3S=$(jq --slurp <<< "$versions_matching" --raw-output '.[0]')
K8S=${K3S%%+*}

# Install K3d and start a K3s cluster. It takes 20 seconds usually.
# Name & args can be empty or multi-value. For this, they are not quoted.
if [[ "${K3D_TAG:-}" == "latest" ]]; then
  K3D_TAG=""
fi
installer=$(download https://raw.githubusercontent.com/rancher/k3d/main/install.sh)
TAG=${K3D_TAG:-} bash <<< "$installer"
k3d --version
K3D=$(k3d --version | grep -Po 'k3d version \K(v[\S]+)' || true )

# Communicate back to GitHub Actions.
echo "Detected k3d-version::${K3D}"
echo "Detected k3s-version::${K3S}"
echo "Detected k8s-version::${K8S}"
echo "k3d-version=${K3D}" >> $GITHUB_OUTPUT
echo "k3s-version=${K3S}" >> $GITHUB_OUTPUT
echo "k8s-version=${K8S}" >> $GITHUB_OUTPUT

remove_existing_cluster() {
  local name=${K3D_NAME:-k3s-default} clusters
  # A config file can supply its own name. Never guess which cluster to delete.
  if [[ -z ${K3D_NAME:-} && ${K3D_ARGS:-} =~ (^|[[:space:]])(-c|--config)(=|[[:space:]]) ]]; then
    return 0
  fi
  clusters=$(k3d cluster list -o json)
  if jq -e --arg name "$name" 'any(.[]?; .name == $name)' <<< "$clusters" >/dev/null; then
    echo "Removing existing cluster $name"
    k3d cluster delete "$name"
  fi
}

diagnose_port_conflict() {
  echo 'Listening sockets on the runner:'
  if command -v ss >/dev/null; then
    sudo -n ss -ltnup 2>/dev/null || ss -ltnup || true
  fi
  echo 'Running containers and published ports:'
  docker ps --format 'table {{.Names}}\t{{.Ports}}' || true
}

runner_proxy_on_443() {
  command -v ss >/dev/null || return 1
  { sudo -n ss -H -ltnp 'sport = :443' 2>/dev/null || ss -H -ltnp 'sport = :443'; } |
    grep -E ' 127\.0\.0\.2:443[[:space:]].*"outbound-proxy"' >/dev/null
}

create_cluster() (
  # Keep logs streaming and inspect only the current attempt.
  set -o pipefail
  log=$(mktemp)
  network_id=''
  cleanup() {
    rm -f "$log"
    if [[ -n $network_id ]]; then
      docker network rm "$network_id" || echo '::warning::Could not remove the temporary k3d network.'
    fi
  }
  trap cleanup EXIT

  args=("$@")
  mapping='443:443@loadbalancer'
  port_index=''
  for i in "${!args[@]}"; do
    case "${args[i]}" in
      --network|--network=*|--subnet|--subnet=*|--config|--config=*|-c|-c=*) port_index=''; break ;;
      -p|--port) if [[ ${args[i+1]:-} == "$mapping" ]]; then port_index=$((i+1)); fi ;;
    esac
  done

  for attempt in 1 2 3; do
    if [[ -n $port_index && -z $network_id ]] && runner_proxy_on_443; then
      # CoreDNS routes host.k3d.internal to this bridge. Keep localhost usable too.
      network="k3d-https-${log##*.}"
      network_id=$(docker network create --driver bridge "$network")
      gateway=$(docker network inspect --format '{{(index .IPAM.Config 0).Gateway}}' "$network_id")
      if [[ ! $gateway =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        echo '::error::Could not determine the Docker bridge IPv4 gateway.'
        exit 1
      fi
      echo "outbound-proxy owns 127.0.0.2:443. Publishing HTTPS on $gateway and 127.0.0.1 via $network."
      args=("${args[@]:0:port_index}" "$gateway:$mapping" -p "127.0.0.1:$mapping"
            "${args[@]:port_index+1}" --network "$network")
    fi
    if k3d cluster create "${args[@]}" 2>&1 | tee "$log"; then
      network_id='' # The running cluster still needs the bridge.
      exit 0
    else
      status=$?
    fi
    if ! grep -Eqi 'address already in use|port is already allocated' "$log"; then
      exit "$status"
    fi

    echo "::warning::Port conflict during k3d cluster creation (attempt $attempt/3)."
    diagnose_port_conflict
    if [[ $attempt == 3 ]]; then
      exit "$status"
    fi
    if ! grep -Fqi 'all changes have been rolled back' "$log"; then
      echo 'Skipping retry because k3d did not confirm rollback.'
      exit "$status"
    fi
    delay=$((attempt * 5))
    echo "Retrying cluster creation in ${delay}s..."
    sleep "$delay"
  done
)

# Start a cluster. It takes 20 seconds usually.
if [[ -z "${SKIP_CREATION}" ]]; then
  remove_existing_cluster
  create_cluster ${K3D_NAME:-} --wait --image=rancher/k3s:"${K3S//+/-}" ${K3D_ARGS:-}
else
  echo "Skipping the cluster creation. The cluster can be not fully ready yet."
fi

# Sometimes, the service account is not created immediately. Nice trick, but no:
# we need to wait until the cluster is fully ready before starting the tests.
if [[ -z "${SKIP_CREATION}" && -z "${SKIP_READINESS}" ]]; then
  echo "::group::Waiting for cluster readiness"
  if timeout 120s bash -c 'until kubectl get serviceaccount default -n default >/dev/null; do sleep 1; done'; then
    echo "::endgroup::"
  else
    status=$?
    echo "::endgroup::"
    if [[ $status == 124 ]]; then
      echo '::error::Timed out after 120 seconds waiting for ServiceAccount default in namespace default.'
    fi
    exit "$status"
  fi
else
  echo "Skipping the readiness wait. The cluster can be not fully ready yet."
fi
