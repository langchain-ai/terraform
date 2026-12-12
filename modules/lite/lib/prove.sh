#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Proving a running install: verify and soak. Sourced by bin/lite. The judging is the load test's
# (utils/langsmith-load-test), the same for every install; lib/prove.py adds the API key; this file
# reaches the install:
#
#   a box      ssh forwards the box's Kubernetes API to a free port here; the ssh user's kubeconfig,
#              pointed at it, lives in the run's folder (mode 600) and goes with it
#   the load   ssh forwards a free port here to the frontend's Service address on the box, so traces
#              take the same path in every access mode, with no certificate to trust

cmd_verify() {
  heading "verify" "traces go in, and come back out: every hop, about two minutes"
  local traffic="${TRAFFIC:-simple}"
  traffic_field "$traffic"
  prove verify --traffic "$traffic" || exit 1
  next "make soak"
}

cmd_soak() {
  local plan rate readers traffic="${TRAFFIC:-application}"
  plan="$(tf_output plan)"
  rate="${RATE:-$(json_get runs_per_second <<<"$plan")}"
  readers="$(json_get readers <<<"$plan")"
  heading "soak" "$rate runs/s and $readers reader$([[ "$readers" == 1 ]] || echo s) for $(minutes "${DURATION:-900}") after a $(minutes "${RAMP:-120}") ramp$([[ "${STEP:-}" == 1 ]] && echo ", raised until a step fails")"
  # The plan's extended share, so only that share of traces asks to extend retention: the SDK extends every
  # trace given feedback unless told not to, and each is written again (lib/prove.py passes it through).
  local extra=(--runs-per-second "$rate" --readers "$readers" --duration "${DURATION:-900}" --ramp "${RAMP:-120}"
    --extended-share-pct "$(json_get retention extended_pct <<<"$plan")")
  [[ "${STEP:-}" == 1 ]] && extra+=(--step)
  traffic_field "$traffic"
  prove soak "${extra[@]}" --traffic "$traffic" || exit 1
}

# TRAFFIC: what verify, soak and every experiment step send, the load test's --traffic (its traffic.py;
# params load.traffic.<name>):
#   simple       ten runs in a flat tree, each a size from the measured mix: verify's quick check that
#                traces flow, the same run to run. It is not a customer's traffic and sizes nothing.
#   application  an application's agent traces over 20 projects with 23 metadata keys a run: what soak
#                sends unless told otherwise
#   coding       a coding agent's, as LangChain's own sends in production: about 1,300 runs a trace and
#                model calls of hundreds of KB
# Checked here, in the verb's own shell, before anything is installed or sent.
traffic_field() {
  case "$1" in
    simple | application | coding) field "traffic" "$1" ;;
    *) fail "TRAFFIC is simple, application or coding, not $1" "simple: verify's quick check; application: an application's agent traces; coding: a coding agent's." ;;
  esac
}

