#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# See LICENSE at the root of this repository for full license text.

# The sender (sender = true): a throwaway machine beside a box, or a pod on a cluster's own sender node, that
# make soak and the experiments run the load test from, so a laptop's upload never caps a run. Sourced by
# bin/lite. lib/prove.sh and lib/cluster.sh hand a run here when the install has a sender; the load test, its
# judge and its report are the same as from the laptop, and the results come back to the run's folder.

# The load test as the sender runs it: its source without its environments or outputs, lib/prove.py, and the
# script that runs it there. $1 is the folder to fill.
sender_stage() {
  local stage="$1"
  mkdir -p "$stage/loadtest"
  tar -C "$LITE/../../utils/langsmith-load-test" --exclude .venv --exclude out --exclude __pycache__ --exclude '.*_cache' -cf - . |
    tar -C "$stage/loadtest" -xf -
  cp "$LITE/lib/prove.py" "$LITE/lib/sender_run.sh" "$stage/"
}

# The first admin's login, as the sender reads it once and removes it: never an argument, never a log.
sender_creds() {
  printf 'LITE_ADMIN_EMAIL=%q\nLITE_ADMIN_PASSWORD=%q\n' "$(json_get user <<<"$1")" "$(json_get password <<<"$1")"
}

uv_version() { uv --version | awk '{print $2}'; }
kubectl_version() { python3 -c 'import re,sys; print(re.match(r"v[0-9.]+", sys.argv[1])[0])' "$(yaml_pin k3s)"; }
yaml_pin() { python3 -c 'import sys; [print(l.split(":", 1)[1].strip()) for l in open(sys.argv[1]) if l.startswith(sys.argv[2] + ":")]' "$LITE/install/pins.yaml" "$1"; }

# --- a box's sender ----------------------------------------------------------------------------------

# The sender's {address, user, id, box_address}, or nothing on a box without one.
box_sender() {
  [[ "$(tf_eval var.cloud)" != baremetal ]] || return 0
  local s
  s="$(host_tf output -json sender 2>/dev/null)" || return 0
  [[ -n "$s" && "$s" != null ]] && printf '%s' "$s"
  return 0
}

# The sender's ssh host key, read from its console as the box's is (lib/console_key.py) and kept by its id, so
# a new sender is read again and the same one is not.
sender_host_key() {
  local id="$1" kept="$INSTALL_DIR/sender_host_key"
  if [[ -f "$kept" && "$(cut -d' ' -f1 "$kept")" == "$id" ]]; then
    cut -d' ' -f2- "$kept"
    return 0
  fi
  local key
  key="$(CLOUD="$(tf_eval var.cloud)" console_host_key "$id")" || return 1
  (umask 077 && printf '%s %s\n' "$id" "$key" >"$kept")
  printf '%s\n' "$key"
}

# box_sender_prove SENDER WORK MODE LOGINS FRONTEND -- prove.py's arguments: the run on the box's sender. The
# sender reaches the box over ssh with the laptop's agent, holding the login key alone, forwarded to it.
box_sender_prove() {
  local sender="$1" work="$2" mode="$3" logins="$4" frontend="$5"
  shift 6
  local addr user box stage known agent
  addr="$(json_get address <<<"$sender")" user="$(json_get user <<<"$sender")" box="$(json_get box_address <<<"$sender")"
  known="$work/sender_known_hosts"
  printf '%s %s\n' "$addr" "$(sender_host_key "$(json_get id <<<"$sender")")" >"$known" || return 1
  # An agent of the run's own, holding the box's login key and nothing else, killed with the run's tunnels.
  agent="$(ssh-agent -s)" || return 1
  eval "$agent" >/dev/null
  TUNNELS+=("$SSH_AGENT_PID")
  ssh-add -q "$INSTALL_DIR/login_key" 2>/dev/null || { echo "the login key could not be added to the run's ssh agent"; return 1; }
  SENDER_SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$known" -o IdentitiesOnly=yes -i "$INSTALL_DIR/login_key" "$user@$addr")
  stage="$work/.sender"
  (umask 077 && sender_stage "$stage") || return 1
  # The box as the sender sees it: its private address, with the host key the laptop pinned for the box, and
  # the operator's kubeconfig pointed at the sender's end of the tunnel.
  printf '%s %s\n' "$box" "$(json_get host host_key <"$INSTALL_DIR/host.auto.tfvars.json")" >"$stage/box_known_hosts"
  box_kubeconfig "$stage/kubeconfig" 16443 || return 1
  run sender-copy "the load test to the sender" sender_ship "$stage"
  rm -rf "$stage"
  sender_creds "$logins" | "${SENDER_SSH[@]}" 'umask 077; cat > lite-run/creds' || return 1
  local status=0
  ssh -A "${SENDER_SSH[@]:1}" bash lite-run/sender_run.sh "$(uv_version)" "$(kubectl_version)" "$mode" \
    "http://127.0.0.1:18080" "$user" "$box" "$frontend" -- "$@" || status=$?
  "${SENDER_SSH[@]}" 'tar -C lite-run/out -cf - .' | tar -C "$work" -xf - || warn "the run's results could not be fetched from the sender"
  "${SENDER_SSH[@]}" 'rm -rf lite-run' || true
  return "$status"
}

