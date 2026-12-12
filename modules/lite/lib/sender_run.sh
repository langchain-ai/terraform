#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# See LICENSE at the root of this repository for full license text.

# The load test, run on a sender: a box's sender machine, or a cluster's sender pod. lib/sender.sh ships this
# folder (the load test's tracked files, lib/prove.py, this script, and on a box a kubeconfig holding a
# short-lived token and the box's pinned host key) and the first admin's login, as creds, then runs:
#
#   sender_run.sh UV_VERSION KUBECTL_VERSION MODE ENDPOINT [BOX_USER BOX_ADDRESS FRONTEND] -- prove.py's arguments
#
# On a box (BOX_ADDRESS given) it first opens one ssh session to the box, with the operator's agent forwarded
# from the laptop, carrying the box's Kubernetes API and LangSmith's frontend here, as the laptop's own tunnels
# do; then it drops the agent, so nothing the load test runs can reach it. In a cluster pod kubectl reads the
# cluster as the pod's ServiceAccount. The results are left in out/ for lib/sender.sh to fetch.
#
#   -h   print this header

set -uo pipefail
[[ "${1:-}" == -h ]] && { sed -n '4,16p' "$0"; exit 0; }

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
export PATH="$here/bin:$PATH"
mkdir -p "$here/bin" "$here/out"

case "$(uname -m)" in
  x86_64) arch=amd64 triple=x86_64-unknown-linux-gnu ;;
  aarch64) arch=arm64 triple=aarch64-unknown-linux-gnu ;;
  *) echo "the sender's architecture, $(uname -m), is not amd64 or arm64"; exit 1 ;;
esac

# fetch URL FILE: the file, and its published sha256 checked, or nothing: a binary the sender runs is never
# taken on trust, and a piped installer ran whatever its host served.
fetch() {
  python3 - "$1" "$2" <<'PY'
import hashlib, sys, urllib.request
url, path = sys.argv[1], sys.argv[2]
data = urllib.request.urlopen(url, timeout=60).read()
want = urllib.request.urlopen(url + ".sha256", timeout=60).read().decode().split()[0]
if hashlib.sha256(data).hexdigest() != want:
    sys.exit(f"{url}: its sha256 does not match the one published beside it")
open(path, "wb").write(data)
PY
}

# uv at the laptop's version and kubectl at the cluster's, each checked against its published sha256.
if [[ ! -x "$here/bin/uv" ]]; then
  if ! fetch "https://github.com/astral-sh/uv/releases/download/$uv_version/uv-$triple.tar.gz" "$here/uv.tar.gz" ||
    ! tar -xzf "$here/uv.tar.gz" -C "$here/bin" --strip-components 1 "uv-$triple/uv"; then
    echo "uv $uv_version could not be fetched and checked on the sender"
    exit 1
  fi
  rm -f "$here/uv.tar.gz"
fi
if [[ ! -x "$here/bin/kubectl" ]]; then
  if ! fetch "https://dl.k8s.io/release/$kubectl_version/bin/linux/$arch/kubectl" "$here/bin/kubectl"; then
    echo "kubectl $kubectl_version could not be fetched and checked on the sender"
    exit 1
  fi
  chmod 755 "$here/bin/kubectl"
fi

if [[ -n "$box_address" ]]; then
  ssh -N -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
    -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$here/box_known_hosts" \
    -L 127.0.0.1:16443:127.0.0.1:6443 -L "127.0.0.1:18080:$frontend" "$box_user@$box_address" &
  tunnel=$!
  trap 'kill "$tunnel" 2>/dev/null; rm -f "$here/kubeconfig"' EXIT
  export KUBECONFIG="$here/kubeconfig"
  up=""
  for _ in $(seq 60); do
    if python3 -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=5)' "$endpoint/api/v1/info" 2>/dev/null; then
      up=1
      break
    fi
    kill -0 "$tunnel" 2>/dev/null || { echo "ssh from the sender to the box at $box_address ended: is its ssh open to the sender?"; exit 1; }
    sleep 1
  done
  [[ -n "$up" ]] || { echo "LangSmith did not answer through the sender's tunnel to the box in 60 s"; exit 1; }
fi
# The tunnel is up: the agent forwarded for it goes, so a package the load test pulls cannot use it.
unset SSH_AUTH_SOCK

# The login, read once and removed, and given to prove.py's process alone.
LITE_ADMIN_EMAIL="" LITE_ADMIN_PASSWORD=""
# shellcheck disable=SC1091  # written by lib/sender.sh for this run
. "$here/creds"
rm -f "$here/creds"
touch "$here/started"
LITE_ADMIN_EMAIL="$LITE_ADMIN_EMAIL" LITE_ADMIN_PASSWORD="$LITE_ADMIN_PASSWORD" \
  python3 "$here/prove.py" "$mode" --endpoint "$endpoint" --loadtest "$here/loadtest" --out "$here/out" "$@"
