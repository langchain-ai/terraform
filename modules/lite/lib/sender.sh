#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# See LICENSE at the root of this repository for full license text.

# The sender (sender = true): a throwaway machine beside a box, or a pod on a cluster's own sender node, that
# make soak and the experiments run the load test from, so a laptop's upload never caps a run. Sourced by
# bin/lite. lib/prove.sh and lib/cluster.sh hand a run here when the install has a sender; the load test, its
# judge and its report are the same as from the laptop, and the results come back to the run's folder.

# The load test as the sender runs it: the files git tracks of it, never a developer's .env or results beside
# them, then lib/prove.py and the script that runs it there. $1 is the folder to fill.
sender_stage() {
  local stage="$1" src="$LITE/../../utils/langsmith-load-test"
  mkdir -p "$stage/loadtest"
  git -C "$src" ls-files -z | (cd "$src" && xargs -0 tar -cf -) | tar -C "$stage/loadtest" -xf - ||
    { echo "the load test's files could not be staged: is this a clone of the repository?"; return 1; }
  cp "$LITE/lib/prove.py" "$LITE/lib/sender_run.sh" "$stage/"
}

# The first admin's login, as the sender reads it once and removes it: never an argument, never a log.
sender_creds() {
  printf 'LITE_ADMIN_EMAIL=%q\nLITE_ADMIN_PASSWORD=%q\n' "$(json_get user <<<"$1")" "$(json_get password <<<"$1")"
}

uv_version() { uv --version | awk '{print $2}'; }
kubectl_version() { python3 -c 'import re,sys; print(re.match(r"v[0-9.]+", sys.argv[1])[0])' "$(yaml_pin k3s)"; }
yaml_pin() { python3 -c 'import sys; [print(l.split(":", 1)[1].strip()) for l in open(sys.argv[1]) if l.startswith(sys.argv[2] + ":")]' "$LITE/install/pins.yaml" "$1"; }

# The run's arguments as one remote shell string: ssh joins its arguments with spaces, and the remote shell
# would split any that held one.
quoted() { printf '%q ' "$@"; }

# --- a box's sender ----------------------------------------------------------------------------------

# The sender's {address, user, id, box_address}, or nothing on a box that asks for none. CLOUD is the box's own
# here: verify and soak never set it, and the lookup read as no sender, so a run with sender = true sent from
# the laptop. One that asks for a sender and has none fails rather than send from here; it runs in a command
# substitution, so its caller returns on the failure.
box_sender() {
  local CLOUD s
  CLOUD="$(tf_eval var.cloud)"
  [[ "$CLOUD" != baremetal && "$(tf_eval var.sender)" == true ]] || return 0
  s="$(host_tf output -json sender 2>/dev/null)" || s=""
  [[ -n "$s" && "$s" != null ]] || fail "the install asks for a sender, and box/$CLOUD has none" "make up makes it."
  printf '%s' "$s"
}

# The sender's ssh host key, read from its console as the box's is (lib/console_key.py) and kept by its id, so
# a new sender is read again and the same one is not.
sender_host_key() {
  local id="$1" kept="$INSTALL_DIR/sender_host_key" key
  if [[ -f "$kept" && "$(cut -d' ' -f1 "$kept")" == "$id" ]]; then
    cut -d' ' -f2- "$kept"
    return 0
  fi
  key="$(CLOUD="$(tf_eval var.cloud)" console_host_key "$id")" || return 1
  (umask 077 && printf '%s %s\n' "$id" "$key" >"$kept")
  printf '%s\n' "$key"
}