sender_pod_ship() {
  tar -C "$1" -czf - . | kube -n "$2" exec -i "$3" -- sh -c 'mkdir -p /tmp/lite-run && tar -C /tmp/lite-run -xzf -'
}

sender_ship() {
  tar -C "$1" -czf - . | "${SENDER_SSH[@]}" 'rm -rf lite-run && mkdir -p lite-run && tar -C lite-run -xzf -'
}

# --- a cluster's sender ------------------------------------------------------------------------------

# cluster_sender_prove SENDER WORK MODE LOGINS ENDPOINT -- prove.py's arguments: the run in a pod on the sender
# node, as the sender's ServiceAccount, sending to the tenant's own domain.
cluster_sender_prove() {
  local sender="$1" work="$2" mode="$3" logins="$4" endpoint="$5"
  shift 6
  local ns pod stage overrides status=0
  ns="$(json_get namespace <<<"$sender")"
  pod="lite-sender-$(date -u +%Y%m%d%H%M%S)"
  overrides="$(python3 - "$sender" "$pod" <<'PY'
import json, sys
s, pod = json.loads(sys.argv[1]), sys.argv[2]
spec = {
    "serviceAccountName": s["service_account"],
    "restartPolicy": "Never",
    "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "runAsGroup": 65532, "fsGroup": 65532,
                        "seccompProfile": {"type": "RuntimeDefault"}},
    "tolerations": [{"key": s["key"], "operator": "Equal", "value": "true", "effect": "NoSchedule"}],
    "containers": [{
        "name": "sender", "image": s["image"], "command": ["sleep", "86400"], "workingDir": "/tmp",
        "env": [{"name": "HOME", "value": "/tmp"}],
        "resources": {"requests": {"cpu": "2", "memory": "4Gi"}, "limits": {"memory": "12Gi"}},
        "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
    }],
}
if s["pinned"]:
    spec["nodeSelector"] = {s["key"]: "true"}
print(json.dumps({"apiVersion": "v1", "metadata": {"name": pod}, "spec": spec}))
PY
)" || return 1
  run sender-pod "a pod on the sender node" kube -n "$ns" run "$pod" --image="$(json_get image <<<"$sender")" --restart=Never --overrides="$overrides"
  # shellcheck disable=SC2064  # the pod's name now
  trap "kube -n '$ns' delete pod '$pod' --wait=false >/dev/null 2>&1" EXIT
  run sender-ready "the sender pod running" kube -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout=600s
  stage="$work/.sender"
  (umask 077 && sender_stage "$stage") || return 1
  run sender-copy "the load test to the sender pod" sender_pod_ship "$stage" "$ns" "$pod"
  rm -rf "$stage"
  sender_creds "$logins" | kube -n "$ns" exec -i "$pod" -- sh -c 'umask 077; cat > /tmp/lite-run/creds' || return 1
  kube -n "$ns" exec "$pod" -- bash /tmp/lite-run/sender_run.sh "$(uv_version)" "$(json_get kubectl <<<"$sender")" "$mode" "$endpoint" -- "$@" || status=$?
  kube -n "$ns" exec "$pod" -- tar -C /tmp/lite-run/out -cf - . | tar -C "$work" -xf - || warn "the run's results could not be fetched from the sender pod"
  return "$status"
}