prove() {
  need terraform python3 ssh kubectl uv lsof
  local mode="$1" ns work kport wport logins
  shift
  ns="$(tf_output namespaces)"
  logins="$(tf_output logins)"
  work="${OUT:-$BUILD/$mode/$(date -u +%Y%m%dT%H%M%SZ)}"
  umask 077
  mkdir -p "$work"
  start_log "$BUILD/logs"
  # $work expanded now, a local being gone by the time EXIT runs (see install_bundle); TUNNELS then.
  # Each tunnel is disowned and killed by its pid: a job killed at exit printed bash's "Terminated"
  # notice with its whole command line after a passing verify.
  # STALL_PID is global so this trap can stop a stall still sleeping; the +-expansions, as bash 3.2 aborted the
  # trap on an empty array under set -u, before it removed the kubeconfig, a credential, from the run's folder.
  TUNNELS=() STALL_PID="" STALL_ARGS=()
  # shellcheck disable=SC2064
  # The sender's staging folder holds a credential until it is shipped: it goes on every exit, a failed one too.
  trap "kill \${TUNNELS[@]+\"\${TUNNELS[@]}\"} \${STALL_PID:+\"\$STALL_PID\"} 2>/dev/null; rm -rf '$work/kubeconfig' '$work/.sender'" EXIT
  ssh_from_outputs
  kport="$(free_port)"
  run kubeconfig "the ssh user's kubeconfig, pointed here" box_kubeconfig "$work/kubeconfig" "$kport"
  export KUBECONFIG="$work/kubeconfig"
  run kube "reach the box's Kubernetes API over ssh" open_tunnel "$kport" "127.0.0.1:6443"
  run kube-ready "the API answers through it" wait_for kubectl get --raw /readyz
  # The load goes over ssh to the frontend's Service address on the box, which the box itself reaches
  # through the network policies (checked on the bare-metal test box, 2026-11-30). kubectl port-forward carried it before:
  # one connection's broken pipe ended the whole forward, "lost connection to pod", and with it the step,
  # three times at box l (SIZING.md, What a run costs, layer by layer). ssh carries each connection on a
  # channel of its own, and the path is the same in every access mode and on every provider.
  # With a sender (sender = true) the load goes from it to the box, and the laptop keeps only its tunnel to the
  # API, for the stall; without one, over ssh from here.
  local sender
  # A failure inside the substitution ends only its subshell; returning here keeps it from reading as no sender.
  sender="$(box_sender)" || return 1
  if [[ -z "$sender" ]]; then
    wport="$(free_port)"
    run forward "a tunnel to LangSmith's frontend" open_tunnel "$wport" "$(frontend_address "$ns")"
    run frontend "LangSmith answers through it" wait_for curl -sf -o /dev/null "http://127.0.0.1:$wport/api/v1/info"
  else
    field "sender" "$(json_get address <<<"$sender"), beside the box"
  fi
  if [[ -n "${STALL_SECONDS:-}" ]]; then
    field "stall" "ingest-queue stopped for $(minutes "$STALL_SECONDS") from $(minutes $((${RAMP:-120} + 120))) in"
    STALL_ARGS=("$(json_get langsmith <<<"$ns")" "$((${RAMP:-120} + 120))" "$STALL_SECONDS" "$work/stall.log")
    # With a sender the stall starts once the load does there (sender_stall_when_started).
    if [[ -z "$sender" ]]; then
      stall_ingest "${STALL_ARGS[@]}" &
      STALL_PID="$!"
    fi
  fi
  printf '\n'
  # CPU through the install's own Prometheus: the operator's kubeconfig cannot reach the kubelet, by design.
  # The +-expansion: bash 3.2, macOS's, calls an empty array unbound under set -u.
  local prometheus=()
  [[ "$(tf_output plan | json_get features observability)" == True ]] &&
    prometheus=(--prometheus "$(json_get observe <<<"$ns")/prometheus-server:80")
  local status=0
  if [[ -n "$sender" ]]; then
    box_sender_prove "$sender" "$work" "$mode" "$(json_get langsmith <<<"$logins")" "$(frontend_address "$ns")" -- \
      --namespace "$(json_get langsmith <<<"$ns")" --data-namespace "$(json_get data <<<"$ns")" ${prometheus[@]+"${prometheus[@]}"} "$@" || status=$?
  else
    LITE_ADMIN_EMAIL="$(json_get langsmith user <<<"$logins")" LITE_ADMIN_PASSWORD="$(json_get langsmith password <<<"$logins")" \
      python3 "$LITE/lib/prove.py" "$mode" --endpoint "http://127.0.0.1:$wport" \
      --namespace "$(json_get langsmith <<<"$ns")" --data-namespace "$(json_get data <<<"$ns")" ${prometheus[@]+"${prometheus[@]}"} \
      --loadtest "$LITE/../../utils/langsmith-load-test" --out "$work" "$@" || status=$?
  fi
  # The stall ends inside the step (experiment_settings), so this waits on nothing; were the load to stop early,
  # it waits for ingest-queue to be started again rather than leave it stopped.
  # A stall that never stopped ingest fails the step: it measured a hold, not a stall.
  if [[ -n "${STALL_PID:-}" ]] && ! wait "$STALL_PID"; then
    warn "the stall did not stop ingest-queue: $(tail -1 "$work/stall.log")"
    status=1
  fi
  # The load test's own last line says what held and what did not; this adds where the run is kept.
  field "results" "${work#"$LITE"/}"
  return "$status"
}

