#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# See LICENSE at the root of this repository for full license text.

# The load test, run on a sender: a box's sender machine, or a cluster's sender pod. lib/sender.sh ships this
# folder (the load test, lib/prove.py, this script, and on a box the kubeconfig and the box's pinned host key)
# and the first admin's login, as creds, then runs:
#
#   sender_run.sh UV_VERSION KUBECTL_VERSION MODE ENDPOINT [BOX_USER BOX_ADDRESS FRONTEND] -- prove.py's arguments
#
# On a box (BOX_ADDRESS given) it first opens one ssh session to the box, with the operator's agent forwarded
# from the laptop, carrying the box's Kubernetes API and LangSmith's frontend to this machine, as the laptop's
# own tunnels do; the login key never lands here. In a cluster pod kubectl reads the cluster as the pod's
# ServiceAccount. The results are left in out/ for lib/sender.sh to fetch.
#
#   -h   print this header

set -uo pipefail
[[ "${1:-}" == -h ]] && { sed -n '4,15p' "$0"; exit 0; }

here="$(cd "$(dirname "$0")" && pwd)"
uv_version="$1" kubectl_version="$2" mode="$3" endpoint="$4"
shift 4
box_user="" box_address="" frontend=""
if [[ "${1:-}" != -- ]]; then
  box_user="$1" box_address="$2" frontend="$3"
  shift 3
fi
shift
export HOME="${HOME:-/tmp}"
export PATH="$here/bin:$HOME/.local/bin:$PATH"
mkdir -p "$here/bin" "$here/out"

# uv at the laptop's version, and kubectl at the cluster's minor: pip where Python has it (the pod's image),
# uv's installer where it does not (Ubuntu's own Python refuses pip installs).
if ! command -v uv >/dev/null; then
  python3 -m pip install --quiet --user "uv==$uv_version" 2>/dev/null ||
    curl -LsSf "https://astral.sh/uv/$uv_version/install.sh" | sh >/dev/null ||
    { echo "uv $uv_version could not be installed on the sender"; exit 1; }
fi
if ! command -v kubectl >/dev/null; then
  arch="$(uname -m)"
  [[ "$arch" == x86_64 ]] && arch=amd64
  [[ "$arch" == aarch64 ]] && arch=arm64
  python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' \
    "https://dl.k8s.io/release/$kubectl_version/bin/linux/$arch/kubectl" "$here/bin/kubectl" ||
    { echo "kubectl $kubectl_version could not be fetched to the sender"; exit 1; }
  chmod 755 "$here/bin/kubectl"
fi

# The login, read once and removed: it never sits in an argument or the environment of another process.
set -a
# shellcheck disable=SC1091  # written by lib/sender.sh for this run
. "$here/creds"
set +a
rm -f "$here/creds"

if [[ -n "$box_address" ]]; then
  ssh -N -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
    -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$here/box_known_hosts" \
    -L 127.0.0.1:16443:127.0.0.1:6443 -L "127.0.0.1:18080:$frontend" "$box_user@$box_address" &
  tunnel=$!
  trap 'kill "$tunnel" 2>/dev/null; rm -f "$here/kubeconfig"' EXIT
  export KUBECONFIG="$here/kubeconfig"
  for _ in $(seq 60); do
    python3 -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=5)' "$endpoint/api/v1/info" 2>/dev/null && break
    kill -0 "$tunnel" 2>/dev/null || { echo "ssh from the sender to the box at $box_address ended: is its ssh open to the sender?"; exit 1; }
    sleep 1
  done
fi

python3 "$here/prove.py" "$mode" --endpoint "$endpoint" --loadtest "$here/loadtest" --out "$here/out" "$@"