# The kubeconfig the sender gets: the box's API at its end of the tunnel, the box's CA, and a token of the
# sender's account minted for this run, which expires and can mint nothing. Built from those alone and written
# once: copied from the operator's file and its token swapped, the operator's own credential sat on disk first,
# and stayed there when the mint failed (Robin, @robin-agent, terraform#591). $1 the file, $2 its port.
sender_kubeconfig() {
  local token ca
  token="$(kubectl -n kube-system create token langsmith-lite-sender --duration=12h)" || { echo "a token for the run could not be made"; return 1; }
  # shellcheck disable=SC2016  # expands on the box
  ca="$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" 'cat "$HOME/.kube/langsmith-lite.yaml"' |
    python3 -c 'import re,sys; m = re.search(r"certificate-authority-data: \"([^\"]+)\"", sys.stdin.read()); print(m.group(1) if m else "")')"
  [[ -n "$ca" ]] || { echo "the box's kubeconfig holds no CA to build the sender's from"; return 1; }
  (umask 077 && cat >"$1" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: langsmith-lite
    cluster: { server: "https://127.0.0.1:$2", certificate-authority-data: "$ca" }
users:
  - name: langsmith-lite-sender
    user: { token: "$token" }
contexts:
  - name: langsmith-lite
    context: { cluster: langsmith-lite, user: langsmith-lite-sender }
current-context: langsmith-lite
EOF
  )
}

# box_sender_prove SENDER WORK MODE LOGINS FRONTEND -- prove.py's arguments: the run on the box's sender. The
# sender reaches the box over ssh with the laptop's agent, holding the login key alone, forwarded to it.
box_sender_prove() {
  local sender="$1" work="$2" mode="$3" logins="$4" frontend="$5"
  shift 6
  local addr user box stage known agent status=0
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
  SENDER_STAGE="$stage"
  (umask 077 && sender_stage "$stage") || return 1
  # The box as the sender sees it: its private address, with the host key the laptop pinned for the box.
  printf '%s %s\n' "$box" "$(json_get host host_key <"$INSTALL_DIR/host.auto.tfvars.json")" >"$stage/box_known_hosts"
  run sender-kube "a token for the run, for the sender" sender_kubeconfig "$stage/kubeconfig" 16443
  run sender-copy "the load test to the sender" sender_ship "$stage"
  rm -rf "$stage"
  sender_creds "$logins" | "${SENDER_SSH[@]}" 'umask 077; cat > lite-run/creds' || return 1
  # Stopped part way (Ctrl-C), the run on the sender is stopped too, so prove.py revokes its key, and the
  # sender keeps nothing of it.
  trap 'sender_stop; exit 130' INT TERM
  sender_stall_when_started
  ssh -A "${SENDER_SSH[@]:1}" "bash lite-run/sender_run.sh $(quoted "$(uv_version)" "$(kubectl_version)" "$mode" \
    "http://127.0.0.1:18080" "$user" "$box" "$frontend" -- "$@")" || status=$?
  trap - INT TERM
  "${SENDER_SSH[@]}" 'tar -C lite-run/out -cf - .' | tar -C "$work" -xf - || warn "the run's results could not be fetched from the sender"
  "${SENDER_SSH[@]}" 'rm -rf lite-run' || true
  return "$status"
}

sender_ship() {
  tar -C "$1" -czf - . | "${SENDER_SSH[@]}" 'rm -rf lite-run && mkdir -p lite-run && tar -C lite-run -xzf -'
}

sender_stop() {
  # The brackets keep each pattern from matching the shell that runs it: pkill -f lite-run/sender_run.sh killed
  # that shell first, and rm never ran, leaving the login and the token on the sender (Robin, terraform#591).
  "${SENDER_SSH[@]}" "pkill -INT -f '[l]ite-run/prove.py'; sleep 5; pkill -f '[l]ite-run/sender_run.sh'; rm -rf lite-run" >/dev/null 2>&1 || true
  rm -rf "${SENDER_STAGE:-}"
}