# ingest-queue stopped mid-step and started again, each moment written to the step's stall.log: how Redis
# grows while nothing drains it and how long the backlog takes to clear, both unmeasured until now. Its
# replicas are put back when the step is stopped part way too. A Ctrl-C that also ends the ssh tunnel first
# can leave it stopped: the stall.log then ends at "stopped", and
#   kubectl -n <namespace> scale deploy/langsmith-ingest-queue --replicas=1
# starts it again (make pods shows it at 0).
stall_ingest() {
  local ns="$1" after="$2" seconds="$3" log="$4" deploy="deploy/langsmith-ingest-queue" replicas
  sleep "$after"
  replicas="$(kubectl -n "$ns" get "$deploy" -o jsonpath='{.spec.replicas}')" || { echo "$(date -u +%s) failed: could not read $deploy" >>"$log"; return 1; }
  # A stall stopped part way left ingest-queue at 0, and the next one put back 0 for ever.
  [[ "$replicas" =~ ^[1-9] ]] || { echo "$(date -u +%s) failed: $deploy has $replicas replicas; scale it to 1 first" >>"$log"; return 1; }
  # Started again by a call, not an EXIT trap: macOS's bash 3.2 never runs the EXIT trap of a function sent
  # to the background, so ingest-queue stayed stopped for the rest of the run and the 2-hour hold stored
  # nothing. The trap is kept for a stall stopped part way.
  # shellcheck disable=SC2064  # every value expanded now
  trap "kubectl -n '$ns' scale '$deploy' --replicas='$replicas' >>'$log' 2>&1 && echo \"\$(date -u +%s) started\" >>'$log'; exit 1" INT TERM
  # Logged as stopped only once the scale is accepted, its refusal kept in the log: the operator could not
  # scale, the refusal went to /dev/null, and a stall that never stopped ingest was logged and read as one
  kubectl -n "$ns" scale "$deploy" --replicas=0 >>"$log" 2>&1 || { echo "$(date -u +%s) failed: ingest-queue was not stopped" >>"$log"; return 1; }
  echo "$(date -u +%s) stopped" >>"$log"
  # Waited on, not slept in the foreground: bash runs a trap only once a foreground command ends, and a
  # stall stopped part way kept ingest-queue stopped until its whole sleep was out (a fake kubectl, 2026-11-28).
  sleep "$seconds" &
  wait "$!"
  trap - INT TERM
  kubectl -n "$ns" scale "$deploy" --replicas="$replicas" >>"$log" 2>&1 || { echo "$(date -u +%s) failed: ingest-queue was not started again" >>"$log"; return 1; }
  echo "$(date -u +%s) started" >>"$log"
}

minutes() { python3 -c "s = $1; print(f'{s / 60:g} minutes' if s % 60 == 0 else f'{s:g} s')"; }

