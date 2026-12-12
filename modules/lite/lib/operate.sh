#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Using a box: use, preflight, access, status, values. Sourced by bin/lite. None needs root on the box.

# NAME=<name> selects the install every later verb acts on, making its folder the first time; alone, lists
# the installs here: each one's cloud and size from its settings, and whether Terraform holds state for it.
cmd_use() {
  local dir name cloud size state mark
  if [[ -n "${NAME:-}" ]]; then
    [[ "$NAME" =~ $NAME_PATTERN ]] ||
      fail "NAME=$NAME is not an install's name" "lowercase letters, digits and hyphens, starting with a letter, ending with a letter or digit, at most 41 characters."
    mkdir -p "$INSTALLS/$NAME"
    printf '%s\n' "$NAME" >"$INSTALLS/.selected"
    heading "use" "$NAME: every verb in box/ acts on it until make use names another"
    if [[ -f "$INSTALLS/$NAME/terraform.tfvars" ]]; then
      next "make up   (shows the plan from installs/$NAME/terraform.tfvars and asks before it changes anything)"
    else
      field "settings" "make up asks for what it needs; or write them first: cp terraform.tfvars.example installs/$NAME/terraform.tfvars"
      next "make up"
    fi
    return
  fi
  heading "use" "the installs here; make use NAME=<name> selects one or makes it"
  for dir in "$INSTALLS"/*/; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    # An install made by make use has no settings until make up writes them, and awk's failure on the missing
    # file ended the listing under set -e at the first such install.
    cloud="$(awk -F'"' '/^cloud *=/ { print $2; exit }' "$dir/terraform.tfvars" 2>/dev/null || true)"
    size="$(awk -F'"' '/^ *size *=/ { print $2; exit }' "$dir/terraform.tfvars" 2>/dev/null || true)"
    state="no state"
    [[ -s "$ROOT/terraform.tfstate.d/$name/terraform.tfstate" ]] && state="installed (Terraform has its state)"
    mark=""
    [[ "$name" == "$(cat "$INSTALLS/.selected" 2>/dev/null)" ]] && mark="  $GREEN<- selected$OFF"
    field "$name" "${cloud:-no settings yet}${size:+, size $size}; $state$mark"
  done
  [[ -n "$(find "$INSTALLS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" ]] || field "none" "make use NAME=<name> makes the first"
  printf '\n'
}

# box/machine/checks.sh over ssh as the ssh user, before anything is installed; make up runs the same checks
# on the box first, so a box passes or fails the same way either way.
cmd_preflight() {
  heading "preflight" "can this machine be the box? read-only, no root"
  settings
  need ssh
  local cloud machine port colour=0
  cloud="$(tf_eval var.cloud)" || fail "could not read the configuration" "check $SHAPE/terraform.tfvars."
  if [[ "$cloud" != baremetal ]]; then
    [[ -n "$(tf_eval 'try(var.host.address, "")')" ]] ||
      fail "the machine does not exist yet" "make up makes it, then runs these checks on it before installing."
    ssh_from_outputs
  else
    port="$(tf_eval 'var.ssh_port == null ? "" : tostring(var.ssh_port)')"
    ssh_to "$(tf_eval var.ssh_user)" "$(tf_eval var.ssh_host)" "$port"
    pin_host_key "$(tf_eval var.ssh_host)" "$(tf_eval 'trimspace(var.ssh_host_key)')"
  fi
  machine="$(tf_eval '{ cpu = local.machine.cpu, memory_gi = local.machine.memory_gi, system_gi = local.system_disk_gi, free_gi = local.lite_env.DISK_FREE_GI, data_gi = local.data_disk_gi, data_mount = local.data_mount }')"
  start_log "$BUILD/logs"
  run ssh "reach $SSH_TARGET over ssh" ssh "${SSH_OPTS[@]}" "$SSH_TARGET" true
  printf '\n'
  [[ -n "$GREEN" ]] && colour=1
  # shellcheck disable=SC2029  # the machine's size is read here and passed to the box
  cat "$LITE/lib/ui.sh" "$LITE/box/machine/checks.sh" | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
    "FORCE_COLOR=$colour MACHINE_CPU=$(json_get cpu <<<"$machine") MACHINE_MEM_GI=$(json_get memory_gi <<<"$machine") MACHINE_DISK_GI=$(json_get system_gi <<<"$machine") DISK_FREE_GI=$(json_get free_gi <<<"$machine") DATA_DISK_GI=$(json_get data_gi <<<"$machine") DATA_MOUNT=$(json_get data_mount <<<"$machine") DATA_DEVICES='$(tf_eval 'join(" ", try(var.host.data_devices, []))')' ACCESS=$(tf_eval local.settings.access) bash -s" ||
    exit 1  # checks.sh named what failed
  next "make up"
}

# One ssh session carries every tunnel: on the box kubectl port-forwards each Service to its loopback,
# and ssh forwards those ports here.
cmd_access() {
  need terraform python3 ssh
  local url logins ns forwards ports remote
  ssh_from_outputs
  url="$(tf_output url | json_get)"
  logins="$(tf_output logins)"
  ns="$(tf_output namespaces)"
  heading "access" "every login, and the tunnels to the box's UIs"
  python3 -c '
import json, sys
dim, off = sys.argv[1], sys.argv[2]
for name, l in json.load(sys.stdin).items():
    print("  %s%-16s%s %-34s %-26s %s" % (dim, name.replace("_", " "), off, l["url"], l["user"], l["password"]))
' "$DIM" "$OFF" <<<"$logins"
  # One tunnel a UI that runs: Grafana and Mission Control are off on some boxes (xs).
  forwards=() ports=()
  # A session closed with Ctrl-C leaves the box's shell without a hangup (it has no terminal), so its trap
  # never ran and its port-forwards kept 13000 and 13001: the next make access could not bind them
  # (EC2, 2026-12-02). Each session first ends whatever of this user's still listens on them, found by port:
  # k3s shows a port-forward as a bare "kubectl", and matching the arguments matched this shell instead.
  # shellcheck disable=SC2016  # expands on the box
  remote="$BOX_K"$'\n''for p in 13000 13001 18080; do ss -ltnpH "sport = :$p" | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u | xargs -r kill 2>/dev/null; done; sleep 1'
  if json_get grafana <<<"$logins" >/dev/null 2>&1; then
    forwards+=(-L 3000:127.0.0.1:13000) ports+=(13000)
    remote+=$'\n'"k -n $(json_get observe <<<"$ns") port-forward svc/grafana 13000:80 >/dev/null &"
  fi
  if json_get mission_control <<<"$logins" >/dev/null 2>&1; then
    forwards+=(-L 3001:127.0.0.1:13001) ports+=(13001)
    remote+=$'\n'"k -n $(json_get langsmith <<<"$ns") port-forward svc/mission-control-frontend 13001:3000 >/dev/null &"
  fi
  if [[ "$url" == http://localhost:8080 ]]; then
    forwards+=(-L 8080:127.0.0.1:18080) ports+=(18080)
    remote+=$'\n''k -n kube-system port-forward svc/traefik 18080:80 >/dev/null &'
  fi
  ((${#forwards[@]})) || { printf '\n'; return 0; }
  # Said open only once every port-forward on the box listens: said at once, the first requests met
  # "channel N: open failed: connect failed: Connection refused" while kubectl was still starting.
  # shellcheck disable=SC2016  # expands on the box
  remote+=$'\n''trap "kill 0" EXIT'$'\n'"for p in ${ports[*]}; do"' i=0; until ss -ltnH "sport = :$p" | grep -q . || [ "$i" -ge 60 ]; do i=$((i + 1)); sleep 0.5; done; done'
  remote+=$'\n'"echo; echo '  tunnels open to $SSH_TARGET; Ctrl-C closes them'; echo; wait"
  access_session "$remote" "${forwards[@]}"
}

# One ssh session holding the tunnels, opened again when it drops after it was up: ServerAliveCountMax ends a
# session that hears nothing for 2 minutes, right for a box that vanished and wrong for a network blip, and the
# tunnels went with it (Dzmitry Dubarau, @ddzmitry, terraform#591). A session that fails in its first 30 s (a local port
# in use, a box not reachable) ends the command, and Ctrl-C ends it however long it has run.
access_session() {
  local remote="$1" started status
  trap 'printf "\n"; exit 0' INT
  while :; do
    started=$SECONDS
    status=0
    ssh "${SSH_OPTS[@]}" -o ExitOnForwardFailure=yes "${@:2}" "$SSH_TARGET" "$remote" || status=$?
    ((status == 255 && SECONDS - started >= 30)) || break
    warn "the ssh session to $SSH_TARGET dropped after $((SECONDS - started)) s: opening it again (Ctrl-C stops)"
    sleep 3
  done
  trap - INT
  return "$status"
}

cmd_status() {
  need terraform python3 ssh
  ssh_from_outputs
  heading "status" "$SSH_TARGET"
  # shellcheck disable=SC2016  # expands on the box
  local ns
  ns="$(tf_output namespaces | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin).values()))')"
  # shellcheck disable=SC2029  # the namespaces are read here and passed to the box
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "NAMESPACES='$ns'; $BOX_K"'
echo "## releases (an install Job per HelmChart; COMPLETE 1 is installed)"
# Quoted: unquoted, the box shell took each \. as an escaped dot, and RELEASE read <none>.
k -n kube-system get jobs -l helmcharts.helm.cattle.io/chart -o "custom-columns=RELEASE:.metadata.labels.helmcharts\.helm\.cattle\.io/chart,COMPLETE:.status.succeeded,FAILED:.status.failed,CREATED:.metadata.creationTimestamp"
echo "## pods"
for n in $NAMESPACES; do k get pods -n "$n" -o wide 2>/dev/null; done
echo "## use (metrics-server; empty for a minute after a restart)"
k top node || true
k top pods -A --sort-by=memory 2>/dev/null | head -25 || true
echo "## volumes"
k get pvc -A
df -h /var/lib/rancher 2>/dev/null || df -h /
echo "## what is failing (the last lines of each pod neither running nor done)"
for n in $NAMESPACES; do
  k get pods -n "$n" --no-headers 2>/dev/null | awk '"'"'$3 !~ /^(Running|Completed)$/ { print $1 }'"'"' |
    while read -r p; do echo "-- $n/$p"; k -n "$n" logs "$p" --all-containers --tail=15 2>&1; done
done
# A failing read above is shown, not a failed ssh: only ssh itself ends status with an error.
exit 0' |
    awk -v b="$BOLD" -v o="$OFF" '/^## / { print ""; print "  " b substr($0, 4) o; next } { print "  " $0 }' ||
    fail "the box could not be read over ssh" "ssh $SSH_TARGET must work, and an install must have finished there (make up)."
  printf '\n'
}

cmd_values() { tf output -json values; }