# The stall a step asks for (STALL_ARGS, set by prove()), from when the load begins on the sender: started at
# the run's start, as from the laptop, it fell before the sender had fetched its tools and begun.
sender_stall_when_started() {
  ((${#STALL_ARGS[@]})) || return 0
  (
    # The run's folder goes when its run ends, begun or not: one that failed before it began (a tool not fetched,
    # no ssh to the box) left this waiting for ever, and the step with it (Robin, @robin-agent, terraform#591).
    until "${SENDER_SSH[@]}" 'test -f lite-run/started' 2>/dev/null; do
      "${SENDER_SSH[@]}" 'test -d lite-run' 2>/dev/null || { echo "the run on the sender ended before its load began" >"${STALL_ARGS[3]}"; exit 1; }
      sleep 5
    done
    stall_ingest "${STALL_ARGS[@]}"
  ) &
  # shellcheck disable=SC2034  # read by prove(), which waits on it and stops it at exit
  STALL_PID=$!
}

# --- a cluster's sender ------------------------------------------------------------------------------

# cluster_sender_prove SENDER TENANT WORK MODE LOGINS ENDPOINT -- prove.py's arguments: the run in a pod on the
# sender node, as the tenant's own sender ServiceAccount, sending to the tenant's own domain.
cluster_sender_prove() {
  local sender="$1" tenant="$2" work="$3" mode="$4" logins="$5" endpoint="$6"
  shift 7
  local ns pod stage overrides status=0
  ns="$(json_get namespace <<<"$sender")"
  pod="lite-sender-$(date -u +%Y%m%d%H%M%S)"
  overrides="$(python3 - "$sender" "$tenant" "$pod" <<'PY'
import json, sys
s, tenant, pod = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
spec = {
    "serviceAccountName": s["service_accounts"][tenant],
    "restartPolicy": "Never",
    # A pod outlives a laptop that died part way: it ends on its own, and its token with it.
    "activeDeadlineSeconds": 21600,
    "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "runAsGroup": 65532, "fsGroup": 65532,
                        "seccompProfile": {"type": "RuntimeDefault"}},
    "tolerations": [{"key": s["key"], "operator": "Equal", "value": "true", "effect": "NoSchedule"}],
    # Named as kubectl run names its container, so the override merges into it and makes no second one.
    "containers": [{
        "name": pod, "image": s["image"], "command": ["sleep", "21600"], "workingDir": "/tmp",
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
  trap "sender_pod_stop '$ns' '$pod'" EXIT
  # shellcheck disable=SC2064
  trap "sender_pod_stop '$ns' '$pod'; exit 130" INT TERM
  run sender-ready "the sender pod running" kube -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout=600s
  stage="$work/.sender"
  (umask 077 && sender_stage "$stage") || return 1
  run sender-copy "the load test to the sender pod" sender_pod_ship "$stage" "$ns" "$pod"
  rm -rf "$stage"
  sender_creds "$logins" | kube -n "$ns" exec -i "$pod" -c "$pod" -- sh -c 'umask 077; cat > /tmp/lite-run/creds' || return 1
  kube -n "$ns" exec "$pod" -c "$pod" -- bash /tmp/lite-run/sender_run.sh "$(uv_version)" "$(json_get kubectl <<<"$sender")" "$mode" "$endpoint" -- "$@" || status=$?
  kube -n "$ns" exec "$pod" -c "$pod" -- tar -C /tmp/lite-run/out -cf - . | tar -C "$work" -xf - || warn "the run's results could not be fetched from the sender pod"
  return "$status"
}

sender_pod_ship() {
  tar -C "$1" -czf - . | kube -n "$2" exec -i "$3" -c "$3" -- sh -c 'mkdir -p /tmp/lite-run && tar -C /tmp/lite-run -xzf -'
}

# The pod's prove.py interrupted, so it revokes its key, then the pod deleted. Its image has no pkill; the
# brackets keep the pattern from matching this shell's own command line, which holds it.
sender_pod_stop() {
  # shellcheck disable=SC2016  # expanded by the pod's shell
  kube -n "$1" exec "$2" -c "$2" -- sh -c 'for p in /proc/[0-9]*; do grep -q "[l]ite-run/prove.py" "$p/cmdline" 2>/dev/null && kill -INT "${p#/proc/}"; done; sleep 5' >/dev/null 2>&1 || true
  kube -n "$1" delete pod "$2" --wait=false >/dev/null 2>&1 || true
}