# Every size measured the same way, for sizing from runs rather than from a model: for each size, a clean
# install on that size's machine (on bare metal held to it, emulate_machine; on AWS, Azure or Google Cloud the
# installed size alone, on its own instance), verify, then the load at each multiple of its
# rated rate in turn, every run kept in one folder with its report. Each step is a verb of its own in a
# process of its own, so a size that fails is recorded and the next one still runs. Each definition in
# experiments/ is a make target of its own name (box/Makefile): make ceiling.
cmd_experiment() {
  need terraform python3 ssh kubectl uv
  local name="${EXPERIMENT:-}" install
  [[ -e "$LITE/experiments/$name.yaml" ]] || fail "no experiment ${name:-named}" "make <name>, one of: $(experiment_names), each a file in experiments/."
  experiment_settings "$name" "$LITE/experiments/$name.yaml" >/dev/null || exit 1
  mkdir -p "$RESULTS"
  install="$(tf_eval local.name)"
  heading "experiment" "$name"
  # Each size starts from no data, so the sizes differ in what the definition says alone.
  confirm_delete "$install" "for each size, every trace in $install and its Postgres, Redis and object store volumes; it reinstalls from no data" \
    "k3s, the images it pulled, the credentials, and the earlier experiments' results" ||
    fail "nothing changed" "the name did not match."
  CONFIRM="$install" run_experiment "$install" || exit 1
  next "make up   (the box's own settings again: the last size stays held to its machine, keeping runs a day, until a plain make up)"
}

run_experiment() {
  local name="$1" out size sizes steps traffic until hold own
  out="$(experiment_folder)" || exit 1
  sizes="$(experiment_setting "$out" SIZES)" steps="$(experiment_setting "$out" STEPS)" traffic="$(experiment_setting "$out" TRAFFIC)"
  until="$(experiment_setting "$out" UNTIL)" hold="$(experiment_setting "$out" HOLD)"
  # On AWS, Azure or Google Cloud the instance is its size's machine, so an experiment runs on that size alone, as
  # installed: another size would be another instance. On bare metal each size is held to its machine.
  CLOUD="$(tf_eval var.cloud)"
  if [[ "$CLOUD" != baremetal ]]; then
    own="$(tf_output plan | json_get size)"
    [[ " $sizes " == *" $own "* ]] || fail "$name does not run size $own" "on $CLOUD an experiment runs the installed size; its sizes are: $sizes."
    sizes="$own"
  fi
  heading "experiment" "$(experiment_setting "$out" LABEL): each size from no data, on its machine, verify, then $(steps_said "$steps")${until:+, until a step does not hold}${hold:+; then the highest that held, for $hold minutes}"
  field "sizes" "$sizes"
  traffic_field "$traffic"
  for size in $sizes; do [[ -e "$out/$size/finished" ]] && field "$size" "finished earlier: kept"; done
  field "results" "${out#"$LITE"/}"
  field "root" "asked once a size, to install it"
  for size in $sizes; do
    [[ -e "$out/$size/finished" ]] && continue
    # A size stopped part way is measured again from a clean install: its partial runs were taken on a
    # box holding data the rerun will not, so keeping both would put two unequal copies in the report.
    rm -rf "${out:?}/$size"
    # A size stops only when its down, up or verify fails, and each size after it would fail the same
    # way, for example if sudo is not available.
    experiment_size "$size" "$out/$size" "$name" "$steps" "$traffic" "$until" "$hold" ||
      fail "size $size stopped: its $(cat "$out/$size/stopped" 2>/dev/null || echo run) did not pass" "make $(experiment_setting "$out" EXPERIMENT) again continues from $size; the sizes that finished are kept."
  done
  # Every size's steps, not its verify: a verify is a minute of one user, not a rate.
  heading "experiment" "the report"
  experiment_report "$out"
}

# The experiment's one page, results/<run>/report/report.html: stamped with what ran (the definition, the
# commit, the chart versions every size installed), each size against the rate its plan was rated for.
# Made from the saved runs alone, so it can be drawn again: lib/prove.sh's experiment_report <run folder>.
experiment_report() {
  local out="$1" args=() size
  args+=(--title "$(experiment_setting "$out" EXPERIMENT): $(experiment_setting "$out" LABEL)")
  args+=(--stamp "commit $(experiment_setting "$out" COMMIT); each size from no data, on its own machine or held to it (emulate_machine)")
  [[ -e "$out/versions.json" ]] && args+=(--stamp "charts $(python3 -c 'import json, sys; c = json.load(open(sys.argv[1]))["resolved"]["charts"]; print(", ".join(f"{k} {v}" for k, v in sorted(c.items())))' "$out/versions.json")")
  for size in $(experiment_setting "$out" SIZES); do
    [[ -e "$out/$size/plan.json" ]] && args+=(--rated "$size=$(json_get runs_per_second <"$out/$size/plan.json")")
  done
  # Every size of one run keeps runs as long: the first size's plan says how long.
  local first
  first="$(find "$out" -mindepth 2 -maxdepth 2 -name plan.json | head -1)"
  [[ -n "$first" ]] && args+=(--redis-expiry-hours "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["data"]["redis_expiry_hours"])' "$first")")
  report "$out/report" "$out"/*/*x/ "${args[@]}"
}

# The experiment to run. An experiment is a definition, experiments/<name>.yaml, and its runs, each a
# folder under results/ named for the UTC time it started, holding the definition as it ran, its settings
# and the commit. The newest run with no report continues with what it started with, so stopping one
# (Ctrl-C, a sleeping Mac) costs the size it was on, not the sizes before it; NEW=1 starts afresh.
experiment_folder() {
  local want="${EXPERIMENT:-}" last have out spec
  last="$(find "$RESULTS" -mindepth 1 -maxdepth 1 -type d -name '2*' 2>/dev/null | sort | tail -n 1)"
  if [[ -n "$last" && -e "$last/settings" && ! -e "$last/report" && "${NEW:-}" != 1 ]]; then
    have="$(experiment_setting "$last" EXPERIMENT)"
    [[ -z "$want" || -z "$have" || "$want" == "$have" ]] ||
      fail "the unfinished run ${last#"$LITE"/} is experiment $have, not $want" "make $have finishes it; NEW=1 make $want starts afresh and leaves it unfinished."
    echo "$last"
    return 0
  fi
  spec="$LITE/experiments/$want.yaml"
  [[ -e "$spec" ]] || fail "no experiment $want" "one of: $(experiment_names), each a file in experiments/."
  # Read and checked before the run's folder exists: made first, a definition that failed to read left an
  # empty run the next command tried to continue.
  local settings
  settings="$(experiment_settings "$want" "$spec")" || exit 1
  out="$RESULTS/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$out"
  cp "$spec" "$out/experiment.yaml"
  printf '%s\n' "$settings" >"$out/settings"
  echo "$out"
}

# The help's rows for the experiments, one a file: its name and its about line.
experiment_rows() {
  local f section="Experiments (a box on bare metal; each deletes its data and reinstalls each size)"
  for f in "$LITE"/experiments/*.yaml; do
    printf '%s|%s|%s\n' "$section" "$(basename "$f" .yaml)" "$(sed -n 's/^about: //p' "$f")"
    section=""
  done
}

experiment_names() { find "$LITE/experiments" -name '*.yaml' -exec basename {} .yaml \; | sort | paste -sd, - | sed 's/,/, /g'; }

# The definition as the settings file the run keeps (KEY=value a line; STEPS as JSON), checked first: a
# key it does not know, a size, traffic or step it cannot run, or a stall that would outlast its step, is
# refused before any size is deleted. LABEL names the run in its report; COMMIT is the tree it ran. Two optional keys make a ladder: until: first-fail stops a size at
# its first step that does not hold (UNTIL), and hold: <minutes> then runs the highest step that held
# for that long (HOLD), the rate a size is then said to hold.
experiment_settings() {
  local definition
  definition="$(tf_eval "yamldecode(file(\"$2\"))")" || fail "could not read $2" "check it is valid YAML."
  python3 -c 'import json, sys
d, name, commit = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
where = f"experiments/{name}.yaml"
if not {"about", "label", "traffic", "sizes", "steps"} <= set(d) <= {"about", "label", "traffic", "sizes", "steps", "until", "hold"}:
    sys.exit(f"  ERROR  {where}: its keys are about, label, traffic, sizes and steps, and may add until and hold")
if d.get("until", "first-fail") != "first-fail":
    sys.exit(f"  ERROR  {where}: until is first-fail, the one way a ladder stops")
hold = d.get("hold", 0)
if not isinstance(hold, int) or isinstance(hold, bool) or hold < 0 or (hold and "until" not in d):
    sys.exit(f"  ERROR  {where}: hold is whole minutes, and needs until: first-fail to say which step held")
if not d["sizes"] or set(d["sizes"]) - {"xs", "s", "m", "l", "xl"} or d["traffic"] not in ("simple", "application", "coding"):
    sys.exit(f"  ERROR  {where}: sizes are xs, s, m, l and xl; traffic simple, application or coding")
if not isinstance(d["steps"], list) or not d["steps"]:
    sys.exit(f"  ERROR  {where}: steps is a list of one step or more")
for n, step in enumerate(d["steps"], 1):
    if not isinstance(step, dict) or set(step) - {"rate", "minutes", "stall_minutes"} or not {"rate", "minutes"} <= set(step):
        sys.exit(f"  ERROR  {where}: step {n} is {{rate, minutes}} and may add stall_minutes")
    whole = all(isinstance(step.get(k, 0), int) and not isinstance(step.get(k, 0), bool) for k in ("minutes", "stall_minutes"))
    if step["rate"] <= 0 or not whole or step["minutes"] <= 0 or step.get("stall_minutes", 0) < 0:
        # Whole minutes: 7.5 passed this check and stopped the run in shell arithmetic after the size had
        # been reinstalled.
        sys.exit(f"  ERROR  {where}: step {n} needs a rate above 0 and whole minutes above 0")
    # The stall starts two minutes after the two-minute ramp (prove, stall_ingest).
    if step.get("stall_minutes", 0) and 4 + step["stall_minutes"] >= step["minutes"]:
        sys.exit(f"  ERROR  {where}: step {n}: its stall must end before the step does")
steps = [{"rate": s["rate"], "minutes": s["minutes"], "stall_minutes": s.get("stall_minutes", 0)} for s in d["steps"]]
for key, value in (("EXPERIMENT", name), ("TRAFFIC", d["traffic"]), ("SIZES", " ".join(d["sizes"])), ("STEPS", json.dumps(steps)),
                   ("UNTIL", d.get("until", "")), ("HOLD", hold or ""), ("LABEL", d["label"]), ("COMMIT", commit)):
    print(f"{key}={value}")' "$definition" "$1" "$(git -C "$LITE" describe --always --dirty 2>/dev/null)"
}

# The steps as the heading says them: "1x for 10 minutes, 2x for 10 minutes, ...".
steps_said() {
  python3 -c 'import json, sys
said = []
for step in json.loads(sys.argv[1]):
    rate, minutes, stall = step["rate"], step["minutes"], step["stall_minutes"]
    said.append(f"{rate:g}x for {minutes:g} minutes" + (f" with ingest stopped for {stall:g}" if stall else ""))
print(", ".join(said))' "$1"
}

# One token a step, rate:minutes:stall_minutes, as the size's loop reads them.
steps_list() {
  python3 -c 'import json, sys
print(" ".join(":".join(f"{step[key]:g}" for key in ("rate", "minutes", "stall_minutes")) for step in json.loads(sys.argv[1])))' "$1"
}

experiment_setting() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$1/settings"; }

experiment_size() {
  local size="$1" dir="$2" name="$3" steps="$4" traffic="$5" until="$6" hold="$7" rated i=0 highest=""
  heading "experiment" "size $size"
  mkdir -p "$dir"
  # For this size's verbs only: exported from here it outlived the experiment and hid its own last next.
  local -x LITE_INNER=1
  # From no data on the same k3s: the box keeps k3s and every image it pulled, and each size costs one
  # root step, not a down and an up (two touches, k3s installed again and every image pulled again).
  # The size and the cap ride on this up alone, never saved: the size as -var lite=, the box's own lite
  # settings with the size replaced (Terraform reads them, so nothing else of the person's is lost), which
  # settings.py does not write to the tfvars (as box=<size> it was, and the next plain make up reinstalled
  # the box as the experiment's last size), so the next plain make up is the
  # person's own box.
  # Every size runs the versions the first one resolved, so the sizes differ in their size alone.
  # An experiment lasts hours, so its installs keep runs a day: retention sizes only the volumes, which
  # local-path does not reserve, and at the 7-day default l's 6.7 TB of them outgrew the lab's 3.7 TB disk.
  local versions="${dir%/*}/versions.json" from=() emulate=false
  [[ -e "$versions" ]] && from=(VERSIONS_FROM="$versions")
  [[ "$CLOUD" == baremetal ]] && emulate=true
  env ${from[@]+"${from[@]}"} TF_VAR_emulate_machine="$emulate" FRESH=1 CONFIRM="$name" YES=1 "$LITE/bin/lite" up \
    -var "lite=$(tf_eval "jsonencode(merge(var.lite, { size = \"$size\", short_ttl_days = 1, long_ttl_days = 14, query_hot_days = 1 }))")" || { echo install >"$dir/stopped"; return 1; }
  [[ -e "$versions" ]] || cp "$RESOLVED_FILE" "$versions"
  # verify sends the simple traffic whatever the experiment's: it checks that traces flow, not a load.
  OUT="$dir/verify" "$LITE/bin/lite" verify || { echo verify >"$dir/stopped"; return 1; }
  # The plan the size ran with, beside its steps: a run is read against the plan it ran with, not today's.
  tf_output plan >"$dir/plan.json"
  rated="$(json_get runs_per_second <"$dir/plan.json")"
  # Each step's folder is numbered in order, as a rate can repeat; its step.json is the step as it ran.
  local step rate minutes stall
  for step in $(steps_list "$steps"); do
    i=$((i + 1))
    IFS=: read -r rate minutes stall <<<"$step"
    mkdir -p "$dir/$i-${rate}x"
    printf '{"rate": %s, "minutes": %s, "stall_minutes": %s}\n' "$rate" "$minutes" "$stall" >"$dir/$i-${rate}x/step.json"
    # Without until, a step that does not hold still runs the next: where each one fails is what this
    # measures. A stall step does not hold by design; what it measures is Redis's growth and how long the
    # backlog took. With until, the first that does not hold ends the ladder: the one before is the highest.
    if experiment_step "$dir/$i-${rate}x" "$rated" "$rate" "$minutes" "$stall" "$traffic"; then
      highest="$rate"
    elif [[ -n "$until" ]]; then
      warn "$size at ${rate}x (step $i) did not hold: the ladder stops, ${highest:-no step}${highest:+x} the highest that held"
      break
    else
      warn "$size at ${rate}x (step $i) did not hold; the next step still runs"
    fi
  done
  if [[ -n "$hold" && -n "$highest" ]]; then
    i=$((i + 1))
    mkdir -p "$dir/$i-${highest}x"
    printf '{"rate": %s, "minutes": %s, "stall_minutes": 0, "hold": true}\n' "$highest" "$hold" >"$dir/$i-${highest}x/step.json"
    experiment_step "$dir/$i-${highest}x" "$rated" "$highest" "$hold" 0 "$traffic" ||
      warn "$size did not hold ${highest}x for $hold minutes: a rate a short step holds is not one it sustains"
  fi
  # Written last: a size without it was stopped, and running the experiment again measures it again.
  touch "$dir/finished"
}

# One step: the soak at rate x the rated rate for the minutes given, with ingest stopped part way when
# stall is above 0, its results in the folder given. Fails when the step did not hold.
experiment_step() {
  local out="$1" rated="$2" rate="$3" minutes="$4" stall="$5" traffic="$6"
  RATE="$(python3 -c "print(f'{$rated * $rate:g}')")" DURATION="$((minutes * 60))" TRAFFIC="$traffic" \
    STALL_SECONDS="$([[ "$stall" == 0 ]] || echo $((stall * 60)))" OUT="$out" "$LITE/bin/lite" soak
}

# The load test's report of the runs in the folders given: figures in the LangChain brand (the faces and
# logo read where the ps-ops-center and content-studio checkouts keep them, or from FONTS and LOGOS; never
# copied here, and without them the figures are labelled drafts), every number as JSON and CSV, and each
# run's own files.
cmd_report() {
  need uv
  local folders=("$@")
  # An experiment's folder draws its own page again, in place: after the report changed, or without the faces.
  if ((${#folders[@]} == 1)) && [[ -e "${folders[0]}/settings" ]]; then
    heading "report" "experiment $(experiment_setting "${folders[0]}" EXPERIMENT), drawn again"
    experiment_report "${folders[0]%/}"
    return
  fi
  ((${#folders[@]})) || folders=("$BUILD"/soak/*/)
  heading "report" "${#folders[@]} folders of runs"
  report "$BUILD/report/$(date -u +%Y%m%dT%H%M%SZ)" "${folders[@]}"
}

report() {
  local out="$1" brand=()
  shift
  [[ -n "${FONTS:-}" ]] && brand=(--fonts "$FONTS" ${LOGOS:+--logos "$LOGOS"})
  uv run --quiet --project "$LITE/../../utils/langsmith-load-test" load-test-report "$out" "$@" ${brand[@]+"${brand[@]}"} ||
    warn "no report for ${out#"$LITE"/}: the folders held no finished run"
}

free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# The ssh user's own kubeconfig from the install, with its server moved to the forwarded port. The
# API's certificate names 127.0.0.1, so it verifies here as it does on the box. The install writes the
# server quoted; a pattern without the quotes matched nothing and verify stopped here.
box_kubeconfig() {
  # shellcheck disable=SC2016  # expands on the box
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" 'cat "$HOME/.kube/langsmith-lite.yaml"' |
    sed -E "s#server: \"?https://127\.0\.0\.1:[0-9]+\"?#server: https://127.0.0.1:$2#" >"$1" || return 1
  grep -q "127.0.0.1:$2" "$1" || { echo "the box's kubeconfig has no server at https://127.0.0.1:<port> to point here"; return 1; }
}

frontend_address() {
  kubectl -n "$(json_get langsmith <<<"$1")" get svc langsmith-frontend -o jsonpath='{.spec.clusterIP}:{.spec.ports[0].port}'
}

# open_tunnel PORT TARGET: ssh forwards 127.0.0.1:PORT here to TARGET as the box sees it. ssh cannot pick
# its own local port, so PORT is picked first; ExitOnForwardFailure ends ssh if another local user took
# the port in between, and the listener must then be this ssh's, or the load test's login would go to
# whoever holds it.
open_tunnel() {
  local pid deadline=$((SECONDS + 30))
  ssh "${SSH_OPTS[@]}" -N -o ExitOnForwardFailure=yes -L "127.0.0.1:$1:$2" "$SSH_TARGET" &
  pid=$!
  disown
  TUNNELS+=("$pid")
  until lsof -nP -a -p "$pid" -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; do
    kill -0 "$pid" 2>/dev/null || { echo "ssh could not forward port $1 to $2"; return 1; }
    ((SECONDS < deadline)) || { echo "ssh is not listening on port $1 after 30 s"; return 1; }
    sleep 1
  done
}

# A forward takes a moment to listen; the first call through it failed before it did.
wait_for() {
  local deadline=$((SECONDS + 30))
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || { echo "not answering after 30 s: $*"; return 1; }
    sleep 1
  done
}
